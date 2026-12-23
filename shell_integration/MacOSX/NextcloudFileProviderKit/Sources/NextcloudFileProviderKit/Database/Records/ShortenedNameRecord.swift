//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

/// The name an item was given because its own is too long for the server, kept so that a retry gives the same one.
struct ShortenedNameRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "shortenedName"

    let account: String
    /// The identifier the system asks with: the temporary one of an item being created, else the item's own.
    let itemIdentifier: String
    /// The identifier of the folder the item goes to.
    let parent: String
    /// The name which did not fit.
    let original: String
    let name: String
    let givenAt: TimeInterval
}

extension FilesDatabaseManager {
    /// How long a given name is kept: far longer than the system retries one request.
    private static let shortenedNameAge: TimeInterval = 90 * 24 * 60 * 60

    func shortenedName(itemIdentifier: String) -> ShortenedNameRecord? {
        read("Could not read the shortened name.", [.item: itemIdentifier]) { db in
            try ShortenedNameRecord
                .filter(sql: "account = ? AND itemIdentifier = ?", arguments: [account.ncKitAccount, itemIdentifier])
                .fetchOne(db)
        } ?? nil
    }

    /// Whether another item was given this name in this folder.
    func shortenedNameIsGiven(_ name: String, parent: String, besides itemIdentifier: String) -> Bool {
        read("Could not look for a shortened name.", [.name: name]) { db in
            try ShortenedNameRecord
                .filter(sql: "account = ? AND parent = ? AND name = ? AND itemIdentifier <> ?", arguments: [account.ncKitAccount, parent, name, itemIdentifier])
                .fetchCount(db) > 0
        } ?? false
    }

    ///
    /// Keeps the name for the item, unless another item of the folder was given it meanwhile.
    ///
    /// - Returns: Whether the name is the item's now; nil when the database could not be written.
    ///
    @discardableResult
    func keepShortenedName(_ name: String, for original: String, itemIdentifier: String, parent: String) -> Bool? {
        write("Could not keep the shortened name.", [.item: itemIdentifier]) { db in
            let now = Date().timeIntervalSince1970
            try db.execute(sql: "DELETE FROM shortenedName WHERE account = ? AND givenAt < ?", arguments: [account.ncKitAccount, now - Self.shortenedNameAge])

            // Looked for and written in one go: two requests at once never get the same name.
            let taken = try ShortenedNameRecord
                .filter(sql: "account = ? AND parent = ? AND name = ? AND itemIdentifier <> ?", arguments: [account.ncKitAccount, parent, name, itemIdentifier])
                .fetchCount(db) > 0

            guard !taken else {
                return false
            }

            try ShortenedNameRecord(account: account.ncKitAccount, itemIdentifier: itemIdentifier, parent: parent, original: original, name: name, givenAt: now).save(db)
            return true
        }
    }
}
