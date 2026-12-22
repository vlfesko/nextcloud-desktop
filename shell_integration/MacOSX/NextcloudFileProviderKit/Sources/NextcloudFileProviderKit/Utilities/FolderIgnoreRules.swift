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
        case text(String, modified: Date)
        case absent
        /// Its contents are on the server only.
        case notDownloaded
        case unreadable
    }

    /// A larger file is no list of rules.
    private static let maximumBytes = 1024 * 1024

    /// Parsed rule files which are remembered, by their text.
    private static let rememberedTexts = 64

    private let account: Account
    private let remoteInterface: RemoteInterface
    private let dbManager: FilesDatabaseManager
    private let localRoot: @Sendable () async -> URL?
    private let logger: FileProviderLogger
    private let log: any FileProviderLogging
    private var parsedGit: [String: GitIgnoreRules] = [:]
    private var parsedLists: [String: IgnoredFilesMatcher] = [:]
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

    /// The rules changed somewhere. Every answer reads the rule files anew, so only what was parsed is dropped.
    public func forget() {
        parsedGit = [:]
        parsedLists = [:]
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

        var root = await localRoot()
        let isScoped = root?.startAccessingSecurityScopedResource() ?? false
        defer {
            if isScoped {
                root?.stopAccessingSecurityScopedResource()
            }
        }

        // Without access to the folder itself no file in it tells anything, and the server's versions decide.
        if let unreadableRoot = root, access(unreadableRoot.path, X_OK) != 0 {
            logger.error("Could not read the folder of the account on this Mac. Ignore files are taken from the server only.", [.url: unreadableRoot.path])
            root = nil
        }

        // A listing can bring another rule file while the rules of one folder are fetched, so the answer is taken again after a fetch.
        for _ in 0 ..< Self.passes {
            let fetchedBefore = fetches

            // One read for all folders above the item.
            guard let rows = dbManager.itemMetadatas(named: [Self.gitFormatName, Self.listFormatName]) else {
                throw NSFileProviderError(.cannotSynchronize)
            }

            var gitRules: [(folder: String, rules: GitIgnoreRules)] = []
            var isOnList = false

            for depth in 0 ..< components.count {
                let folder = components.prefix(depth).joined(separator: "/")
                let rules = try await rules(ofFolder: folder, localRoot: root, rows: rows)

                if let git = rules.git {
                    gitRules.append((folder, git))
                }

                // The list format knows no folders of its own: every part of the path below the list's folder is asked about.
                if let list = rules.list, ((depth + 1) ... components.count).contains(where: { list.isExcluded(components[depth ..< $0].joined(separator: "/")) }) {
                    isOnList = true
                }
            }

            if fetches == fetchedBefore {
                return isOnList || GitIgnoreRules.isIgnored(relativePath, isDirectory: isDirectory, by: gitRules)
            }
        }

        throw NSFileProviderError(.cannotSynchronize)
    }

    /// How often an answer is taken again because rules were fetched meanwhile.
    private static let passes = 4

    /// The fetches from the server so far.
    private var fetches = 0

    /// Read anew for every item: a rule file copied in a moment ago must count at once.
    private func rules(ofFolder folder: String, localRoot: URL?, rows: [String: SendableItemMetadata]) async throws -> Rules {
        var rules = Rules()

        if let text = try await text(of: Self.gitFormatName, inFolder: folder, localRoot: localRoot, rows: rows) {
            let parsed = parsedGit[text] ?? GitIgnoreRules(text: text)
            remember { parsedGit[text] = parsed }
            rules.git = parsed.isEmpty ? nil : parsed
        }

        if let text = try await text(of: Self.listFormatName, inFolder: folder, localRoot: localRoot, rows: rows) {
            // The list format has no way to say "folders only": such a pattern counts for the name.
            let patterns = text.components(separatedBy: .newlines).map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            let parsed = parsedLists[text] ?? IgnoredFilesMatcher(ignoreList: patterns, log: log)
            remember { parsedLists[text] = parsed }
            rules.list = parsed
        }

        return rules
    }

    private func remember(_ store: () -> Void) {
        if parsedGit.count + parsedLists.count >= Self.rememberedTexts {
            forget()
        }

        store()
    }

    ///
    /// The text of a rule file.
    ///
    /// The file on this Mac counts when it is new here or was changed here since the server's version; otherwise the server's version does, which may not have reached this disk yet. It is fetched once for each version.
    ///
    private func text(of name: String, inFolder folder: String, localRoot: URL?, rows: [String: SendableItemMetadata]) async throws -> String? {
        let relativePath = folder.isEmpty ? name : folder + "/" + name
        let remotePath = account.davFilesUrl + "/" + relativePath
        let local = localRoot.map { Self.localFile(at: $0.appendingPathComponent(relativePath)) }
        let row = rows[remotePath].flatMap { $0.etag.isEmpty ? nil : $0 }

        switch local {
            case let .text(text, modified):
                // New here, or changed here since the server's version.
                guard let row, modified <= row.date.addingTimeInterval(Self.sameMoment) else {
                    return text
                }
            case .unreadable:
                // Rules which exist and cannot be read must hold the item back.
                guard row != nil else {
                    logger.error("Could not read an ignore file on this Mac. New items below it wait.", [.url: remotePath])
                    throw NSFileProviderError(.cannotSynchronize)
                }
            case .absent, .notDownloaded, nil:
                // The server's version may not have reached this disk yet.
                break
        }

        guard let row else {
            return nil
        }

        guard row.size <= Self.maximumBytes else {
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
        fetches += 1

        return text
    }

    /// Dates of a file here and on the server which are this close are the same version.
    private static let sameMoment: TimeInterval = 1

    ///
    /// Reads a rule file on this Mac without ever asking the system to fetch it.
    ///
    /// A fetch would come back to this extension while it is busy with the item it asks the rules for. The file is checked and read through one descriptor, so it cannot change in between, and a symbolic link in its place is not followed.
    ///
    private static func localFile(at url: URL) -> LocalFile {
        let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previousPolicy) }

        var entry = stat()

        // A folder or a link of that name is no rule file, whatever its permissions.
        if lstat(url.path, &entry) == 0, entry.st_mode & S_IFMT != S_IFREG {
            return .absent
        }

        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)

        guard descriptor >= 0 else {
            switch errno {
                case ENOENT, ENOTDIR, ELOOP: return .absent
                case EDEADLK: return .notDownloaded
                default: return .unreadable
            }
        }

        defer { close(descriptor) }

        var info = stat()

        guard fstat(descriptor, &info) == 0 else {
            return .unreadable
        }

        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumBytes else {
            return .absent
        }

        guard info.st_flags & UInt32(SF_DATALESS) == 0 else {
            return .notDownloaded
        }

        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }

        guard count == Int(info.st_size) else {
            return count < 0 && errno == EDEADLK ? .notDownloaded : .unreadable
        }

        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)

        return .text(String(decoding: data, as: UTF8.self), modified: modified)
    }
}
