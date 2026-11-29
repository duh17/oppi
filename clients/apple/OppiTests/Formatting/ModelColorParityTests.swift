import Foundation
import Testing
import UIKit
@testable import Oppi

/// The app's model colours against `protocol/model-colors.json`, which the server's port of
/// `modelColor(_:)` (`server/plugins/usage-screen/model-colors.ts`) must give too, so the Usage
/// document paints each model as the native Usage screen does. A colour that follows the theme
/// is the dark theme's: the server sends one colour.
@Suite("ModelColorParity")
struct ModelColorParityTests {
    private struct Fixture: Decodable {
        let description: String
        let models: [Entry]
    }

    private struct Entry: Decodable {
        let model: String
        let color: String?
    }

    @Test func everyModelHasTheFixturesColor() throws {
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("model-colors.json"))
        try #require(!fixture.models.isEmpty)
        for entry in fixture.models {
            #expect(entry.color == Self.hex(modelColor(entry.model)), "\(entry.model)")
        }
    }

    /// Deliberate regeneration only: run this test with
    /// `TEST_RUNNER_OPPI_WRITE_MODEL_COLORS=<checkout>/protocol/model-colors.json` and it writes
    /// the app's colours for the fixture's models there. Add a model as `{"model": "<id>"}` first.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPPI_WRITE_MODEL_COLORS"] != nil))
    func writeFixture() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OPPI_WRITE_MODEL_COLORS"])
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("model-colors.json"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        func json(_ text: String) throws -> String {
            String(decoding: try encoder.encode(text), as: UTF8.self)
        }
        let lines = try fixture.models.map { entry in
            "    {\"model\": \(try json(entry.model)), \"color\": \(try json(Self.hex(modelColor(entry.model))))}"
        }
        let text = "{\n  \"description\": \(try json(fixture.description)),\n  \"models\": [\n"
            + lines.joined(separator: ",\n") + "\n  ]\n}\n"
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// `#rrggbb`, or `#rrggbbaa` when not opaque, in the dark theme.
    private static func hex(_ color: UIColor) -> String {
        let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return "" }
        let components = alpha < 1 ? [red, green, blue, alpha] : [red, green, blue]
        return "#" + components.map { component in
            let byte = String(Int((component * 255).rounded()), radix: 16)
            return byte.count == 1 ? "0" + byte : byte
        }.joined()
    }
}
