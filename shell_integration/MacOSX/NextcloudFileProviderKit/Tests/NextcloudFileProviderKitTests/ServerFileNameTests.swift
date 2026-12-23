//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import TestInterface
import XCTest

final class ServerFileNameTests: XCTestCase {
    private let long = "Профіль для фасадів без ручок (ФБР) у верхній модуль під LED-підсвічування L=5950 мм алюміній, молочна лінза (LED-стрічка 2835 SMD, 120 LEDs-m, 12V, денне світло).skp"

    func testANameTheServerTakesIsLeftAsItIs() {
        XCTAssertEqual(ServerFileName.shortened("Звіт.pdf") { _ in true }, "Звіт.pdf")
        XCTAssertFalse(ServerFileName.isTooLong(String(repeating: "a", count: 250)))
        XCTAssertTrue(ServerFileName.isTooLong(String(repeating: "a", count: 251)))
        // 126 Cyrillic letters are 252 bytes.
        XCTAssertTrue(ServerFileName.isTooLong(String(repeating: "я", count: 126)))
    }

    func testALongNameIsCutBeforeItsExtensionAndNumbered() {
        let name = ServerFileName.shortened(long) { _ in false }

        XCTAssertTrue(name.hasSuffix("~1.skp"), name)
        XCTAssertTrue(name.hasPrefix("Профіль для фасадів без ручок (ФБР)"), name)
        XCTAssertTrue(name.contains("алюміній"), name)
        XCTAssertLessThanOrEqual(name.utf8.count, 250)
        // No more is cut than has to be: one more letter would not fit.
        XCTAssertGreaterThan(name.utf8.count, 246)
    }

    func testTheNextNumberIsTakenWhenTheNameIsInTheFolder() {
        let first = ServerFileName.shortened(long) { _ in false }
        let second = ServerFileName.shortened(long) { $0 == first }

        XCTAssertTrue(second.hasSuffix("~2.skp"), second)
        XCTAssertLessThanOrEqual(second.utf8.count, 250)
    }

    func testTheDecomposedFormOfANameFitsToo() {
        // «й» and «ї» as two code points each, the way a disk may hand them over.
        let decomposed = long.decomposedStringWithCanonicalMapping
        let name = ServerFileName.shortened(decomposed) { _ in false }

        XCTAssertLessThanOrEqual(name.utf8.count, 250)
        XCTAssertLessThanOrEqual(name.precomposedStringWithCanonicalMapping.utf8.count, 250)
        XCTAssertTrue(name.hasSuffix("~1.skp"))
    }

    func testANameWithoutAnExtensionAndOneOfDotsOnly() {
        let plain = ServerFileName.shortened(String(repeating: "я", count: 200)) { _ in false }
        XCTAssertTrue(plain.hasSuffix("~1"))
        XCTAssertLessThanOrEqual(plain.utf8.count, 250)

        // An ending too long to be an extension stays a part of the name and is cut with it.
        let sentence = ServerFileName.shortened(String(repeating: "я", count: 100) + ". " + String(repeating: "ю", count: 100)) { _ in false }
        XCTAssertTrue(sentence.hasSuffix("~1"))
        XCTAssertLessThanOrEqual(sentence.utf8.count, 250)

        let hidden = ServerFileName.shortened("." + String(repeating: "я", count: 200)) { _ in false }
        XCTAssertTrue(hidden.hasPrefix(".я"))
        XCTAssertTrue(hidden.hasSuffix("~1"))
    }

    func testTheCutNeverEndsInASpaceOrADot() {
        // The cut falls right after a space.
        let name = ServerFileName.shortened(String(repeating: "я", count: 121) + " " + String(repeating: "ю", count: 30) + ".txt") { _ in false }

        XCTAssertFalse(name.contains(" ~1"), name)
        XCTAssertTrue(name.hasSuffix("~1.txt"))
    }

    func testARenamedTemplateAnswersForTheItemInAllButItsName() throws {
        let metadata = SendableItemMetadata(ocId: "id", fileName: long, account: ItemCreateTests.account)
        var sized = metadata
        sized.size = 42
        let remoteInterface = MockRemoteInterface(account: ItemCreateTests.account, rootItem: nil)
        let item = Item(metadata: sized, parentItemIdentifier: .rootContainer, account: ItemCreateTests.account, remoteInterface: remoteInterface, dbManager: ItemCreateTests.dbManager)
        let renamed: NSFileProviderItem = RenamedTemplate(item, filename: "short~1.skp")

        XCTAssertEqual(renamed.filename, "short~1.skp")
        XCTAssertEqual(renamed.itemIdentifier, item.itemIdentifier)
        XCTAssertEqual(renamed.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(renamed.documentSize??.int64Value, 42)
        XCTAssertEqual(renamed.contentType, item.contentType)
        XCTAssertEqual(renamed.capabilities, item.capabilities)
        XCTAssertNotNil(renamed.contentModificationDate ?? nil)
    }
}
