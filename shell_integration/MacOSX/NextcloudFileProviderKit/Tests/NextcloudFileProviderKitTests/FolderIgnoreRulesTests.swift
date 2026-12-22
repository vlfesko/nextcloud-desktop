//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import TestInterface
import XCTest

final class FolderIgnoreRulesTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")

    var rootItem: MockRemoteItem!
    var dbManager: FilesDatabaseManager!
    var localRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootItem = MockRemoteItem.rootItem(account: Self.account)
        dbManager = try FilesDatabaseManager(account: Self.account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())
        localRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: localRoot.appendingPathComponent("project/app"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: localRoot)
        super.tearDown()
    }

    private func rules(_ remoteInterface: MockRemoteInterface, local: Bool = true) -> FolderIgnoreRules {
        let root = local ? localRoot : nil
        return FolderIgnoreRules(account: Self.account, remoteInterface: remoteInterface, dbManager: dbManager, localRoot: { root }, log: FileProviderLogMock())
    }

    private func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: localRoot.appendingPathComponent(path))
    }

    /// A project copied in whole: its rule file is on disk before the extension has heard of it.
    func testRulesOnDiskApplyToTheirFolderAndBelow() async throws {
        try write("node_modules\n*.log\n!keep.log\n", to: "project/.mcignore")
        try write("!debug.log\n", to: "project/app/.mcignore")
        let rules = rules(MockRemoteInterface(account: Self.account, rootItem: rootItem))

        for (path, isDirectory, expected) in [
            ("project/node_modules", true, true),
            ("project/app/node_modules/pako/index.js", false, true),
            ("project/a.log", false, true),
            ("project/keep.log", false, false),
            ("project/app/debug.log", false, false),
            ("project/src/main.ts", false, false),
            ("node_modules", true, false),
            ("project/.mcignore", false, false),
            ("project/app/.sync-exclude.lst", false, false)
        ] {
            let ignored = try await rules.isIgnored(relativePath: path, isDirectory: isDirectory)
            XCTAssertEqual(ignored, expected, path)
        }
    }

    /// The answer "no rules here" must not be remembered: the rule file can arrive a moment later.
    func testARuleFileCountsFromTheMomentItIsThere() async throws {
        let rules = rules(MockRemoteInterface(account: Self.account, rootItem: rootItem))
        let before = try await rules.isIgnored(relativePath: "project/node_modules", isDirectory: true)
        try write("node_modules\n", to: "project/.mcignore")
        let after = try await rules.isIgnored(relativePath: "project/node_modules", isDirectory: true)
        try FileManager.default.removeItem(at: localRoot.appendingPathComponent("project/.mcignore"))
        let removed = try await rules.isIgnored(relativePath: "project/node_modules", isDirectory: true)

        XCTAssertEqual([before, after, removed], [false, true, false])
    }

    /// The copy on disk can be older than the server's version, newer, or the same.
    func testTheNewerOfDiskAndServerCounts() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let file = addRemoteRuleFile("server/\n")
        let rules = rules(remoteInterface)
        let localUrl = localRoot.appendingPathComponent("project/.mcignore")
        func answers() async throws -> [Bool] {
            var result: [Bool] = []
            for name in ["server", "disk"] {
                try await result.append(rules.isIgnored(relativePath: "project/\(name)", isDirectory: true))
            }
            return result
        }

        // Older on disk: another Mac changed the rules and the new version is not here yet.
        try write("disk/\n", to: "project/.mcignore")
        try FileManager.default.setAttributes([.modificationDate: file.modificationDate.addingTimeInterval(-600)], ofItemAtPath: localUrl.path)
        let older = try await answers()
        XCTAssertEqual(older, [true, false])
        XCTAssertEqual(remoteInterface.downloadOperationCount, 1)

        // The same date and size, other contents: only the server's version can be trusted.
        try write("disq/\n", to: "project/.mcignore")
        try FileManager.default.setAttributes([.modificationDate: file.modificationDate], ofItemAtPath: localUrl.path)
        let sameDate = try await answers()
        XCTAssertEqual(sameDate, [true, false])
        XCTAssertEqual(remoteInterface.downloadOperationCount, 1, "Fetched once for a version.")
        try write("disk/\n", to: "project/.mcignore")

        // Newer on disk: changed here, not uploaded yet.
        try FileManager.default.setAttributes([.modificationDate: file.modificationDate.addingTimeInterval(600)], ofItemAtPath: localUrl.path)
        let newer = try await answers()
        XCTAssertEqual(newer, [false, true])

        // An unreadable file on disk must not count as "no rules": the server's version decides.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: localUrl.path)
        let unreadable = try await answers()
        XCTAssertEqual(unreadable, [true, false])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: localUrl.path)
    }

    /// A rule file made here which cannot be read, with no version on the server to ask instead.
    func testAnUnreadableNewRuleFileHoldsItemsBack() async throws {
        try write("node_modules\n", to: "project/.mcignore")
        let url = localRoot.appendingPathComponent("project/.mcignore")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let rules = rules(MockRemoteInterface(account: Self.account, rootItem: rootItem))

        do {
            _ = try await rules.isIgnored(relativePath: "project/node_modules", isDirectory: true)
            XCTFail("The folder would be uploaded.")
        } catch {}
    }

    /// A folder which happens to be named like a rule file must not hold anything back.
    func testAFolderNamedLikeARuleFileIsNoRuleFile() async throws {
        let url = localRoot.appendingPathComponent("project/.mcignore")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        let rules = rules(MockRemoteInterface(account: Self.account, rootItem: rootItem))

        let ignored = try await rules.isIgnored(relativePath: "project/node_modules", isDirectory: true)
        XCTAssertFalse(ignored)
    }

    /// The listing told of a new rule file before the system put it on this disk.
    func testARuleFileKnownFromTheServerCountsBeforeItIsOnDisk() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        _ = addRemoteRuleFile("dist/\n")
        let rules = rules(remoteInterface)

        let ignored = try await rules.isIgnored(relativePath: "project/dist", isDirectory: true)
        XCTAssertTrue(ignored)
    }

    /// The server took the file, the answer was lost, and a rule was added since: the retry finishes the upload.
    func testAnInterruptedUploadIsFinishedDespiteANewRule() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        _ = addRemoteRuleFile("*.bin\n")
        let rules = rules(remoteInterface, local: false)
        let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("data".utf8).write(to: contents)
        defer { try? FileManager.default.removeItem(at: contents) }
        func create(_ identifier: String) async -> Error? {
            let template = MockFileProviderItem(identifier: .init(identifier), filename: "\(identifier).bin")
            template.parent = .init("project-id")
            return await Item.create(basedOn: template, contents: contents, account: Self.account, remoteInterface: remoteInterface, folderRules: rules, progress: Progress(), dbManager: dbManager, log: FileProviderLogMock()).1
        }
        XCTAssertTrue(dbManager.recordPendingCreateUpload(PendingCreateUploadRecord(account: Self.account.ncKitAccount, itemIdentifier: "interrupted", remotePath: Self.account.davFilesUrl + "/project/interrupted.bin", checksum: "")))

        let interrupted = await create("interrupted")
        let fresh = await create("fresh")

        // Nothing of the interrupted upload reached the server, so the new rule counts for it too.
        XCTAssertEqual((interrupted as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertEqual((fresh as? NSFileProviderError)?.code, .excludedFromSync)

        // The server took the file and the answer was lost: the upload is finished.
        let folder = try XCTUnwrap(rootItem.children.first)
        let arrived = MockRemoteItem(identifier: "arrived-id", name: "arrived.bin", remotePath: folder.remotePath + "/arrived.bin", data: Data("data".utf8), account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl)
        arrived.parent = folder
        folder.children.append(arrived)
        XCTAssertTrue(dbManager.recordPendingCreateUpload(PendingCreateUploadRecord(account: Self.account.ncKitAccount, itemIdentifier: "arrived", remotePath: arrived.remotePath, checksum: "")))
        let finished = await create("arrived")
        XCTAssertNotEqual((finished as? NSFileProviderError)?.code, .excludedFromSync)
    }

    func testTheListFormatIsReadToo() async throws {
        try write("*.tmp\nbuild/\n", to: "project/.sync-exclude.lst")
        let rules = rules(MockRemoteInterface(account: Self.account, rootItem: rootItem))

        for (path, expected) in [("project/a.tmp", true), ("project/app/build/out.o", true), ("project/app/main.c", false), ("other/a.tmp", false)] {
            let ignored = try await rules.isIgnored(relativePath: path, isDirectory: false)
            XCTAssertEqual(ignored, expected, path)
        }
    }

    /// A rule file another Mac made: known from a listing, its contents on the server.
    private func addRemoteRuleFile(_ text: String) -> MockRemoteItem {
        let folder = MockRemoteItem(identifier: "project-id", name: "project", remotePath: Self.account.davFilesUrl + "/project", directory: true, account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl)
        let file = MockRemoteItem(identifier: "rules-id", versionIdentifier: "v1", name: ".mcignore", remotePath: folder.remotePath + "/.mcignore", data: Data(text.utf8), account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl)
        folder.parent = rootItem
        rootItem.children.append(folder)
        file.parent = folder
        folder.children.append(file)
        dbManager.addItemMetadata(folder.toItemMetadata(account: Self.account))
        dbManager.addItemMetadata(file.toItemMetadata(account: Self.account))
        return file
    }

    func testRulesFromTheServerAreFetchedOnceForAVersion() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let file = addRemoteRuleFile("dist/\n")
        let rules = rules(remoteInterface, local: false)

        let first = try await rules.isIgnored(relativePath: "project/dist", isDirectory: true)
        await rules.forget()
        let second = try await rules.isIgnored(relativePath: "project/dist/app.js", isDirectory: false)
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 1)

        file.data = Data("other/\n".utf8)
        file.versionIdentifier = "v2"
        dbManager.addItemMetadata(file.toItemMetadata(account: Self.account))
        await rules.forget()
        let afterChange = try await rules.isIgnored(relativePath: "project/dist", isDirectory: true)
        XCTAssertFalse(afterChange)
        XCTAssertEqual(remoteInterface.downloadOperationCount, 2)
    }

    /// Rules which exist but cannot be read must hold the item back, not let it through.
    func testUnreadableRulesHoldTheItemBack() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        _ = addRemoteRuleFile("dist/\n")
        remoteInterface.downloadError = NKError(statusCode: 503, fallbackDescription: "Unavailable")
        let rules = rules(remoteInterface, local: false)

        do {
            _ = try await rules.isIgnored(relativePath: "project/dist", isDirectory: true)
            XCTFail("The item would be uploaded without its rules.")
        } catch {}

        let template = MockFileProviderItem(identifier: .init("new"), filename: "dist", contentType: .folder)
        template.parent = .init("project-id")
        let (item, error) = await Item.create(basedOn: template, contents: nil, account: Self.account, remoteInterface: remoteInterface, folderRules: rules, progress: Progress(), dbManager: dbManager, log: FileProviderLogMock())
        XCTAssertNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
        XCTAssertFalse(rootItem.children[0].children.contains { $0.name == "dist" })
    }

    func testAnIgnoredNewItemStaysOnThisMac() async throws {
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        _ = addRemoteRuleFile("node_modules\n")
        let rules = rules(remoteInterface, local: false)

        for (name, expectedOnServer) in [("node_modules", false), ("src", true)] {
            let template = MockFileProviderItem(identifier: .init("new-\(name)"), filename: name, contentType: .folder)
            template.parent = .init("project-id")
            let (_, error) = await Item.create(basedOn: template, contents: nil, account: Self.account, remoteInterface: remoteInterface, folderRules: rules, progress: Progress(), dbManager: dbManager, log: FileProviderLogMock())
            XCTAssertEqual((error as? NSFileProviderError)?.code == .excludedFromSync, !expectedOnServer, name)
            XCTAssertEqual(rootItem.children[0].children.contains { $0.name == name }, expectedOnServer, name)
        }
    }
}
