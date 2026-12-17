import Foundation
import Testing
@testable import Oppi

/// Settings › Acknowledgements reads its notices from the app bundle, where
/// `project.yml` names each one as a resource. Every listed notice ships with its
/// own text, and the bundle carries no notice the page leaves out.
@Suite("Settings Acknowledgements")
struct SettingsAcknowledgementsTests {
    private typealias Notice = SettingsAcknowledgementsViewController.Notice

    /// Who each notice credits, so an empty, cut-short, or swapped file fails too.
    private static func credits(_ notice: Notice) -> [String] {
        switch notice {
        case .codingAgentMarks: ["Anthropic"]
        case .cohereTranscribe: ["Bradley Farquharson"]
        case .fonts: ["SIL Open Font License"]
        case .ghostty: ["Mitchell Hashimoto"]
        case .gitLogo: ["Jason Long"]
        case .herdrAndRexLogos: ["Herdr"]
        case .tailscaleKit: ["Tailscale"]
        case .thinkingOrbs: ["MIT License", "Haplo LLC", "Jakub Antalik"]
        case .three: ["MIT License", "three.js authors"]
        case .vega: ["University of Washington"]
        }
    }

    @Test("Every notice in the app bundle is listed and reads its own text")
    func everyBundledNoticeIsListedWithItsText() throws {
        for notice in Notice.allCases {
            let text = try #require(notice.text(), "\(notice.fileName) is not in the app bundle")
            for credit in Self.credits(notice) {
                #expect(text.contains(credit), "\(notice.fileName) does not credit \(credit)")
            }
        }
        let resources = try #require(Bundle.main.resourceURL)
        let bundled = try FileManager.default.contentsOfDirectory(atPath: resources.path)
            .filter { $0.range(of: "LICENSE|NOTICE", options: [.regularExpression, .caseInsensitive]) != nil }
        #expect(Set(bundled) == Set(Notice.allCases.map(\.fileName)))
    }
}
