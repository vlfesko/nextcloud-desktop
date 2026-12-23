//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension Item {
    /// Not understood, forbidden, too large, and not supported by the server.
    private static let permanentRefusals: Set<Int> = [400, 403, 405, 413, 501]

    /// The item at `remotePath` as the server lists it now.
    private static func listedItem(at remotePath: String, account: Account, remoteInterface: RemoteInterface) async -> (metadata: SendableItemMetadata?, error: NKError) {
        let (_, files, _, error) = await remoteInterface.enumerate(
            remotePath: remotePath,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { _ in }
        )

        return (files.first?.toItemMetadata(), error)
    }

    func withMetadata(_ metadata: SendableItemMetadata, dbManager: FilesDatabaseManager) async -> Item {
        await Item(
            metadata: metadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: metadata.contentType),
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )
    }

    ///
    /// Upload the target of a symbolic link: a small file holding it, marked as a link, so a client which does not know links shows where it leads.
    ///
    /// - Parameter condition: The precondition which keeps the upload from replacing a version it does not know.
    /// - Returns: The link as the server lists it afterwards.
    ///
    static func uploadLink(
        to target: String,
        remotePath: String,
        condition: [String: String],
        modificationDate: Date?,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (SendableItemMetadata?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        let attributes = MacAttributes(link: target)
        let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        do {
            try Data(target.utf8).write(to: contents)
        } catch {
            logger.error("Could not write the target of a symbolic link.", [.url: remotePath, .error: error])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        defer { try? FileManager.default.removeItem(at: contents) }

        let (_, _, uploadedEtag, _, _, _, uploadError) = await remoteInterface.upload(
            remotePath: remotePath,
            localPath: contents.path,
            creationDate: nil,
            modificationDate: modificationDate,
            account: account,
            options: NKRequestOptions(customHeader: condition.merging(attributes.headers) { $1 }, queue: .global(qos: .utility)),
            requestHandler: { _ in },
            taskHandler: { _ in },
            progressHandler: { _ in }
        )

        var (metadata, listingError) = await listedItem(at: remotePath, account: account, remoteInterface: remoteInterface)

        if uploadError != .success {
            // The answer to an upload which succeeded can be lost, and the next attempt then meets its own link.
            guard uploadError.isPreconditionFailedError, metadata?.macAttributes == attributes else {
                logger.error("Could not upload a symbolic link.", [.url: remotePath, .error: uploadError])

                if uploadError.isPreconditionFailedError, let metadata {
                    return (nil, NSFileProviderError.collision(with: metadata, parentItemIdentifier: dbManager.parentItemIdentifierFromMetadata(metadata) ?? .rootContainer, dbManager: dbManager, remoteInterface: remoteInterface, log: log))
                }

                return (nil, uploadError.fileProviderError ?? NSFileProviderError(.cannotSynchronize))
            }
        }

        // A server without the app `mac_attributes` ignores the header but still keeps the property, for this user only.
        // They belong to the version uploaded here, never to one another client put in its place.
        if metadata?.macAttributes != attributes, let etag = etagForConditionalWrite(uploadedEtag) {
            _ = await remoteInterface.setMacAttributes(attributes, remotePath: remotePath, etag: etag, account: account)
            (metadata, listingError) = await listedItem(at: remotePath, account: account, remoteInterface: remoteInterface)
        }

        guard var metadata, metadata.macAttributes == attributes else {
            logger.error("The server did not keep the target of a symbolic link.", [.url: remotePath, .error: listingError])
            return (nil, NSFileProviderError(.serverUnreachable))
        }

        metadata.downloaded = true
        metadata.uploaded = true

        return (metadata, nil)
    }

    static func createSymbolicLink(
        basedOn itemTemplate: NSFileProviderItem,
        remotePath: String,
        parentKeepDownloaded: Bool,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        guard let target = itemTemplate.symlinkTargetPath ?? nil else {
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        let (uploaded, error) = await uploadLink(
            to: target,
            remotePath: remotePath,
            condition: ["If-None-Match": "*"],
            modificationDate: itemTemplate.contentModificationDate ?? nil,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            log: log
        )

        guard var metadata = uploaded else {
            return (nil, error)
        }

        metadata.keepDownloaded = parentKeepDownloaded
        dbManager.addItemMetadata(metadata)

        return await (Item(
            metadata: metadata,
            parentItemIdentifier: itemTemplate.parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: false,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        ), nil)
    }

    ///
    /// Point this symbolic link to another target, or replace this file by a link.
    ///
    /// - Parameter baseEtag: The version the change was made on. The error is ``NSFileProviderError/filenameCollision`` when the server holds another one.
    ///
    func modifySymbolicLink(to target: String, baseEtag: String, remotePath: String, modificationDate: Date?, dbManager: FilesDatabaseManager) async -> (Item?, Error?) {
        guard target != metadata.macAttributes.link else {
            return (self, nil)
        }

        let (uploaded, error) = await Self.uploadLink(
            to: target,
            remotePath: remotePath,
            condition: ["If-Match": "\"\(baseEtag)\""],
            modificationDate: modificationDate,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            log: logger.log
        )

        guard var metadata = uploaded else {
            return (nil, error)
        }

        metadata.keepDownloaded = self.metadata.keepDownloaded
        dbManager.addItemMetadata(metadata)

        return await (withMetadata(metadata, dbManager: dbManager), nil)
    }

    ///
    /// Record on the server the attributes among `fields` which `source` has.
    ///
    /// - Returns: The item with them. The error is set when a later attempt can succeed. When the server refuses the change for good, the item still says what is on this Mac, because the system would otherwise take the attributes away from the file.
    ///
    func recordingAttributes(_ fields: NSFileProviderItemFields, of source: NSFileProviderItem, dbManager: FilesDatabaseManager) async -> (Item, Error?) {
        let attributes = metadata.macAttributes.taking(fields, from: source, isFolder: metadata.directory)

        guard attributes != metadata.macAttributes, attributes.link == nil else {
            return (self, nil)
        }

        guard metadata.directory, let listed = await Self.listedItem(at: metadata.remotePath(), account: account, remoteInterface: remoteInterface).metadata, listed.ocId == metadata.ocId else {
            return await recording(attributes, dbManager: dbManager)
        }

        // The server checks no version of a folder, so another Mac's change of the other attributes is taken over first.
        return await recording(listed.macAttributes.taking(fields, from: source, isFolder: true), dbManager: dbManager)
    }

    /// Record `attributes` beside this item, whose contents the server holds already. The result is as in ``recordingAttributes(_:of:dbManager:)``.
    func recording(_ attributes: MacAttributes, dbManager: FilesDatabaseManager) async -> (Item, Error?) {
        // The server checks no ETag of a folder, whose version changes with everything in it.
        let version = metadata.directory ? nil : metadata.etag
        let (etag, error) = await remoteInterface.setMacAttributes(attributes, remotePath: metadata.remotePath(), etag: version, account: account)

        if error != .success {
            logger.error("Could not record the attributes of an item.", [.item: itemIdentifier, .name: filename, .error: error])

            guard Self.permanentRefusals.contains(error.errorCode) else {
                return (self, NSFileProviderError(.serverUnreachable))
            }
        }

        var changed = metadata
        changed.macAttributes = attributes

        // The new ETag stands for the same contents.
        if let etag {
            changed.fileProviderContentVersion = metadata.fileProviderContentVersion ?? metadata.etag
            changed.etag = etag

            // The new version stands for the contents the system has only when the one before it did: the file had
            // no other content version (none kept, or the same one, as after an upload), or its version came from an
            // attribute too. One which a lock gave may have
            // covered another client's contents, and an attribute recorded after it proves nothing about them.
            let versionIsOfContents = metadata.fileProviderContentVersion == nil || metadata.fileProviderContentVersion == metadata.etag

            if versionIsOfContents || dbManager.attributeVersion(ocId: metadata.ocId) == metadata.etag {
                dbManager.keepAttributeVersion(etag, ocId: metadata.ocId)
            } else {
                dbManager.forgetAttributeVersion(ocId: metadata.ocId)
            }
        }

        dbManager.addItemMetadata(changed)

        return await (withMetadata(changed, dbManager: dbManager), nil)
    }

    ///
    /// Record the attributes a new item has besides its contents.
    ///
    /// Should it fail, the item exists and the extension reports the attributes as still to be applied.
    ///
    func recordingAttributes(ofTemplate itemTemplate: NSFileProviderItem, dbManager: FilesDatabaseManager) async -> Item {
        // An existing folder of the same name keeps what the new one does not have.
        let wanted = MacAttributes().taking(MacAttributes.fields, from: itemTemplate, isFolder: metadata.directory)
        return await recordingAttributes(wanted.fieldsDiffering(from: .init()), of: itemTemplate, dbManager: dbManager).0
    }

    /// Tell the server that this folder is a package, or return `nil` when it cannot be told.
    func markedAsPackage(dbManager: FilesDatabaseManager) async -> Item? {
        var marked = metadata
        marked.macAttributes.package = true

        let (etag, error) = await remoteInterface.setMacAttributes(marked.macAttributes, remotePath: metadata.remotePath(), etag: nil, account: account)

        guard error == .success else {
            logger.error("Could not record that a folder is a package.", [.item: itemIdentifier, .name: filename, .error: error])
            return nil
        }

        marked.etag = etag ?? metadata.etag
        dbManager.addItemMetadata(marked)

        return await withMetadata(marked, dbManager: dbManager)
    }
}
