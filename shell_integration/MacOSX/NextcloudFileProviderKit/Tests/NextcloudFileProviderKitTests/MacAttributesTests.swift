//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudKit
import Testing

struct MacAttributesTests {
    @Test func jsonHoldsOnlyWhatIsSet() {
        #expect(MacAttributes().json == "")
        #expect(MacAttributes(link: "../a/b").json == #"{"link":"../a/b"}"#)
        #expect(MacAttributes(json: MacAttributes(executable: true, package: true).json) == MacAttributes(executable: true, package: true))
        #expect(MacAttributes(json: "not json") == MacAttributes())
    }

    @Test func updateBodySurvivesMarkupInTheTarget() throws {
        let attributes = MacAttributes(link: "a&b<c>\"d\"")
        let body = MacAttributes.updateBody(json: attributes.json)
        let document = try XMLDocument(data: body)
        let value = try #require(document.nodes(forXPath: "//*[local-name()='mac-attributes']").first?.stringValue)

        #expect(MacAttributes(json: value) == attributes)
    }

    @Test func listingIsReadByItemWhateverThePrefix() {
        let listing = """
        <?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:fx="https://fesko.dev/ns">
        <d:response><d:propstat><d:prop><oc:id>plain</oc:id><fx:mac-attributes></fx:mac-attributes></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        <d:response><d:propstat><d:prop><oc:id>link</oc:id><fx:mac-attributes>{&quot;link&quot;:&quot;a&amp;b&quot;}</fx:mac-attributes></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        </d:multistatus>
        """

        for (prefix, declaration) in [("fx:", ""), ("x1:", " xmlns:x1=\"https://fesko.dev/ns\"")] {
            let data = Data(listing.replacingOccurrences(of: "<fx:mac-attributes", with: "<\(prefix)mac-attributes\(declaration)").replacingOccurrences(of: "</fx:", with: "</\(prefix)").utf8)
            #expect(MacAttributes.listed(in: data) == ["link": #"{"link":"a&b"}"#])
        }

        #expect(MacAttributes.listed(in: Data("<d:multistatus/>".utf8)).isEmpty)
    }

    @Test(arguments: [("200 OK", true), ("204 No Content", true), ("403 Forbidden", false), ("424 Failed Dependency", false)])
    func updateIsAcceptedOnlyByItsStatus(status: String, accepted: Bool) {
        let response = "<d:multistatus xmlns:d=\"DAV:\"><d:response><d:propstat><d:status>HTTP/1.1 \(status)</d:status></d:propstat></d:response></d:multistatus>"
        #expect(MacAttributes.wasUpdateAccepted(Data(response.utf8)) == accepted)
    }

    @Test func listingRequestAsksForTheAttributes() throws {
        let body = MacAttributes.listingBody(for: .init(), in: NextcloudKit.shared.nkCommonInstance)
        let document = try XMLDocument(data: body)

        #expect(try document.nodes(forXPath: "//*[local-name()='mac-attributes']").count == 1)
        #expect(try document.nodes(forXPath: "//*[local-name()='getetag']").count == 1)
    }
}
