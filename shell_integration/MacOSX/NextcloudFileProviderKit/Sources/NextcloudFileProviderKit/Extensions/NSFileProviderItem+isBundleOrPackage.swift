//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import UniformTypeIdentifiers

extension NSFileProviderItemProtocol {
    ///
    /// Determine whether the file provider item is a package or a bundle.
    ///
    var isBundleOrPackage: Bool {
        Self.isBundleOrPackage(contentType: contentType, filename: filename)
    }

    static func isBundleOrPackage(contentType: UTType?, filename: String) -> Bool {
        if contentType?.conforms(to: .bundle) == true {
            return true
        }

        if contentType?.conforms(to: .package) == true {
            return true
        }

        // The type decides for a folder: the system hands over most bundles as folders with items.
        guard contentType != .folder else {
            return false
        }

        let fileExtension = filename.fileExtension

        if fileExtension.isEmpty == false {
            if let type = UTType(filenameExtension: fileExtension) {
                if type.conforms(to: .applicationBundle) {
                    return true
                }

                if type.conforms(to: .application) {
                    return true
                }
            }
        }

        return false
    }
}
