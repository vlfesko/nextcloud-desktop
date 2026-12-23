//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation

///
/// A name the server takes.
///
/// The server refuses a name of more than 250 bytes (`FilenameValidator`: "Filename is too long"), while this Mac
/// keeps 255 characters. A name in Cyrillic is twice as long in bytes as in characters, so a name of 130 letters
/// already stays on this Mac for good. Such a name is cut to fit and given `~1`, `~2`… before its extension, the way
/// DOS did it, and the item is renamed on this Mac to match: the system takes the name the creation returns.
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
    /// - Parameters:
    ///   - folder: The remote path of the folder the item goes to; without it nothing tells which names are taken.
    ///   - own: The identifier of the item itself, whose present name is not in its way.
    ///   - kept: A name given to this item before, in an upload which did not end: the same one is used again.
    ///
    static func fitting(_ item: NSFileProviderItem, folder: String?, own: String? = nil, kept: String? = nil, account: Account, dbManager: FilesDatabaseManager, log: any FileProviderLogging) -> NSFileProviderItem {
        guard ServerFileName.isTooLong(item.filename) else {
            return item
        }

        let name: String

        if let kept, !ServerFileName.isTooLong(kept) {
            name = kept
        } else {
            name = ServerFileName.shortened(item.filename) { candidate in
                guard let folder, let other = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: folder + "/" + candidate) else {
                    return false
                }

                return other.ocId != own
            }
        }

        FileProviderLogger(category: "Item", log: log).info("The name is too long for the server, the item is renamed.", [.name: item.filename, .url: name])
        return RenamedTemplate(item, filename: name)
    }
}
