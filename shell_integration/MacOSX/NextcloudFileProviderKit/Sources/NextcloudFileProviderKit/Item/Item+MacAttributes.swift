//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension Item {
    private static let updateAttempts = 3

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

    private func withMetadata(_ metadata: SendableItemMetadata, dbManager: FilesDatabaseManager) async -> Item {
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
    /// Record attributes beside a file or folder whose contents are on the server already.
    ///
    /// - Returns: The ETag which stands for the same contents with the new attributes. It is `nil` when the server lists something else at the path by now.
    ///
    static func recordAttributes(_ attributes: MacAttributes, of ocId: String?, size: Int64?, at remotePath: String, account: Account, remoteInterface: RemoteInterface) async -> (etag: String?, error: NKError) {
        let error = await remoteInterface.setMacAttributes(attributes, remotePath: remotePath, account: account)

        guard error == .success else {
            return (nil, error)
        }

        let (listed, listingError) = await listedItem(at: remotePath, account: account, remoteInterface: remoteInterface)

        guard let listed else {
            return (nil, listingError)
        }

        let isSame = listed.macAttributes == attributes && (ocId ?? listed.ocId) == listed.ocId && (size ?? listed.size) == listed.size

        return (isSame ? listed.etag : nil, .success)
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

        let (_, _, _, _, _, _, uploadError) = await remoteInterface.upload(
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
        if metadata?.macAttributes != attributes, listingError == .success {
            _ = await remoteInterface.setMacAttributes(attributes, remotePath: remotePath, account: account)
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

    /// Point this symbolic link to another target.
    func modifySymbolicLink(to target: String, remotePath: String, modificationDate: Date?, dbManager: FilesDatabaseManager) async -> (Item?, Error?) {
        guard target != metadata.macAttributes.link else {
            return (self, nil)
        }

        let (uploaded, error) = await Self.uploadLink(
            to: target,
            remotePath: remotePath,
            condition: ["If-Match": "\"\(metadata.etag)\""],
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
    /// Record on the server whether the file may be executed.
    ///
    /// When the server cannot be told, the item still says what is on this Mac, because the system would otherwise take the right away from the file.
    ///
    func settingExecutable(_ executable: Bool, dbManager: FilesDatabaseManager) async -> Item {
        guard !metadata.directory, metadata.macAttributes.link == nil, (metadata.macAttributes.executable ?? false) != executable else {
            return self
        }

        var changed = metadata
        changed.macAttributes.executable = executable ? true : nil

        for attempt in 1 ... Self.updateAttempts {
            let (etag, error) = await Self.recordAttributes(changed.macAttributes, of: metadata.ocId, size: metadata.size, at: metadata.remotePath(), account: account, remoteInterface: remoteInterface)

            if error == .success {
                if let etag {
                    changed.fileProviderContentVersion = metadata.fileProviderContentVersion ?? metadata.etag
                    changed.etag = etag
                }

                break
            }

            logger.error("Could not record whether a file is executable.", [.item: itemIdentifier, .name: filename, .error: error])

            if attempt < Self.updateAttempts {
                try? await Task.sleep(for: .seconds(attempt))
            }
        }

        dbManager.addItemMetadata(changed)

        return await withMetadata(changed, dbManager: dbManager)
    }

    /// Tell the server that this folder is a package, or return `nil` when it cannot be told.
    func markedAsPackage(dbManager: FilesDatabaseManager) async -> Item? {
        var marked = metadata
        marked.macAttributes.package = true

        let (etag, error) = await Self.recordAttributes(marked.macAttributes, of: metadata.ocId, size: nil, at: metadata.remotePath(), account: account, remoteInterface: remoteInterface)

        guard let etag else {
            logger.error("Could not record that a folder is a package.", [.item: itemIdentifier, .name: filename, .error: error])
            return nil
        }

        marked.etag = etag
        dbManager.addItemMetadata(marked)

        return await withMetadata(marked, dbManager: dbManager)
    }
}
