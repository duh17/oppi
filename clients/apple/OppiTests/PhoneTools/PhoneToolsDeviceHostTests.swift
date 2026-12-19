import Foundation
import PiDeviceKit
import Security
import Testing
@testable import Oppi

/// Phone tools on This iPhone end to end: a real Pi turn on the faux model runs a code mode script that reads the
/// week and adds an event through the `phone` MCP server, reached in process as `mcp__phone__*`; each sheet names
/// This iPhone, the session and its model, and the allowed calls return typed objects to the script.
@Suite("Phone tools on This iPhone", .serialized)
@MainActor
struct PhoneToolsDeviceHostTests {
    private struct NoopCatalogPersonalizer: DeviceModelCatalogPersonalizing {
        func allowedModelIds(for providerId: String) async -> Set<String>? { nil }
        func cachedAllowedModelIds(for providerId: String) async -> Set<String>? { nil }
        func clearCache(for providerId: String) async {}
    }

    @Test("a session's script calls phone tools, the owner allows each on the sheet, and the objects reach the script")
    func roundTrip() async throws {
        let harness = PhoneToolsServiceTests.Harness()
        let service = harness.service
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oppi-phone-tools-\(UUID().uuidString)", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let stores = root.appendingPathComponent("AppSupport/stores", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: true)
        let keychain = KeychainDeviceProviderCredentialStore(service: "dev.chenda.Oppi.tests.phone-tools.\(root.lastPathComponent)")
        defer {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychain.service,
                kSecAttrSynchronizable as String: false,
            ] as CFDictionary)
            try? FileManager.default.removeItem(at: root)
        }
        let script = """
        const week = await tools.mcp__phone__calendar_events({ start: "2026-12-14T00:00:00-08:00", end: "2026-12-21T00:00:00-08:00" });
        const created = await tools.mcp__phone__calendar_create_event({ title: "Lunch with Sam", start: "2026-12-18T12:00:00-08:00", end: "2026-12-18T13:00:00-08:00", idempotencyKey: "lunch-sam" });
        return JSON.stringify({ count: week.events.length, id: created.event.id, duplicate: created.duplicate });
        """
        let steps = PhoneToolJSON.encode([
            ["type": "toolCall", "name": "codemode", "id": "call_week", "arguments": ["code": .string(script)]],
            ["type": "text", "text": "Added it."],
        ])
        let runtime = PiDeviceSessionRuntime(configuration: .init(
            credentials: PiCredentialStore(backing: keychain),
            codemodeLimits: CodemodeLimits(memoryLimitBytes: 16 * 1024 * 1024),
            fauxStepsJSON: steps,
            mcpServers: { await service.inProcessMCPServers() }
        ))
        let server = DeviceHostServer(
            displayName: "This iPhone",
            storage: DeviceHostStorage(workspacesRootURL: docs, storesRootURL: stores),
            runtime: runtime,
            providerCredentialStore: keychain,
            credentials: PiCredentialStore(backing: keychain),
            modelCatalogPersonalizer: NoopCatalogPersonalizer()
        )
        let transport = DeviceHostTransport(server: server)
        let base = try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)"))
        let apiClient = transport.makeAPIClient(environment: OppiClientEnvironment(baseURL: base, bearerToken: DeviceHostIdentity.token))
        let created = try await apiClient.createWorkspaceSession(
            workspaceId: DeviceHostIdentity.defaultWorkspaceId,
            name: "Plan the week",
            engine: .durable
        )
        let sessionId = created.session.id
        try await runtime.prompt(sessionId: sessionId, text: "Add lunch with Sam on Friday", requestId: "phone-1")

        let read = try await harness.answer(.allowOnce)
        #expect(read.tool == .calendarEvents)
        #expect(read.caller.kind == .thisIPhone && read.caller.sessionName == "Plan the week")
        #expect(read.caller.machine == DeviceHostIdentity.displayName(deviceModel: DeviceHostIdentity.currentDeviceModel()))
        #expect(read.caller.model?.provider == "faux", "\(String(describing: read.caller.model))")
        let create = try await harness.answer(.allowOnce)
        #expect(create.tool == .calendarCreateEvent)

        var result: ConversationEntryView?
        for _ in 0..<500 {
            if let transcript = try await runtime.sessionTranscript(id: sessionId), transcript.summary.status == .ready,
               let entry = transcript.entries.first(where: { $0.kind == "pi.tool-result" }) {
                result = entry
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let entry = try #require(result)
        let text = PhoneToolJSON.encode(.array(entry.model ?? []))
        let id = try #require(harness.store.events.first?.id)
        #expect(text.contains("count") && text.contains(id) && text.contains("duplicate"), "\(text)")
        #expect(harness.store.events.map(\.title) == ["Lunch with Sam"])
        await server.stop()
        await runtime.close()
    }
}
