//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit
import os
import UniformTypeIdentifiers

public extension Item {
    private static let activeFileCreates = OSAllocatedUnfairLock(initialState: [String: Set<NSFileProviderItemIdentifier>]())

    ///
    /// Create a new folder on the server.
    ///
    /// - Parameters:
    ///   - adoptsExistingFolder: Whether a folder already at `remotePath` is returned instead of a collision.
    ///   - attributes: What the server is to keep beside the folder.
    ///
    static func createNewFolder(
        itemTemplate: NSFileProviderItem?,
        remotePath: String,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        progress _: Progress,
        dbManager: FilesDatabaseManager,
        adoptsExistingFolder: Bool = true,
        attributes: MacAttributes = .init(),
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        // Note: when a parent folder is renamed on another client and an editor has a file open
        // inside it, the editor may recreate the old folder here, producing a server-side duplicate.
        // NSFilePresenter callbacks are only delivered when the writer uses NSFileCoordinator.
        // It is not confirmed whether the File Provider daemon already does this internally when
        // processing didUpdate renames. If it does not, wrapping rename propagation in an
        // NSFileCoordinator coordinated write would notify registered presenters.
        let (_, _, _, createError) = await remoteInterface.createFolder(
            remotePath: remotePath, account: account, options: attributes == .init() ? .init() : .init(customHeader: attributes.headers), taskHandler: { task in
                if let domain, let itemTemplate {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: itemTemplate.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        // A folder already on the server is adopted: returning its identifier makes the system merge both folders.
        if adoptsExistingFolder, createError.matchesCollisionError {
            logger.info("Folder exists on the server already.", [.url: remotePath])
        } else if createError != .success {
            ServerFileName.noteAnswer(createError, path: remotePath, account: account.ncKitAccount)
            logger.error(
                """
                Could not create new folder at: \(remotePath),
                    received error: \(createError.errorCode)
                    \(createError.errorDescription)
                """
            )
            return await (nil, createError.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }

        // Read contents after creation
        let (_, files, _, readError) = await remoteInterface.enumerate(
            remotePath: remotePath,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { task in
                if let domain, let itemTemplate {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: itemTemplate.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard readError == .success else {
            logger.error(
                """
                Could not read new folder at: \(remotePath),
                    received error: \(readError.errorCode)
                    \(readError.errorDescription)
                """
            )
            return await (nil, readError.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }

        guard var (directory, _, _) = await files.toSendableDirectoryMetadata(account: account, directoryToRead: remotePath) else {
            if createError.matchesCollisionError {
                return await (nil, createError.fileProviderError(handlingCollisionAgainstItemInRemotePath: remotePath, dbManager: dbManager, remoteInterface: remoteInterface, log: log))
            }
            logger.error("Failed to resolve directory metadata on item conversion!")
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        guard !directory.ocId.isEmpty else {
            logger.error("Refusing to return created folder with empty ocId.", [.url: remotePath])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        directory.downloaded = true
        directory.keepDownloaded = parentKeepDownloaded
        // A folder we just created is already fully enumerated from the framework's point of
        // view, so set `visitedDirectory` to keep future change scans covering it
        // (nextcloud/desktop#9688, #10681).
        directory.visitedDirectory = true

        // Marked as unfinished before its row exists, so no enumeration in between reports the empty server half.
        if attributes.package == true {
            guard dbManager.setBundleSyncBaseEntry(ocId: directory.ocId, path: "", entry: ("", true, 0, 0), durability: .full) else {
                return (nil, NSFileProviderError(.cannotSynchronize))
            }
        }

        dbManager.addItemMetadata(directory)

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: directory.contentType)

        let fpItem = await Item(
            metadata: directory,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        )

        return (fpItem, nil)
    }

    private static func createNewFile(
        remotePath: String,
        localPath: String,
        itemTemplate: NSFileProviderItem,
        parentItemRemotePath: String,
        sourceMetadata: SendableItemMetadata?,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        forcedChunkSize: Int?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        let itemIdentifier = itemTemplate.itemIdentifier
        let admitted = activeFileCreates.withLock {
            $0[account.ncKitAccount, default: []].insert(itemIdentifier).inserted
        }
        guard admitted else {
            return (nil, NSFileProviderError(.serverUnreachable))
        }
        defer {
            activeFileCreates.withLock { creates in
                creates[account.ncKitAccount]?.remove(itemIdentifier)
                if creates[account.ncKitAccount]?.isEmpty == true {
                    creates.removeValue(forKey: account.ncKitAccount)
                }
            }
        }

        let taskHandler: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        let (ocId, etag, date, size, failure, createAttempt) = await upload(
            fileLocatedAt: localPath,
            toRemotePath: remotePath,
            sourceMetadata: sourceMetadata,
            usingRemoteInterface: remoteInterface,
            withAccount: account,
            inChunksSized: forcedChunkSize,
            forItemWithIdentifier: itemIdentifier.rawValue,
            dbManager: dbManager,
            progress: progress,
            creationDate: itemTemplate.creationDate as? Date,
            modificationDate: itemTemplate.contentModificationDate as? Date,
            creatingNewFile: true,
            log: log,
            taskHandler: taskHandler,
            progressHandler: { $0.copyCurrentStateToProgress(progress) }
        )

        guard failure == nil, let ocId, !ocId.isEmpty else {
            let error = failure?.underlyingError ?? .success
            ServerFileName.noteAnswer(error, path: remotePath, account: account.ncKitAccount)
            logger.error(
                """
                Could not upload item with filename: \(itemTemplate.filename),
                    received error: \(error.errorCode)
                    \(error.errorDescription)
                    received ocId: \(ocId ?? "empty")
                """
            )

            // Surface the quota refusal in the main app's activity view (per-item entry +
            // per-folder summary with a "Retry all uploads" button), matching the parity
            // classic sync provides via `User::slotAddError(InsufficientRemoteStorage)` and
            // `User::slotAddErrorToGui`. See nextcloud/desktop#9598.
            if error.isGoingOverQuotaError {
                let relativePath = remotePath.replacingOccurrences(of: account.davFilesUrl, with: "")
                let fileBytes = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? itemTemplate.documentSize??.int64Value
                InsufficientQuotaReporter.reportItem(relativePath: relativePath, fileName: itemTemplate.filename, fileBytes: fileBytes, availableBytes: nil, domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
                await InsufficientQuotaReporter.reportSummary(domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
            }

            if case let .destinationCollision(_, metadata) = failure {
                let collision = NSFileProviderError.collision(
                    with: metadata,
                    parentItemIdentifier: itemTemplate.parentItemIdentifier,
                    dbManager: dbManager,
                    remoteInterface: remoteInterface,
                    log: log
                )
                return (nil, collision)
            }
            if case .recoveryUnconfirmed = failure {
                return (nil, NSFileProviderError(.serverUnreachable))
            }
            if createAttempt != nil, error.isAmbiguousCreateResponse, !error.isCancelledError {
                return (nil, NSFileProviderError(.serverUnreachable))
            }
            return await (nil, error.fileProviderError(handlingCollisionAgainstItemInRemotePath: remotePath, dbManager: dbManager, remoteInterface: remoteInterface, log: log) ?? NSFileProviderError(.cannotSynchronize))
        }

        // Re-arm the per-domain dedup so a future quota event can surface a fresh summary.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domain?.identifier)

        logger.info(
            """
            Successfully uploaded item with identifier: \(ocId)
            filename: \(itemTemplate.filename)
            ocId: \(ocId)
            etag: \(etag ?? "")
            date: \(date ?? Date())
            size: \(Int(size ?? -1)),
            account: \(account.ncKitAccount)
            """
        )

        let contentType: String = if itemTemplate.contentType == .aliasFile {
            UTType.aliasFile.identifier
        } else {
            itemTemplate.contentType?.preferredMIMEType ?? ""
        }

        let newMetadata = SendableItemMetadata(
            ocId: ocId,
            account: account.ncKitAccount,
            classFile: "", // Placeholder as not set in original code
            contentType: contentType,
            // Prefer the locally-known dates the system handed us (and which we
            // just sent to the server) over the second-precision values echoed
            // back in the PUT response. Aligning these with what's on disk keeps
            // NSDocument-style editors from seeing the file as "changed by
            // another application" right after they save it.
            creationDate: (itemTemplate.creationDate as? Date) ?? date ?? Date(),
            date: (itemTemplate.contentModificationDate as? Date) ?? date ?? Date(),
            directory: false,
            e2eEncrypted: false, // Default as not set in original code
            etag: etag ?? "",
            fileId: "", // Placeholder as not set in original code
            fileName: itemTemplate.filename,
            fileNameView: itemTemplate.filename,
            hasPreview: false, // Default as not set in original code
            iconName: "", // Placeholder as not set in original code
            mountType: "", // Placeholder as not set in original code
            ownerId: "", // Placeholder as not set in original code
            ownerDisplayName: "", // Placeholder as not set in original code
            path: "", // Placeholder as not set in original code
            serverUrl: parentItemRemotePath,
            size: size ?? 0,
            status: Status.normal.rawValue,
            downloaded: true,
            uploaded: true,
            keepDownloaded: parentKeepDownloaded,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id
        )

        guard dbManager.saveCreatedFile(newMetadata, attempt: createAttempt) else {
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let fpItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: itemTemplate.parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        )

        return (fpItem, nil)
    }

    ///
    /// Creates the item, and once more under a shorter name when the server has just refused its name for its length.
    ///
    static func create(
        basedOn template: NSFileProviderItem,
        fields: NSFileProviderItemFields = NSFileProviderItemFields(),
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest = NSFileProviderRequest(),
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        ignoredFiles: IgnoredFilesMatcher? = nil,
        folderRules: FolderIgnoreRules? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        func attempt() async -> (Item?, Error?) {
            await createOnce(basedOn: template, fields: fields, contents: url, options: options, request: request, domain: domain, account: account, remoteInterface: remoteInterface, ignoredFiles: ignoredFiles, folderRules: folderRules, forcedChunkSize: forcedChunkSize, progress: progress, dbManager: dbManager, appProxy: appProxy, log: log)
        }

        // Only a refusal of this very name counts: another request may meet one at the same time.
        let answer = ServerFileName.Answer()
        let first = await ServerFileName.$answer.withValue(answer) { await attempt() }

        guard first.1 != nil, answer.refused, !progress.isCancelled else {
            return first
        }

        return await attempt()
    }

    private static func createOnce(
        basedOn template: NSFileProviderItem,
        fields _: NSFileProviderItemFields = NSFileProviderItemFields(),
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request _: NSFileProviderRequest = NSFileProviderRequest(),
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        ignoredFiles: IgnoredFilesMatcher? = nil,
        folderRules: FolderIgnoreRules? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        let tempId = template.itemIdentifier.rawValue

        if options.contains(.mayAlreadyExist) {
            // TODO: This needs to be properly handled with a check in the db
            logger.info(
                """
                Not creating item: \(template.itemIdentifier.rawValue)
                as it may already exist
                """
            )
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        let parentItemIdentifier = template.parentItemIdentifier
        let parentItemMetadata: SendableItemMetadata?
        var parentItemRemotePath: String
        var parentItemRelativePath: String
        // Inherit the parent's "Always keep downloaded" flag so a newly-created
        // descendant displays the same Finder overlay decoration and exposes the
        // same context-menu actions as the siblings the recursive enable in
        // `Item.set(keepDownloaded:domain:)` already pinned. Checking only the
        // immediate parent is sufficient because that recursive enable sets the
        // flag on every then-known descendant of the pinned ancestor.
        let parentKeepDownloaded: Bool
        var parentIsParked = false

        if parentItemIdentifier == .rootContainer {
            parentItemMetadata = nil
            // Mirrors the lookup `Item.rootContainer(...)` uses to merge persisted
            // per-item toggles onto the synthesised root metadata: the root
            // container can itself be pinned.
            parentKeepDownloaded = dbManager
                .itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)?
                .keepDownloaded ?? false
            parentItemRemotePath = account.davFilesUrl
            parentItemRelativePath = "/"
        } else {
            guard let parentMetadata = dbManager.directoryMetadata(
                ocId: parentItemIdentifier.rawValue
            ) else {
                logger.error(
                    """
                    Not creating item: \(template.itemIdentifier.rawValue),
                        could not find metadata for parentItemIdentifier:
                        \(parentItemIdentifier.rawValue)
                    """
                )
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            parentItemMetadata = parentMetadata
            parentIsParked = parentMetadata.isAtHoldingPath
            parentKeepDownloaded = parentMetadata.keepDownloaded
            parentItemRemotePath = parentMetadata.remotePath()
            guard let relativePath = account.filesRootRelativePath(for: parentItemRemotePath, sourceMetadata: parentMetadata) else {
                logger.error("Not creating an item outside the current account files root.", [.item: tempId, .url: parentItemRemotePath])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }
            parentItemRelativePath = "/" + relativePath
        }

        // A name too long for the server is cut to fit, unless the item is ignored under the name it has: an ignored
        // item stays on this Mac as it is.
        let itemTemplate: NSFileProviderItem

        // An upload under the long name which was cut off is finished under that name, not begun anew under another.
        let longNameIsUnderWay = dbManager.pendingCreateUpload(itemIdentifier: tempId)?.remotePath == parentItemRemotePath + "/" + template.filename

        if ServerFileName.isTooLong(template.filename), !longNameIsUnderWay, ServerFileName.refuses(account: account.ncKitAccount) || wasShortened(template, dbManager: dbManager) {
            let givenPath = parentItemRelativePath + "/" + template.filename
            var ignored = ignoredFiles?.isExcluded(givenPath) ?? false

            if !ignored, let folderRules {
                do {
                    ignored = try await folderRules.isIgnored(relativePath: givenPath, isDirectory: template.contentType?.conforms(to: .directory) ?? false)
                } catch {
                    return (nil, NSFileProviderError(.serverUnreachable))
                }
            }

            if ignored {
                itemTemplate = template
            } else if let fitted = await fitting(template, folder: parentItemRemotePath, isIgnored: { ignoredFiles?.isExcluded(parentItemRelativePath + "/" + $0) ?? false }, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log) {
                // A rule of the folder may ignore the shorter name while it lets the long one through: such an item
                // is left as it is and told as not synchronized, not taken out of synchronization unasked.
                if fitted.filename != template.filename, let folderRules {
                    do {
                        if try await folderRules.isIgnored(relativePath: parentItemRelativePath + "/" + fitted.filename, isDirectory: template.contentType?.conforms(to: .directory) ?? false) {
                            logger.error("The shortened name is ignored by a rule of its folder.", [.name: fitted.filename])
                            return (nil, NSFileProviderError(.cannotSynchronize))
                        }
                    } catch {
                        return (nil, NSFileProviderError(.serverUnreachable))
                    }
                }

                itemTemplate = fitted
            } else {
                return (nil, NSFileProviderError(.serverUnreachable))
            }
        } else {
            itemTemplate = template
        }

        let itemTemplateIsFolder = itemTemplate.contentType?.conforms(to: .directory) ?? false
        let relativePath = parentItemRelativePath + "/" + itemTemplate.filename
        var isOnIgnoreList = ignoredFiles?.isExcluded(relativePath) ?? false

        // An upload of this item which was interrupted is finished first when the server holds the file already.
        var reachedServer = false

        // Only at the place the item is created at now: it can have been moved since.
        if !isOnIgnoreList, folderRules != nil, let pending = dbManager.pendingCreateUpload(itemIdentifier: tempId), pending.remotePath == parentItemRemotePath + "/" + itemTemplate.filename {
            let (_, _, _, readError) = await remoteInterface.enumerate(remotePath: pending.remotePath, depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: { _ in })

            guard readError == .success || readError.isNotFoundError else {
                return (nil, NSFileProviderError(.serverUnreachable))
            }

            reachedServer = readError == .success
        }

        if !isOnIgnoreList, !reachedServer, let folderRules {
            do {
                isOnIgnoreList = try await folderRules.isIgnored(relativePath: relativePath, isDirectory: itemTemplateIsFolder)
            } catch {
                // Uploaded without its folder's rules, the item could not be taken back.
                return (nil, NSFileProviderError(.serverUnreachable))
            }
        }
        let refusalInParkedFolder = { () -> (Item?, Error?) in
            logger.info("Not creating an item in a folder that waits to be placed again by a listing.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        // A name with a bundle extension is never an Office lock file, even when the item is a plain file.
        guard !isLockFileName(itemTemplate.filename) || itemTemplateIsFolder || itemTemplate.isBundleOrPackage else {
            guard !parentIsParked else {
                return refusalInParkedFolder()
            }

            return await Item.createLockFile(
                basedOn: itemTemplate,
                parentItemIdentifier: parentItemIdentifier,
                parentItemRemotePath: parentItemRemotePath,
                progress: progress,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: log
            )
        }

        guard !isOnIgnoreList else {
            return await Item.createIgnored(
                basedOn: itemTemplate,
                parentItemRemotePath: parentItemRemotePath,
                contents: url,
                account: account,
                remoteInterface: remoteInterface,
                progress: progress,
                dbManager: dbManager,
                log: log
            )
        }

        guard !parentIsParked else {
            return refusalInParkedFolder()
        }

        let fileNameLocalPath = url?.path ?? ""
        let newServerUrlFileName = parentItemRemotePath + "/" + itemTemplate.filename

        logger.debug(
            """
            About to upload item with identifier: \(tempId)
            of type: \(itemTemplate.contentType?.identifier ?? "UNKNOWN")
            (is folder: \(itemTemplateIsFolder ? "yes" : "no")
            and filename: \(itemTemplate.filename)
            to server url: \(newServerUrlFileName)
            with contents located at: \(fileNameLocalPath)
            """
        )

        // A package whose contents arrive with it is one unit for the system. Without contents it is a folder whose items follow one by one.
        if itemTemplateIsFolder, let url {
            let listing: (entries: [BundleEntry], unsupportedEntry: String?)

            do {
                listing = try await Self.bundleEntries(at: url, account: account, remoteInterface: remoteInterface)
            } catch let error as NSFileProviderError {
                return (nil, error)
            } catch {
                logger.error("Could not list the contents of a bundle or package.", [.name: itemTemplate.filename, .error: error])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            if let unsupportedEntry = listing.unsupportedEntry {
                logger.info("Refusing to sync bundle or package because of an entry which cannot be synchronized.", [.name: itemTemplate.filename, .url: unsupportedEntry])

                if let domain {
                    ItemExclusionReporter.report(relativePath: relativePath, fileName: itemTemplate.filename, reason: .bundleWithUnsupportedEntry(unsupportedEntry), domainIdentifier: domain.identifier, appProxy: appProxy, log: log)
                }

                return await Item.createIgnored(basedOn: itemTemplate, parentItemRemotePath: parentItemRemotePath, contents: url, account: account, remoteInterface: remoteInterface, progress: progress, dbManager: dbManager, log: log)
            }

            let (item, error) = await Self.createBundle(
                listing.entries,
                from: url,
                itemTemplate: itemTemplate,
                remotePath: newServerUrlFileName,
                parentItemIdentifier: parentItemIdentifier,
                parentKeepDownloaded: parentKeepDownloaded,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager,
                appProxy: appProxy,
                log: log
            )

            return await (error == nil ? item?.recordingAttributes(ofTemplate: itemTemplate, dbManager: dbManager) : item, error)
        }

        if itemTemplate.contentType == .symbolicLink {
            return await createSymbolicLink(
                basedOn: itemTemplate,
                remotePath: newServerUrlFileName,
                parentKeepDownloaded: parentKeepDownloaded,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: log
            )
        }

        guard !itemTemplateIsFolder else {
            let (item, error) = await Self.createNewFolder(
                itemTemplate: itemTemplate,
                remotePath: newServerUrlFileName,
                parentItemIdentifier: parentItemIdentifier,
                parentKeepDownloaded: parentKeepDownloaded,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                progress: progress,
                dbManager: dbManager,
                log: log
            )

            return await (error == nil ? item?.recordingAttributes(ofTemplate: itemTemplate, dbManager: dbManager) : item, error)
        }

        let (item, error) = await Self.createNewFile(
            remotePath: newServerUrlFileName,
            localPath: fileNameLocalPath,
            itemTemplate: itemTemplate,
            parentItemRemotePath: parentItemRemotePath,
            sourceMetadata: parentItemMetadata,
            parentKeepDownloaded: parentKeepDownloaded,
            domain: domain,
            account: account,
            remoteInterface: remoteInterface,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy,
            log: log
        )

        return await (item?.recordingAttributes(ofTemplate: itemTemplate, dbManager: dbManager), error)
    }
}
