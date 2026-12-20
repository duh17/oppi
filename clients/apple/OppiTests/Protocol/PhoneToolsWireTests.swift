import Foundation
import MCP
import Testing
@testable import Oppi

/// `protocol/phone-tools.json`'s app side, as the server's relay reads and
/// writes it (`server/tests/phone-tools-fixtures.ts`): the frame an app offers
/// its tools with, the event that carries the server's MCP messages, and the
/// frames that carry the app's answers.
@Suite("Phone tools wire contract")
struct PhoneToolsWireTests {
    private static func fixture() throws -> [String: Any] {
        try #require(
            JSONSerialization.jsonObject(with: ProtocolFixtures.data("phone-tools.json")) as? [String: Any]
        )
    }

    /// One section's bytes, integers kept whole.
    private static func section(_ path: String...) throws -> Data {
        var value: Any = try fixture()
        for key in path {
            value = try #require((value as? [String: Any])?[key], "no \(path.joined(separator: "."))")
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    private static func json(_ data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    @Test func providerFrameIsTheOneTheServerReads() throws {
        let frame = PhoneToolsProviderFrame(enabled: true, phase: .active)
        let encoded = try JSONEncoder().encode(frame)
        #expect(try Self.json(encoded) == Self.json(Self.section("provider")))
        #expect(try JSONDecoder().decode(PhoneToolsProviderFrame.self, from: Self.section("provider")) == frame)
        // The stream parses no other client frame over 1,024 bytes.
        #expect(encoded.count <= 1_024)
    }

    @Test func eventCarriesTheServerMessageWhole() throws {
        let event = try JSONDecoder().decode(AppEventMessage.self, from: Self.section("events", "phone_mcp"))
        let message = try Self.json(Self.section("events", "phone_mcp", "message"))
        #expect(event == .phoneMCP(message: message, emittedAt: 1_764_400_000_000))
        // The caller rides the forwarded call's `_meta`.
        let caller = message.objectValue?["params"]?.objectValue?["_meta"]?.objectValue?["oppi/caller"]
        #expect(caller?.objectValue?["sessionName"] == .string("Plan the week"))
    }

    @Test func localClientCallerReadsAsItsOwnKind() throws {
        let message = try Self.json(Self.section("events", "phone_mcp_local_client", "message"))
        var meta = Metadata()
        meta["oppi/caller"] = PhoneToolsMCPSession.value(
            try #require(message.objectValue?["params"]?.objectValue?["_meta"]?.objectValue?["oppi/caller"])
        )
        let caller = PhoneToolsMCPCaller.read(meta, peer: .server(id: "studio-id", name: "studio"))
        #expect(caller == PhoneToolCaller(kind: .localClient, machine: "studio", serverId: "studio-id", client: "Pi Roam"))
    }

    @Test func everyAnswerFrameEncodesAsTheServerReadsIt() throws {
        let frames = try #require(try Self.json(Self.section("clientFrames")).objectValue)
        #expect(!frames.isEmpty)
        for (name, value) in frames {
            let data = try JSONEncoder().encode(value)
            let frame = try JSONDecoder().decode(PhoneMCPClientFrame.self, from: data)
            #expect(frame.type == "phone_mcp", "\(name)")
            #expect(try Self.json(JSONEncoder().encode(frame)) == value, "\(name)")
        }
    }

    @Test func everyToolSymbolIsTheIconTheServerNames() throws {
        let icons = try #require(try Self.json(Self.section("icons")).objectValue)
        #expect(icons == Dictionary(uniqueKeysWithValues: PhoneTool.allCases.map { ($0.name, JSONValue.string($0.icon.appleName)) }))
    }

    @Test func serverInfoReadsTheCapability() throws {
        let capability = try JSONDecoder().decode(
            ServerInfo.CapabilityVersion.self,
            from: Self.section("capability")
        )
        #expect(capability.version == 1)
    }
}
