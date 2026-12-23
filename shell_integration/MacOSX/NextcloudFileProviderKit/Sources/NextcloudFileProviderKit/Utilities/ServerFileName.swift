//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import NextcloudKit

///
/// A name the server takes.
///
/// The server refuses a name of more than 250 bytes (`FilenameValidator`: "Filename is too long"), while this Mac
/// keeps 255 characters. A name in Cyrillic is twice as long in bytes as in characters, so a name of 130 letters
/// already stays on this Mac for good. Such a name is cut to fit and given `~1`, `~2`… before its extension, the way
/// DOS did it, and the item is renamed on this Mac to match: the system takes the name the creation returns.
///
/// The limit is the server's to decide. A long name is sent as it is first, and cut only after the server has refused
/// it for its length; a server which takes longer names gets them without a change here. The refusal is remembered
/// for a while, so that not every long name costs a refused transfer first.
///
enum ServerFileName {
    /// The most bytes of UTF-8 the server takes in one name.
    static let limit = 250
    /// A longer ending is not an extension but a part of the name.
    private static let longestExtension = 16

    private static func bytes(_ name: String) -> Int {
        // The server may bring the name to its composed form or leave it: the longer of the two has to fit.
        max(name.utf8.count, name.precomposedStringWithCanonicalMapping.utf8.count)
    }

    static func isTooLong(_ name: String) -> Bool {
        bytes(name) > limit
    }

    /// How long a refusal counts. After that, and after a restart, the server is asked again with a long name.
    static let refusalHolds: TimeInterval = 3600
    private static let lock = NSLock()
    private nonisolated(unsafe) static var refusals: [String: Date] = [:]

    /// What the server answered to the request under way: whether it refused the name of this very request.
    final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var refused: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        fileprivate func markRefused() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    /// Set around one request, so that a refusal met by another request at the same time is not taken for its own.
    @TaskLocal static var answer: Answer?

    /// Whether the server of the account has lately refused a name for its length.
    static func refuses(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let last = refusals[account] else {
            return false
        }

        return Date().timeIntervalSince(last) < refusalHolds
    }

    ///
    /// Takes note of what the server answered about a path.
    ///
    /// - Returns: Whether that was a refusal of the name for its length: the server names no reason which holds in
    ///   every language, so it is a bad request for a name longer than the limit known so far.
    ///
    @discardableResult
    static func noteAnswer(_ error: NKError, path: String, account: String) -> Bool {
        guard error.errorCode == 400, isTooLong((path as NSString).lastPathComponent) else {
            return false
        }

        lock.lock()
        refusals[account] = Date()
        lock.unlock()
        answer?.markRefused()
        return true
    }

    static func forgetRefusals() {
        lock.lock()
        refusals.removeAll()
        lock.unlock()
    }

    ///
    /// The name cut to fit, with the first number no other item of the folder has.
    ///
    /// - Parameter taken: Whether the folder already has an item of that name.
    ///
    static func shortened(_ name: String, taken: (String) -> Bool) -> String {
        guard isTooLong(name) else {
            return name
        }

        var ending = ""
        var stem = name

        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let candidate = String(name[dot...])

            if candidate.count > 1, candidate.utf8.count <= longestExtension, !candidate.contains(" ") {
                ending = candidate
                stem = String(name[..<dot])
            }
        }

        for number in 1 ... 9999 {
            let mark = "~\(number)" + ending
            var cut = stem

            while !cut.isEmpty, bytes(cut + mark) > limit {
                cut.removeLast()
            }

            // No name ends in a space or a dot before its number: some systems drop them.
            while let last = cut.last, last == " " || last == "." {
                cut.removeLast()
            }

            let candidate = cut + mark

            if !taken(candidate) {
                return candidate
            }
        }

        return String(stem.prefix(40)) + "~" + UUID().uuidString.prefix(8) + ending
    }
}

///
/// An item of the system under another name: all else is asked of the item itself.
///
final class RenamedTemplate: NSObject, NSFileProviderItem {
    private let item: NSFileProviderItem
    let filename: String

    init(_ item: NSFileProviderItem, filename: String) {
        self.item = item
        self.filename = filename
    }

    var itemIdentifier: NSFileProviderItemIdentifier {
        item.itemIdentifier
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        item.parentItemIdentifier
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || item.responds(to: selector)
    }

    override func forwardingTarget(for _: Selector!) -> Any? {
        item
    }
}

extension Item {
    ///
    /// The item to create or rename, under a name the server takes.
    ///
    /// The name given is kept: a retry of the same request for the same name in the same folder gets it again, whatever
    /// has become of the other names since. A new name is one which neither this Mac nor the server has in the folder.
    ///
    /// - Parameters:
    ///   - folder: The remote path of the folder the item goes to.
    ///   - own: The identifier of an item which exists already and is renamed; its present name is not in its way.
    /// - Returns: The item itself when its name fits; nil when the server could not be asked which names it has.
    ///
    /// Whether the item was given a shorter name before: it keeps that one, whatever the server would take by now.
    static func wasShortened(_ item: NSFileProviderItem, own: String? = nil, dbManager: FilesDatabaseManager) -> Bool {
        guard let given = dbManager.shortenedName(itemIdentifier: own ?? item.itemIdentifier.rawValue) else {
            return false
        }

        return given.original == item.filename && given.parent == item.parentItemIdentifier.rawValue
    }

    static func fitting(_ item: NSFileProviderItem, folder: String, own: String? = nil, isIgnored: (String) -> Bool = { _ in false }, account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, log: any FileProviderLogging) async -> NSFileProviderItem? {
        let original = item.filename

        guard ServerFileName.isTooLong(original) else {
            return item
        }

        let logger = FileProviderLogger(category: "Item", log: log)
        let identifier = own ?? item.itemIdentifier.rawValue
        let parent = item.parentItemIdentifier.rawValue

        if let given = dbManager.shortenedName(itemIdentifier: identifier), given.original == original, given.parent == parent, !ServerFileName.isTooLong(given.name), !isIgnored(given.name) {
            return RenamedTemplate(item, filename: given.name)
        }

        var candidates: [String] = []
        _ = ServerFileName.shortened(original) { candidate in
            candidates.append(candidate)
            return candidates.count < 200
        }

        for candidate in candidates {
            // A name which a rule ignores would take the item out of synchronization.
            if isIgnored(candidate) {
                continue
            }

            if let other = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: folder + "/" + candidate), other.ocId != own {
                continue
            }

            if dbManager.shortenedNameIsGiven(candidate, parent: parent, besides: identifier) {
                continue
            }

            // This Mac may not know yet of all the server has: a folder created over one of that name would join it.
            let (_, _, _, error) = await remoteInterface.enumerate(remotePath: folder + "/" + candidate, depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: { _ in })

            if error == .success {
                continue
            }

            guard error.isNotFoundError else {
                logger.error("Could not ask the server whether a shortened name is free.", [.name: candidate, .error: error])
                return nil
            }

            // Another request may have taken the name meanwhile: then the next one is tried.
            switch dbManager.keepShortenedName(candidate, for: original, itemIdentifier: identifier, parent: parent) {
            case true?:
                break
            case false?:
                continue
            case nil:
                return nil
            }

            logger.info("The name is too long for the server, the item is renamed.", [.name: original, .url: candidate])
            return RenamedTemplate(item, filename: candidate)
        }

        logger.error("Found no free shortened name.", [.name: original])
        return nil
    }
}
