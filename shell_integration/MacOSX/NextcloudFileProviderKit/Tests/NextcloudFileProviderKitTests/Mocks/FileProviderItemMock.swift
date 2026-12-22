//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import UniformTypeIdentifiers

final class MockFileProviderItem: NSObject, NSFileProviderItemProtocol {
    var itemIdentifier: NSFileProviderItemIdentifier
    var filename: String
    var isUploaded: Bool
    var contentType: UTType
    var fileSystemFlags: NSFileProviderFileSystemFlags
    var symlinkTargetPath: String?
    var extendedAttributes: [String: Data] = [:]
    var tagData: Data?
    var typeAndCreator = NSFileProviderTypeAndCreator(type: 0, creator: 0)

    init(identifier: NSFileProviderItemIdentifier, filename: String, isUploaded: Bool = false, contentType: UTType = .data, fileSystemFlags: NSFileProviderFileSystemFlags = [.userReadable, .userWritable], symlinkTargetPath: String? = nil) {
        itemIdentifier = identifier
        self.filename = filename
        self.isUploaded = isUploaded
        self.contentType = contentType
        self.fileSystemFlags = fileSystemFlags
        self.symlinkTargetPath = symlinkTargetPath
    }

    var parent = NSFileProviderItemIdentifier.rootContainer

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        parent
    }

    var capabilities: NSFileProviderItemCapabilities {
        []
    }
}
