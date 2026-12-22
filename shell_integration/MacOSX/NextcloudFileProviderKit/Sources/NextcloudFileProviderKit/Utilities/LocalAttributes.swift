//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Darwin
import Foundation

///
/// What the files inside a package have on disk besides their contents. The system hands a package over as one, so nobody else reads or writes it.
///
enum LocalAttributes {
    /// As much as the system synchronizes for an item of its own.
    private static let maximumBytes = 32 * 1024

    /// Each Mac marks what this extension writes on its own.
    private static let quarantine = "com.apple.quarantine"

    private static let syncIntent = xattr_operation_intent_t(XATTR_OPERATION_INTENT_SYNC)

    /// The extended attributes of the file which macOS wants synchronized, or `nil` when there are none. The largest are left out when they are too many.
    ///
    /// Throws when they cannot be read, because an attribute which only seems to be gone would be removed from the server.
    static func syncable(at url: URL) throws -> [String: Data]? {
        let path = url.path
        let length = listxattr(path, nil, 0, XATTR_NOFOLLOW)

        guard length > 0 else {
            if length < 0, errno != ENOTSUP {
                throw lastError
            }

            return nil
        }

        var names = [CChar](repeating: 0, count: length)
        let read = listxattr(path, &names, length, XATTR_NOFOLLOW)

        guard read >= 0 else {
            throw lastError
        }

        var found: [(name: String, value: Data)] = try names.prefix(read).split(separator: 0).compactMap { bytes in
            let name = String(decoding: bytes.map(UInt8.init(bitPattern:)), as: UTF8.self)

            guard name != quarantine, xattr_preserve_for_intent(name, syncIntent) != 0, let value = try value(of: name, at: path) else {
                return nil
            }

            return (name, value)
        }

        found.sort { ($0.value.count, $0.name) < ($1.value.count, $1.name) }
        var total = 0
        let kept = found.prefix {
            total += $0.value.count
            return total <= maximumBytes
        }

        return kept.isEmpty ? nil : Dictionary(uniqueKeysWithValues: kept.map { ($0.name, $0.value) })
    }

    private static var lastError: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// The value, or `nil` when it is too large or was removed meanwhile.
    private static func value(of name: String, at path: String) throws -> Data? {
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)

        guard size >= 0 else {
            if errno == ENOATTR {
                return nil
            }

            throw lastError
        }

        guard size <= maximumBytes else {
            return nil
        }

        var value = Data(count: size)
        let read = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }

        guard read == size else {
            throw read < 0 ? lastError : POSIXError(.EAGAIN)
        }

        return value
    }

    /// Give a downloaded file what the server keeps beside it. An attribute this Mac does not take must not keep the whole package from being downloaded.
    static func apply(_ attributes: MacAttributes, at url: URL) throws {
        for (name, value) in attributes.xattrs ?? [:] {
            let result = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }

            if result != 0, errno == ENOSPC || errno == EIO {
                throw lastError
            }
        }

        if attributes.executable == true {
            try FileManager.default.setAttributes([.posixPermissions: executablePermissions], ofItemAtPath: url.path)
        }
    }

    private static let executablePermissions = 0o755
}
