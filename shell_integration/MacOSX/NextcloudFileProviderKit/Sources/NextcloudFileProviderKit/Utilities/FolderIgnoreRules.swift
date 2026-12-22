//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

///
/// Answers whether the ignore files in the folders above a new item keep it on this Mac.
///
/// An ignore file is `.mcignore`, in the format of `.gitignore`, or `.sync-exclude.lst`, in the format of the client's own list. It applies to its folder and everything below. Both are synchronized like any file, so the rules reach every Mac; they never apply to themselves.
///
/// Only new items are asked about. What the server holds already stays there and keeps synchronizing, as a tracked file does in git.
///
public actor FolderIgnoreRules {
    static let gitFormatName = ".mcignore"
    static let listFormatName = ".sync-exclude.lst"

    public static func isRuleFile(_ name: String) -> Bool {
        name == gitFormatName || name == listFormatName
    }

    /// The rules of one folder.
    private struct Rules {
        var git: GitIgnoreRules?
        var list: IgnoredFilesMatcher?
    }

    private enum LocalFile {
        case text(String)
        case absent
        /// Its contents are on the server only, and reading it here would make the system fetch it through this extension.
        case notDownloaded
    }

    /// A larger file is no list of rules.
    private static let maximumBytes = 1024 * 1024

    /// How long the rules of a folder are trusted while many items arrive at once.
    private static let lifetime: TimeInterval = 3

    private let account: Account
    private let remoteInterface: RemoteInterface
    private let dbManager: FilesDatabaseManager
    private let localRoot: @Sendable () async -> URL?
    private let logger: FileProviderLogger
    private let log: any FileProviderLogging
    private var known: [String: (expires: Date, rules: Rules)] = [:]
    private var fetched: [String: (etag: String, text: String)] = [:]

    /// - Parameter localRoot: The folder on this Mac which shows the account's files, if it can be read.
    public init(account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, localRoot: @escaping @Sendable () async -> URL?, log: any FileProviderLogging) {
        self.account = account
        self.remoteInterface = remoteInterface
        self.dbManager = dbManager
        self.localRoot = localRoot
        self.log = log
        logger = FileProviderLogger(category: "FolderIgnoreRules", log: log)
    }

    /// The rules changed somewhere.
    public func forget() {
        known = [:]
    }

    ///
    /// Whether a new item stays on this Mac.
    ///
    /// - Parameter relativePath: Its path below the root of the account's files.
    /// - Throws: When rules exist which cannot be read now. The item must wait then, not be uploaded.
    ///
    public func isIgnored(relativePath: String, isDirectory: Bool) async throws -> Bool {
        let components = relativePath.split(separator: "/").map(String.init)

        guard let name = components.last, !Self.isRuleFile(name) else {
            return false
        }

        let root = await localRoot()
        let isScoped = root?.startAccessingSecurityScopedResource() ?? false
        defer {
            if isScoped {
                root?.stopAccessingSecurityScopedResource()
            }
        }

        var gitRules: [(folder: String, rules: GitIgnoreRules)] = []

        for depth in 0 ..< components.count {
            let folder = components.prefix(depth).joined(separator: "/")
            let rules = try await rules(ofFolder: folder, localRoot: root)

            if let git = rules.git {
                gitRules.append((folder, git))
            }

            // The list format knows no folders of its own: every part of the path below the list's folder is asked about.
            if let list = rules.list {
                for count in (depth + 1) ... components.count where list.isExcluded(components[depth ..< count].joined(separator: "/")) {
                    return true
                }
            }
        }

        return GitIgnoreRules.isIgnored(relativePath, isDirectory: isDirectory, by: gitRules)
    }

    private func rules(ofFolder folder: String, localRoot: URL?) async throws -> Rules {
        if let entry = known[folder], entry.expires > Date() {
            return entry.rules
        }

        var rules = Rules()

        if let text = try await text(of: Self.gitFormatName, inFolder: folder, localRoot: localRoot) {
            let parsed = GitIgnoreRules(text: text)
            rules.git = parsed.isEmpty ? nil : parsed
        }

        if let text = try await text(of: Self.listFormatName, inFolder: folder, localRoot: localRoot) {
            rules.list = IgnoredFilesMatcher(ignoreList: text.components(separatedBy: .newlines), log: log)
        }

        known[folder] = (Date().addingTimeInterval(Self.lifetime), rules)

        return rules
    }

    /// The text of a rule file, from this Mac when it is here, as a file copied in a moment ago is, otherwise from the server.
    private func text(of name: String, inFolder folder: String, localRoot: URL?) async throws -> String? {
        let relativePath = folder.isEmpty ? name : folder + "/" + name

        if let localRoot {
            switch Self.localFile(at: localRoot.appendingPathComponent(relativePath)) {
                case let .text(text):
                    return text
                case .absent:
                    return nil
                case .notDownloaded:
                    break
            }
        }

        let remotePath = account.davFilesUrl + "/" + relativePath

        guard let row = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remotePath), !row.deleted, !row.directory, !row.etag.isEmpty, row.size <= Self.maximumBytes else {
            return nil
        }

        if let entry = fetched[row.ocId], entry.etag == row.etag {
            return entry.text
        }

        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }

        let (_, _, error) = await remoteInterface.downloadAsync(
            serverUrlFileName: remotePath,
            fileNameLocalPath: destination.path,
            account: account.ncKitAccount,
            options: .init(),
            requestHandler: { _ in },
            taskHandler: { _ in },
            progressHandler: { _ in }
        )

        if error.isNotFoundError {
            return nil
        }

        guard error == .success, let data = try? Data(contentsOf: destination) else {
            logger.error("Could not read the ignore rules of a folder. New items below it wait.", [.url: remotePath, .error: error])
            throw NSFileProviderError(.serverUnreachable)
        }

        let text = String(decoding: data, as: UTF8.self)
        fetched[row.ocId] = (row.etag, text)

        return text
    }

    private static func localFile(at url: URL) -> LocalFile {
        var info = stat()

        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumBytes else {
            return .absent
        }

        guard info.st_flags & UInt32(SF_DATALESS) == 0 else {
            return .notDownloaded
        }

        guard let data = try? Data(contentsOf: url) else {
            return .absent
        }

        return .text(String(decoding: data, as: UTF8.self))
    }
}
