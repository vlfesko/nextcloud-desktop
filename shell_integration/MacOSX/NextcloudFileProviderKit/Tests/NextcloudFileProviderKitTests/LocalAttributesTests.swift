//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Darwin
import Foundation
@testable import NextcloudFileProviderKit
import Testing

struct LocalAttributesTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func file(_ path: String, _ contents: String) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try Data(contents.utf8).write(to: url)
        return url
    }

    @Test func onlySyncableAttributesAreReadAndTheyComeBack() throws {
        let source = try file("a", "a")
        let binary = Data([0, 255, 1])
        for (name, value) in ["mine#S": binary, "not-synchronized": binary, "com.apple.quarantine": Data("0081;0;test;".utf8), "com.apple.metadata:_kMDItemUserTags": Data("tags".utf8)] {
            #expect(value.withUnsafeBytes { setxattr(source.path, name, $0.baseAddress, value.count, 0, 0) } == 0)
        }

        let found = try #require(try LocalAttributes.syncable(at: source))
        #expect(found["mine#S"] == binary)
        #expect(found["com.apple.metadata:_kMDItemUserTags"] == Data("tags".utf8))
        #expect(found["not-synchronized"] == nil)
        #expect(found["com.apple.quarantine"] == nil)

        var attributes = MacAttributes(executable: true)
        attributes.xattrs = found
        let copy = try file("b", "a")
        try LocalAttributes.apply(attributes, at: copy)
        #expect(try LocalAttributes.syncable(at: copy) == found)
        #expect(FileManager.default.isExecutableFile(atPath: copy.path))
    }

    /// The server can hold an attribute this Mac refuses, here for its length.
    @Test func aRefusedAttributeDoesNotKeepTheOthersAway() throws {
        var attributes = MacAttributes()
        attributes.xattrs = ["com.apple.FinderInfo": Data([1]), "mine#S": Data([2])]
        let url = try file("a", "a")
        try LocalAttributes.apply(attributes, at: url)
        #expect(try LocalAttributes.syncable(at: url)?["mine#S"] == Data([2]))
    }

    @Test func unreadableAttributesAreNoMissingOnes() {
        #expect(throws: POSIXError.self) { try LocalAttributes.syncable(at: folder.appendingPathComponent("missing")) }
    }

    @Test func aMemberKeepsWhatItsPackageDoesNotTell() {
        var stored = MacAttributes(executable: true)
        stored.tags = Data("tags".utf8)
        let result = stored.taking(member: .init())
        #expect(result.executable == nil)
        #expect(result.tags == stored.tags)
    }
}
