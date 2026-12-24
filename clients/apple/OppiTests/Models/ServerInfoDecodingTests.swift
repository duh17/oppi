import Foundation
import Testing
@testable import Oppi

@Suite("ServerInfo decoding and labels")
struct ServerInfoDecodingTests {

    // MARK: - JSON Helpers

    private func decode<T: Decodable>(_ json: String, as type: T.Type = T.self) throws -> T {
        let data = (try #require(json.data(using: .utf8)))
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - ServerInfo Presentation Helpers

    @Test func uptimeLabelFormatsDays() {
        let info = makeServerInfo(uptime: 2 * 86400 + 14 * 3600)
        #expect(info.uptimeLabel == "2d 14h")
    }

    @Test func uptimeLabelFormatsHoursAndMinutes() {
        let info = makeServerInfo(uptime: 3 * 3600 + 25 * 60)
        #expect(info.uptimeLabel == "3h 25m")
    }

    @Test func uptimeLabelFormatsMinutesAndSeconds() {
        let info = makeServerInfo(uptime: 12 * 60 + 45)
        #expect(info.uptimeLabel == "12m 45s")
    }

    @Test func uptimeLabelFormatsSecondsOnly() {
        let info = makeServerInfo(uptime: 30)
        #expect(info.uptimeLabel == "30s")
    }

    @Test func uptimeLabelFormatsZero() {
        let info = makeServerInfo(uptime: 0)
        #expect(info.uptimeLabel == "0s")
    }

    // MARK: - ServerInfo Full Decoding

    @Test func decodesServerInfoFull() throws {
        let json = """
        {
          "name": "my-server",
          "version": "1.2.3",
          "uptime": 3600,
          "os": "darwin",
          "arch": "arm64",
          "hostname": "mac-studio",
          "nodeVersion": "v22.0.0",
          "piVersion": "0.9.0",
          "configVersion": 5,
          "identity": {
            "fingerprint": "SHA256:abc123",
            "keyId": "key-1",
            "algorithm": "ed25519"
          },
          "images": {
            "autoResize": false
          },
          "stats": {
            "workspaceCount": 3,
            "activeSessionCount": 2,
            "totalSessionCount": 150,
            "skillCount": 12,
            "modelCount": 5
          }
        }
        """
        let info = try decode(json, as: ServerInfo.self)

        #expect(info.name == "my-server")
        #expect(info.version == "1.2.3")
        #expect(info.uptime == 3600)
        #expect(info.hostname == "mac-studio")
        #expect(info.configVersion == 5)

        #expect(info.identity?.fingerprint == "SHA256:abc123")
        #expect(info.identity?.algorithm == "ed25519")
        #expect(info.piVersion == "0.9.0")
        #expect(info.images?.autoResize == false)

        #expect(info.stats.workspaceCount == 3)
        #expect(info.stats.skillCount == 12)
    }

    @Test func decodesServerInfoWithNullOptionals() throws {
        let json = """
        {
          "name": "bare-server",
          "version": "0.1.0",
          "uptime": 0,
          "os": "linux",
          "arch": "x64",
          "hostname": "ci-runner",
          "nodeVersion": "v20.0.0",
          "piVersion": "0.1.0",
          "configVersion": 1,
          "identity": null,
          "stats": {
            "workspaceCount": 0,
            "activeSessionCount": 0,
            "totalSessionCount": 0,
            "skillCount": 0,
            "modelCount": 0
          }
        }
        """
        let info = try decode(json, as: ServerInfo.self)

        #expect(info.identity == nil)
        #expect(info.images == nil)
        #expect(info.warnings == nil)
        #expect(info.stats.totalSessionCount == 0)
    }

    @Test func decodesServerInfoWarningsGenerically() throws {
        let json = """
        {
          "name": "my-server",
          "version": "1.2.3",
          "uptime": 120,
          "os": "darwin",
          "arch": "arm64",
          "hostname": "mac-studio",
          "nodeVersion": "v24.0.0",
          "piVersion": "0.9.0",
          "configVersion": 5,
          "warnings": [
            {
              "kind": "plugin_disabled",
              "plugin": "flaky-plugin",
              "at": "2026-12-10T22:00:00.000Z",
              "message": "Plugin flaky-plugin crashed the server at 2026-12-10T22:00:00.000Z (boom) and was turned off. Fix it, then run `oppi extensions enable flaky-plugin`."
            },
            {
              "kind": "future_warning_kind",
              "message": "Disk space is nearly full."
            }
          ],
          "stats": {
            "workspaceCount": 1,
            "activeSessionCount": 0,
            "totalSessionCount": 1,
            "skillCount": 0,
            "modelCount": 1
          }
        }
        """
        let info = try decode(json, as: ServerInfo.self)
        let warnings = try #require(info.warnings)
        #expect(warnings.count == 2)
        #expect(warnings[0] == ServerInfo.StatusWarning(
            kind: "plugin_disabled",
            plugin: "flaky-plugin",
            at: "2026-12-10T22:00:00.000Z",
            message: "Plugin flaky-plugin crashed the server at 2026-12-10T22:00:00.000Z (boom) and was turned off. Fix it, then run `oppi extensions enable flaky-plugin`."
        ))
        #expect(warnings[1] == ServerInfo.StatusWarning(
            kind: "future_warning_kind",
            plugin: nil,
            at: nil,
            message: "Disk space is nearly full."
        ))
    }

    @Test func surfacesHostFilesDefaultsToTrueAndRespectsFalse() throws {
        let withHostFilesOff = try JSONDecoder().decode(
            ServerInfo.ServerSurfacesCapability.self,
            from: Data(#"{"version":1,"agents":false,"extensions":false,"pairingApprovals":true,"git":false,"serverSettings":false,"files":true,"hostFiles":false}"#.utf8)
        )
        var capabilities = ServerInfo.Capabilities(
            sessionStream: nil, dictationStream: nil, appEventStream: nil, surfaces: withHostFilesOff
        )
        #expect(capabilities.offersFiles == true)
        #expect(capabilities.offersHostFiles == false)
        #expect(capabilities.offersGit == false)

        // Oppi servers omit `files` and `hostFiles`: both default on.
        let oppiDefaults = try JSONDecoder().decode(
            ServerInfo.ServerSurfacesCapability.self,
            from: Data(#"{"version":1,"agents":true,"extensions":true,"pairingApprovals":true,"git":true,"serverSettings":true}"#.utf8)
        )
        capabilities = ServerInfo.Capabilities(
            sessionStream: nil, dictationStream: nil, appEventStream: nil, surfaces: oppiDefaults
        )
        #expect(capabilities.offersFiles == true)
        #expect(capabilities.offersHostFiles == true)

        // If `files` is false, `offersHostFiles` is also false even if `hostFiles` is omitted.
        let filesOff = try JSONDecoder().decode(
            ServerInfo.ServerSurfacesCapability.self,
            from: Data(#"{"version":1,"agents":false,"extensions":false,"pairingApprovals":true,"git":false,"serverSettings":false,"files":false}"#.utf8)
        )
        capabilities = ServerInfo.Capabilities(
            sessionStream: nil, dictationStream: nil, appEventStream: nil, surfaces: filesOff
        )
        #expect(capabilities.offersFiles == false)
        #expect(capabilities.offersHostFiles == false)
    }

    // MARK: - Helpers

    private func makeServerInfo(
        uptime: Int = 0,
        os: String = "darwin",
        arch: String = "arm64"
    ) -> ServerInfo {
        ServerInfo(
            name: "test",
            version: "1.0.0",
            uptime: uptime,
            os: os,
            arch: arch,
            hostname: "test-host",
            nodeVersion: "v22.0.0",
            piVersion: "0.9.0",
            configVersion: 1,
            identity: nil,
            uploadProtocol: nil,
            images: nil,
            capabilities: nil,
            stats: ServerInfo.ServerStats(
                workspaceCount: 0,
                activeSessionCount: 0,
                totalSessionCount: 0,
                skillCount: 0,
                modelCount: 0
            )
        )
    }
}
