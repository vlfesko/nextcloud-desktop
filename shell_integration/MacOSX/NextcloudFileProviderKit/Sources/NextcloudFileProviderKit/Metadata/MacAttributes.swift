//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

///
/// What this Mac knows about an item and the server does not: the target of a symbolic link, the right to execute and whether a folder is a package.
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

    /// Both empty values are written as the empty string, for which the server removes its row.
    public var json: String {
        guard self != MacAttributes() else {
            return ""
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        guard let data = try? encoder.encode(self) else {
            preconditionFailure("A string and a Boolean can always be encoded.")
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

    var headers: [String: String] {
        [Self.header: Data(json.utf8).base64EncodedString()]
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
