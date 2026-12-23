//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

///
/// The version the server gave a file when an attribute was recorded beside its contents.
///
/// Recording an attribute changes the version of the file on the server and leaves its contents alone, so the system
/// keeps the version it knows the contents by. While the file still has the version kept here, those are the same
/// contents, and a save by an app may be sent against it. A version the file got another way (a lock, a listing) is
/// never kept here: then the contents may be another client's, and a save has to be refused as before.
///
struct AttributeVersionRecord: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "attributeVersion"

    let account: String
    let ocId: String
    let etag: String
}

extension FilesDatabaseManager {
    func attributeVersion(ocId: String) -> String? {
        read("Could not read the version an attribute gave.", [.item: ocId]) { db in
            try AttributeVersionRecord
                .filter(sql: "account = ? AND ocId = ?", arguments: [account.ncKitAccount, ocId])
                .fetchOne(db)?.etag
        } ?? nil
    }

    func forgetAttributeVersion(ocId: String) {
        _ = write("Could not forget the version an attribute gave.", [.item: ocId]) { db in
            try db.execute(sql: "DELETE FROM attributeVersion WHERE account = ? AND ocId = ?", arguments: [account.ncKitAccount, ocId])
        }
    }

    func keepAttributeVersion(_ etag: String, ocId: String) {
        _ = write("Could not keep the version an attribute gave.", [.item: ocId]) { db in
            try AttributeVersionRecord(account: account.ncKitAccount, ocId: ocId, etag: etag).save(db)
        }
    }
}
