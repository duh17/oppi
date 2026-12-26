import Foundation
import Testing
@testable import Oppi

@Suite("AppSupportLinks")
struct AppSupportLinksTests {
    @Test func exposesStablePublicHTTPSPages() {
        let privacy = AppSupportLinks.privacyPolicyURL
        let support = AppSupportLinks.supportURL
        let setup = AppSupportLinks.setupURL

        #expect(privacy.scheme == "https")
        #expect(privacy.host == "github.com")
        #expect(privacy.path == "/duh17/oppi/blob/main/docs/privacy.md")

        #expect(support.scheme == "https")
        #expect(support.host == "github.com")
        #expect(support.path == "/duh17/oppi/blob/main/docs/support.md")

        #expect(setup.scheme == "https")
        #expect(setup.host == "github.com")
        #expect(setup.path == "/duh17/oppi/blob/main/docs/onboarding.md")
    }

}
