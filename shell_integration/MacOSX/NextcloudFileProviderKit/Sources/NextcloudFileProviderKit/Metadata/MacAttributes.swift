//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

///
/// What this Mac knows about an item and the server does not, from the target of a symbolic link to the tags of Finder.
///
/// The server app `mac_attributes` keeps them as one JSON object beside the file, in the WebDAV property ``property``.
///
public struct MacAttributes: Codable, Equatable, Sendable {
    static let namespace = "https://fesko.dev/ns"
    static let property = "mac-attributes"

    /// Carries the attributes, in Base64, with an upload or the creation of a folder, so that no listing shows a new link as an ordinary file or a new package as a folder.
    public static let header = "X-Mac-Attributes"

    /// The target of a symbolic link as it is on disk, `nil` for anything else.
    public var link: String?

    /// Whether the owner may execute the file. Absent means no.
    public var executable: Bool?

    /// Whether the system hands over the folder as one package with its contents. Absent means a folder with items, whatever its name declares.
    public var package: Bool?

    /// Whether Finder shows neither the item nor, for the second, its name extension.
    public var hidden: Bool?
    public var extensionHidden: Bool?

    /// The tags of Finder, as the system hands them over.
    public var tags: Data?

    /// The extended attributes the system wants synchronized. It limits them to about 32 KiB for an item.
    public var xattrs: [String: Data]?

    /// The type and creator codes of Finder.
    public var typeCode: UInt32?
    public var creatorCode: UInt32?

    /// Both empty values are written as the empty string, for which the server removes its row.
    public var json: String {
        guard self != MacAttributes() else {
            return ""
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        guard let data = try? encoder.encode(self) else {
            preconditionFailure("Strings, Booleans, numbers and data can always be encoded.")
        }

        return String(decoding: data, as: UTF8.self)
    }

    public init(link: String? = nil, executable: Bool? = nil, package: Bool? = nil) {
        self.link = link
        self.executable = executable
        self.package = package
    }

    public init(json: String) {
        self = (try? JSONDecoder().decode(Self.self, from: Data(json.utf8))) ?? Self()
    }

    /// What tells the kind of the item. The rest can be larger than a header may be and follows on its own.
    var headers: [String: String] {
        [Self.header: Data(MacAttributes(link: link, package: package).json.utf8).base64EncodedString()]
    }

    /// The fields of an item which end up here.
    static let fields: NSFileProviderItemFields = [.fileSystemFlags, .extendedAttributes, .tagData, .typeAndCreator]

    /// These attributes with `fields` taken from `item`.
    func taking(_ fields: NSFileProviderItemFields, from item: NSFileProviderItem, isFolder: Bool) -> MacAttributes {
        var result = self

        if fields.contains(.fileSystemFlags), let flags = item.fileSystemFlags {
            // The system always allows a folder to be entered.
            result.executable = !isFolder && flags.contains(.userExecutable) ? true : nil
            result.hidden = flags.contains(.hidden) ? true : nil
            result.extensionHidden = flags.contains(.pathExtensionHidden) ? true : nil
        }

        if fields.contains(.extendedAttributes) {
            result.xattrs = item.extendedAttributes.flatMap { $0.isEmpty ? nil : $0 }
        }

        if fields.contains(.tagData) {
            result.tags = (item.tagData ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        }

        if fields.contains(.typeAndCreator), let codes = item.typeAndCreator {
            result.typeCode = codes.type == 0 ? nil : codes.type
            result.creatorCode = codes.creator == 0 ? nil : codes.creator
        }

        return result
    }

    ///
    /// These attributes with what a member of a package has on disk.
    ///
    /// The system tells nothing else of a member, so the rest, such as the tags it had as an item of its own, stays.
    ///
    func taking(member: MacAttributes) -> MacAttributes {
        var result = self
        result.link = member.link
        result.executable = member.executable
        result.xattrs = member.xattrs

        return result
    }

    /// The fields in which these attributes differ from `other`.
    func fieldsDiffering(from other: MacAttributes) -> NSFileProviderItemFields {
        var fields: NSFileProviderItemFields = []

        if (executable, hidden, extensionHidden) != (other.executable, other.hidden, other.extensionHidden) { fields.insert(.fileSystemFlags) }
        if xattrs != other.xattrs { fields.insert(.extendedAttributes) }
        if tags != other.tags { fields.insert(.tagData) }
        if (typeCode, creatorCode) != (other.typeCode, other.creatorCode) { fields.insert(.typeAndCreator) }

        return fields
    }
}

extension ItemMetadata {
    ///
    /// The Mac attributes of the item.
    ///
    /// Kept in `downloadURL`, a column nothing else reads, so the database keeps the upstream schema.
    ///
    public var macAttributes: MacAttributes {
        get { MacAttributes(json: downloadURL) }
        set { downloadURL = newValue.json }
    }
}

extension MacAttributes {
    /// The body of a listing request: every property NextcloudKit asks for, and the attributes.
    static func listingBody(for options: NKRequestOptions, in common: NKCommon) -> Data {
        let body = NKDataFileXML(nkCommonInstance: common).getRequestBodyFile(createProperties: options.createProperties, removeProperties: options.removeProperties)
        let element = "<f:\(property) xmlns:f=\"\(namespace)\"/></d:prop>"

        return Data(body.replacingOccurrences(of: "</d:prop>", with: element).utf8)
    }

    static func updateBody(json: String) -> Data {
        let escaped = json
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")

        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <d:propertyupdate xmlns:d="DAV:" xmlns:f="\(namespace)"><d:set><d:prop><f:\(property)>\(escaped)</f:\(property)></d:prop></d:set></d:propertyupdate>
        """.utf8)
    }

    /// The attributes in a listing, as the server sent them, by `ocId`. Items without any are left out.
    static func listed(in response: Data) -> [String: String] {
        // Most folders hold no such item, and a listing can be large.
        guard response.range(of: Data("\(property)>{".utf8)) != nil || response.range(of: Data("\(property) xmlns".utf8)) != nil else {
            return [:]
        }

        let delegate = ListingParser()
        let parser = XMLParser(data: response)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()

        return delegate.attributes
    }

    /// Whether every property of a `PROPPATCH` was accepted. The request itself succeeds even when one was refused.
    static func wasUpdateAccepted(_ response: Data?) -> Bool {
        guard let response else {
            return false
        }

        let delegate = ListingParser()
        let parser = XMLParser(data: response)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate

        return parser.parse() && !delegate.statuses.isEmpty && delegate.statuses.allSatisfy { $0.contains(" 20") }
    }
}

private final class ListingParser: NSObject, XMLParserDelegate {
    private(set) var attributes: [String: String] = [:]
    private(set) var statuses: [String] = []
    private var text = ""
    private var ocId = ""
    private var value = ""

    func parser(_: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName _: String?, attributes _: [String: String] = [:]) {
        text = ""

        if name == "response", namespaceURI == "DAV:" {
            ocId = ""
            value = ""
        }
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName _: String?) {
        switch (namespaceURI, name) {
            case ("http://owncloud.org/ns", "id"): ocId = text
            case (MacAttributes.namespace, MacAttributes.property): value = text
            case ("DAV:", "status"): statuses.append(text)
            case ("DAV:", "response") where !ocId.isEmpty && !value.isEmpty: attributes[ocId] = value
            default: break
        }
    }
}
