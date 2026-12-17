import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
import UIKit
@testable import Oppi

@Suite("LocalUnixSocketPairing")
struct LocalUnixSocketPairingTests {
    // MARK: - UnixSocketURL

    @Test func unixSocketURLRoundTripsShortAndLongPathsUsingInvalidTLD() throws {
        let shortPath = "/Users/alice/.config/oppi/run/oppi.sock"
        let shortURL = try #require(UnixSocketURL.baseURL(socketPath: shortPath))
        #expect(shortURL.scheme == "http")
        #expect(shortURL.host?.hasSuffix(".unix.oppi.invalid") == true)
        #expect(UnixSocketURL.isUnixURL(shortURL))
        #expect(UnixSocketURL.socketPath(from: shortURL) == shortPath)

        // WebSocket scheme keeps the same decoded socket path.
        var wsComponents = try #require(URLComponents(url: shortURL, resolvingAgainstBaseURL: false))
        wsComponents.scheme = "ws"
        wsComponents.path = "/app/events/stream"
        wsComponents.query = "resume=1"
        let wsURL = try #require(wsComponents.url)
        #expect(UnixSocketURL.socketPath(from: wsURL) == shortPath)

        // 100-byte socket path fits DNS label limits and round-trips cleanly.
        let longPath = "/tmp/" + String(repeating: "a", count: 90) + ".sock"
        #expect(longPath.utf8.count == 100)
        let longURL = try #require(UnixSocketURL.baseURL(socketPath: longPath))
        #expect(UnixSocketURL.socketPath(from: longURL) == longPath)
    }

    @Test func unixSocketURLRejectsInvalidPathsLegacyLocalSuffixAndNetworkURLs() {
        #expect(UnixSocketURL.baseURL(socketPath: "relative/oppi.sock") == nil)
        #expect(UnixSocketURL.baseURL(socketPath: "") == nil)
        #expect(UnixSocketURL.baseURL(socketPath: "/" + String(repeating: "x", count: 110)) == nil)
        #expect(UnixSocketURL.socketPath(from: URL(string: "https://example.ts.net:7749/me")) == nil)
        #expect(UnixSocketURL.socketPath(from: URL(string: "https://2f746d70.unix.oppi.invalid/me")) == nil)
        // Must never accept `.local` (mDNS leak risk).
        #expect(UnixSocketURL.socketPath(from: URL(string: "http://2f746d70.unix.oppi.local/me")) == nil)
    }

    @Test func serverSchemeUnixBuildsBaseURLAndRefusesInvites() throws {
        let socketPath = "/tmp/oppi-test/oppi.sock"
        let url = try #require(ServerScheme.unix.baseURL(host: socketPath, port: 0))
        #expect(UnixSocketURL.socketPath(from: url) == socketPath)

        // Network invite payloads must never produce a `.unix` server.
        let inviteJSON = #"{"v":3,"host":"/tmp/oppi.sock","port":7749,"scheme":"unix","token":"sk_x","name":"Evil"}"#
        #expect(ServerCredentials.decodeInvitePayload(inviteJSON) == nil)
    }

    // MARK: - Socket Path Resolution

    @Test func resolvesPreferredPathAndFallbackHashMatchingServer() throws {
        let shortDir = "/Users/alice/.config/oppi"
        let preferred = try LocalServerSocketPath.resolve(dataDir: shortDir, uid: 501)
        #expect(preferred == "/Users/alice/.config/oppi/run/oppi.sock")

        let trailing = try LocalServerSocketPath.resolve(dataDir: "/Users/alice/.config/oppi/", uid: 501)
        #expect(trailing == preferred)

        let longDir = "/Users/someone/very/deep/nested/directory/structure/that/exceeds/the/unix/socket/limit/oppi-data"
        let fallback = try LocalServerSocketPath.resolve(dataDir: longDir, uid: 501)
        #expect(fallback == "/tmp/oppi-501/c62de150c7bd0cbc.sock")
        #expect(fallback.utf8.count <= LocalServerSocketPath.maxPortableUnixSocketPathBytes)

        let fallbackWithDotDot = try LocalServerSocketPath.resolve(
            dataDir: "/Users/someone/very/deep/nested/directory/structure/that/exceeds/the/unix/socket/limit/sub/../oppi-data/",
            uid: 501
        )
        #expect(fallbackWithDotDot == "/tmp/oppi-501/c62de150c7bd0cbc.sock")

        #expect(throws: LocalSocketPathError.emptyDataDirectory) {
            try LocalServerSocketPath.resolve(dataDir: "   ", uid: 501)
        }
    }

    @Test func debugOverridePrefersEnvironmentAndLaunchArg() {
        let envOverride = LocalServerSocketPath.defaultDataDir(
            environment: ["OPPI_LOCAL_DATA_DIR": "/tmp/custom-oppi-dir"],
            arguments: []
        )
        #expect(envOverride == "/tmp/custom-oppi-dir")

        let argOverride = LocalServerSocketPath.defaultDataDir(
            environment: [:],
            arguments: ["Oppi", "-OPPI_LOCAL_DATA_DIR", "/tmp/arg-oppi-dir"]
        )
        #expect(argOverride == "/tmp/arg-oppi-dir")
    }

    // MARK: - Ownership and Peer UID Verification

    @Test func ownershipChecksEnforcePrivateDirectorySocketTypeAndUID() throws {
        let root = makeShortTempDir(prefix: "olt")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let runDir = (root as NSString).appendingPathComponent("run")
        try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        let sockPath = (runDir as NSString).appendingPathComponent("oppi.sock")

        #expect(Darwin.chmod(runDir, 0o700) == 0)
        do {
            try LocalSocketTrust.verifyOwnership(socketPath: sockPath)
            Issue.record("Expected notRunning for missing socket")
        } catch let error as LocalSocketTrustError {
            #expect(error == .notRunning)
            #expect(!error.isSecurityViolation)
        }

        #expect(Darwin.chmod(runDir, 0o755) == 0)
        do {
            try LocalSocketTrust.verifyOwnership(socketPath: sockPath)
            Issue.record("Expected directoryPermissionsTooBroad")
        } catch let error as LocalSocketTrustError {
            if case .directoryPermissionsTooBroad = error {
                #expect(error.isSecurityViolation)
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }

        #expect(Darwin.chmod(runDir, 0o700) == 0)
        FileManager.default.createFile(atPath: sockPath, contents: Data())
        do {
            try LocalSocketTrust.verifyOwnership(socketPath: sockPath)
            Issue.record("Expected socketIsNotSocket")
        } catch let error as LocalSocketTrustError {
            if case .socketIsNotSocket = error {
                #expect(error.isSecurityViolation)
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        try FileManager.default.removeItem(atPath: sockPath)

        let listener = try ListeningUnixSocket(path: sockPath)
        defer { listener.close() }

        try LocalSocketTrust.verify(socketPath: sockPath)

        let wrongUID = getuid() &+ 1
        do {
            try LocalSocketTrust.verifyOwnership(socketPath: sockPath, expectedUID: wrongUID)
            Issue.record("Expected directoryNotOwnedByUser")
        } catch let error as LocalSocketTrustError {
            #expect(error == .directoryNotOwnedByUser(expected: wrongUID, actual: getuid()))
            #expect(error.isSecurityViolation)
        }

        do {
            try LocalSocketTrust.verifyPeerUID(socketPath: sockPath, expectedUID: wrongUID)
            Issue.record("Expected peerUIDMismatch")
        } catch let error as LocalSocketTrustError {
            #expect(error == .peerUIDMismatch(expected: wrongUID, actual: getuid()))
            #expect(error.isSecurityViolation)
        }
    }

    @MainActor
    @Test func folderChecksRefuseWrongOwnerModeAndSymlinksBeforeTokenIsRead() throws {
        let root = makeShortTempDir(prefix: "otf")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let realRunDir = (root as NSString).appendingPathComponent("run")
        try FileManager.default.createDirectory(atPath: realRunDir, withIntermediateDirectories: true)
        #expect(Darwin.chmod(realRunDir, 0o700) == 0)
        let realSockPath = (realRunDir as NSString).appendingPathComponent("oppi.sock")
        let listener = try ListeningUnixSocket(path: realSockPath)
        defer { listener.close() }

        let configPath = LocalServerSocketPath.configFilePath(dataDir: root)
        try Data(#"{"token":"sk_never_read_on_failure"}"#.utf8).write(to: URL(fileURLWithPath: configPath))

        func assertTokenNotRead(socketPath: String, expectedUID: uid_t = getuid()) {
            var readCalled = false
            do {
                _ = try LocalServerPairingService.readOwnerTokenAfterTrustCheck(
                    dataDir: root,
                    socketPath: socketPath,
                    expectedUID: expectedUID,
                    verifyPeer: false,
                    readData: { path in
                        readCalled = true
                        return try Data(contentsOf: URL(fileURLWithPath: path))
                    }
                )
                Issue.record("Expected trust failure before reading config.json for \(socketPath)")
            } catch let error as LocalSocketTrustError {
                #expect(error.isSecurityViolation)
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
            #expect(!readCalled)
        }

        assertTokenNotRead(socketPath: realSockPath, expectedUID: getuid() &+ 1)

        for badMode: mode_t in [0o755, 0o750, 0o705] {
            #expect(Darwin.chmod(realRunDir, badMode) == 0)
            assertTokenNotRead(socketPath: realSockPath)
        }
        #expect(Darwin.chmod(realRunDir, 0o700) == 0)

        let symlinkRunDir = (root as NSString).appendingPathComponent("run-link")
        try FileManager.default.createSymbolicLink(atPath: symlinkRunDir, withDestinationPath: realRunDir)
        assertTokenNotRead(socketPath: (symlinkRunDir as NSString).appendingPathComponent("oppi.sock"))

        let symlinkSockPath = (realRunDir as NSString).appendingPathComponent("link.sock")
        try FileManager.default.createSymbolicLink(atPath: symlinkSockPath, withDestinationPath: realSockPath)
        assertTokenNotRead(socketPath: symlinkSockPath)

        let outsideConfig = (root as NSString).appendingPathComponent("outside.json")
        try Data(#"{"token":"sk_outside"}"#.utf8).write(to: URL(fileURLWithPath: outsideConfig))
        try FileManager.default.removeItem(atPath: configPath)
        try FileManager.default.createSymbolicLink(atPath: configPath, withDestinationPath: outsideConfig)
        assertTokenNotRead(socketPath: realSockPath)

        try FileManager.default.removeItem(atPath: configPath)
        try Data(#"{"token":"sk_owner_ok"}"#.utf8).write(to: URL(fileURLWithPath: configPath))
        let token = try LocalServerPairingService.readOwnerTokenAfterTrustCheck(
            dataDir: root,
            socketPath: realSockPath,
            verifyPeer: true
        )
        #expect(token == "sk_owner_ok")
    }

    @Test func localServerIdentityReadsEd25519SPKIFingerprintAndRefusesSymlinks() throws {
        let root = makeShortTempDir(prefix: "oid")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let (pem, expectedFingerprint) = makeTestIdentityPEM()
        let pubPath = LocalServerSocketPath.identityPublicKeyPath(dataDir: root)
        try Data(pem.utf8).write(to: URL(fileURLWithPath: pubPath))
        #expect(try LocalServerIdentity.readFingerprint(dataDir: root) == expectedFingerprint)

        let otherPub = (root as NSString).appendingPathComponent("other.pub")
        try Data(pem.utf8).write(to: URL(fileURLWithPath: otherPub))
        try FileManager.default.removeItem(atPath: pubPath)
        try FileManager.default.createSymbolicLink(atPath: pubPath, withDestinationPath: otherPub)
        #expect(throws: LocalSocketTrustError.self) {
            _ = try LocalServerIdentity.readFingerprint(dataDir: root)
        }
    }

    @Test func perServerLocalKeyIsolationAndDeferredRotationCommit() throws {
        #expect(
            KeychainDeviceKeyStorage.localAccount(for: "sha256:abc123")
                == "oppi.device-key.local.sha256:abc123"
        )

        let slots = InMemoryKeySlotMap()
        let provider = DeviceKeyProvider(
            localStorageFactory: { slots.storage(for: $0) },
            useEnclave: { false }
        )

        let keyA1 = try provider.loadOrCreateLocal(serverFingerprint: "sha256:serverA")
        let keyA2 = try provider.loadOrCreateLocal(serverFingerprint: "sha256:serverA")
        let keyB = try provider.loadOrCreateLocal(serverFingerprint: "sha256:serverB")
        #expect(keyA1.publicKey == keyA2.publicKey)
        #expect(keyA1.publicKey != keyB.publicKey)

        // Preparing a rotated candidate must NOT overwrite the existing key until committed.
        let candidate = try provider.prepareRotatedLocalKey(serverFingerprint: "sha256:serverA")
        #expect(candidate.key.publicKey != keyA1.publicKey)
        #expect(try provider.loadOrCreateLocal(serverFingerprint: "sha256:serverA").publicKey == keyA1.publicKey)

        // Reloading from a fresh provider backed by the same storage still sees keyA1.
        let freshBeforeCommit = DeviceKeyProvider(
            localStorageFactory: { slots.storage(for: $0) },
            useEnclave: { false }
        )
        #expect(try freshBeforeCommit.loadOrCreateLocal(serverFingerprint: "sha256:serverA").publicKey == keyA1.publicKey)

        // After commit, both the provider cache and underlying storage switch to candidate,
        // while serverB's slot remains untouched.
        try provider.commitRotatedLocalKey(candidate, serverFingerprint: "sha256:serverA")
        #expect(try provider.loadOrCreateLocal(serverFingerprint: "sha256:serverA").publicKey == candidate.key.publicKey)
        let freshAfterCommit = DeviceKeyProvider(
            localStorageFactory: { slots.storage(for: $0) },
            useEnclave: { false }
        )
        #expect(try freshAfterCommit.loadOrCreateLocal(serverFingerprint: "sha256:serverA").publicKey == candidate.key.publicKey)
        #expect(try freshAfterCommit.loadOrCreateLocal(serverFingerprint: "sha256:serverB").publicKey == keyB.publicKey)
    }

    @Test func localEnrollResponseDecodingSupportsFreshAndReusedForms() throws {
        let freshJSON = """
        {
          "deviceId": "dev_1",
          "accessToken": "at_fresh",
          "expiresAt": 1700000000000,
          "refreshChallenge": { "nonce": "n1", "audience": "oppi:refresh:v1", "expiresAt": 1700000060000 },
          "serverFingerprint": "sha256:srv",
          "serverName": "Mac Studio"
        }
        """
        let fresh = try JSONDecoder().decode(LocalEnrollResponse.self, from: Data(freshJSON.utf8))
        #expect(fresh.accessToken == "at_fresh")
        #expect(fresh.expiresAt == 1_700_000_000_000)

        let reusedJSON = """
        {
          "deviceId": "dev_1",
          "refreshChallenge": { "nonce": "n2", "audience": "oppi:refresh:v1", "expiresAt": 1700000060000 },
          "serverFingerprint": "sha256:srv",
          "serverName": "Mac Studio"
        }
        """
        let reused = try JSONDecoder().decode(LocalEnrollResponse.self, from: Data(reusedJSON.utf8))
        #expect(reused.deviceId == "dev_1")
        #expect(reused.accessToken == nil)
        #expect(reused.expiresAt == nil)
        #expect(reused.refreshChallenge.nonce == "n2")
    }

    // MARK: - UnixHTTPResponseParser

    @Test func httpParserHandlesSplitChunkedTrailers1xxAndEOF() throws {
        // 1. Content-Length split across chunks.
        var clParser = UnixHTTPResponseParser(requestMethod: "GET")
        let part1 = try clParser.feed(Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Test: one\r\n\r\nhe".utf8))
        #expect(part1 == [
            .head(.init(statusCode: 200, headers: ["Content-Length": "5", "X-Test": "one"])),
            .body(Data("he".utf8)),
        ])
        let part2 = try clParser.feed(Data("llo".utf8))
        #expect(part2 == [.body(Data("llo".utf8)), .finished])
        #expect(clParser.isFinished)

        // 2. Byte-by-byte split chunked response with chunk extensions and trailers.
        let chunkedWire = Data(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4;ext=1\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Trailer: done\r\n\r\n".utf8
        )
        var chunkParser = UnixHTTPResponseParser(requestMethod: "GET")
        var chunkEvents: [UnixHTTPResponseParser.StepResult] = []
        for byte in chunkedWire {
            chunkEvents.append(contentsOf: try chunkParser.feed(Data([byte])))
        }
        let decodedBody = chunkEvents.reduce(into: Data()) { acc, event in
            if case .body(let data) = event { acc.append(data) }
        }
        #expect(String(decoding: decodedBody, as: UTF8.self) == "Wikipedia")
        #expect(chunkEvents.last == .finished)
        #expect(chunkParser.isFinished)

        // 3. Interim 1xx (100 Continue + 103 Early Hints) discarded before final 200 OK.
        var interimParser = UnixHTTPResponseParser(requestMethod: "POST")
        let interimWire = Data(
            "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </a.js>\r\n\r\nHTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\nok".utf8
        )
        var interimEvents: [UnixHTTPResponseParser.StepResult] = []
        for byte in interimWire {
            interimEvents.append(contentsOf: try interimParser.feed(Data([byte])))
        }
        let heads = interimEvents.compactMap { event -> UnixHTTPResponseParser.ParsedHead? in
            if case .head(let head) = event { return head }
            return nil
        }
        #expect(heads.count == 1)
        #expect(heads.first?.statusCode == 201)
        let interimBody = interimEvents.reduce(into: Data()) { acc, event in
            if case .body(let data) = event { acc.append(data) }
        }
        #expect(String(decoding: interimBody, as: UTF8.self) == "ok")
        #expect(interimParser.isFinished)

        // 4. HEAD finishes immediately after headers even with Content-Length > 0.
        var headParser = UnixHTTPResponseParser(requestMethod: "HEAD")
        let headEvents = try headParser.feed(Data("HTTP/1.1 200 OK\r\nContent-Length: 1024\r\n\r\n".utf8))
        #expect(headEvents.count == 2)
        #expect(headParser.isFinished)

        // 5. Connection-close EOF framing succeeds on finishEOF().
        var eofParser = UnixHTTPResponseParser(requestMethod: "GET")
        let eofChunk = try eofParser.feed(Data("HTTP/1.1 200 OK\r\n\r\nstreamed".utf8))
        #expect(eofChunk == [.head(.init(statusCode: 200, headers: [:])), .body(Data("streamed".utf8))])
        #expect(!eofParser.isFinished)
        #expect(try eofParser.finishEOF() == [.finished])
        #expect(eofParser.isFinished)

        // 6. Truncated Content-Length and truncated chunked throw incompleteResponse on EOF.
        var truncatedCL = UnixHTTPResponseParser(requestMethod: "GET")
        _ = try truncatedCL.feed(Data("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n1234".utf8))
        #expect(throws: UnixHTTPResponseParser.ParseError.incompleteResponse) {
            _ = try truncatedCL.finishEOF()
        }

        var truncatedChunked = UnixHTTPResponseParser(requestMethod: "GET")
        _ = try truncatedChunked.feed(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWi".utf8))
        #expect(throws: UnixHTTPResponseParser.ParseError.incompleteResponse) {
            _ = try truncatedChunked.finishEOF()
        }
    }

    // MARK: - UnixSocketURLProtocol & AttachmentUploadTransport

    @Test func urlProtocolRoundTripsHTTP11SanitizesHeadersAndSupportsCancellation() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "oup")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let server = try SingleResponseUnixHTTPServer(
            path: sockPath,
            response: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"ok\":true}"
        )
        defer { server.close() }

        let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
        let config = URLSessionConfiguration.ephemeral
        UnixSocketURLProtocol.register(on: config)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: baseURL.appendingPathComponent("health"))
        request.setValue("Bearer at_test", forHTTPHeaderField: "Authorization")
        request.setValue("gzip, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("100-continue", forHTTPHeaderField: "Expect")

        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == #"{"ok":true}"#)
        #expect(server.capturedRequest.contains("GET /health HTTP/1.1"))
        #expect(server.capturedRequest.contains("Authorization: Bearer at_test"))
        // Must strip Accept-Encoding and Expect so Node does not compress or send 100-continue.
        #expect(!server.capturedRequest.lowercased().contains("accept-encoding:"))
        #expect(!server.capturedRequest.lowercased().contains("expect:"))
    }

    @Test func urlProtocolStreamsBodyStreamAndHandlesMidResponseCancellation() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "ost")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let streamPayload = Data(repeating: 0x41, count: 96 * 1024)
        let server = try EchoBodyUnixHTTPServer(path: sockPath)
        defer { server.close() }

        let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
        let config = URLSessionConfiguration.ephemeral
        UnixSocketURLProtocol.register(on: config)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: baseURL.appendingPathComponent("stream-upload"))
        request.httpMethod = "POST"
        request.httpBodyStream = InputStream(data: streamPayload)

        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == "\(streamPayload.count)")
        #expect(server.capturedBody == streamPayload)

        // Cancel a stalled response mid-flight to verify stopLoading does not crash or hang.
        let (cancelRoot, cancelSockPath) = try makePrivateSocketPath(prefix: "ocn")
        defer { try? FileManager.default.removeItem(atPath: cancelRoot) }
        let slowServer = try StallingUnixHTTPServer(path: cancelSockPath)
        defer { slowServer.close() }

        let cancelBase = try #require(UnixSocketURL.baseURL(socketPath: cancelSockPath))
        let cancelTask = Task {
            try await session.data(from: cancelBase.appendingPathComponent("slow"))
        }
        try await Task.sleep(for: .milliseconds(80))
        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            Issue.record("Expected cancellation")
        } catch {
            // Cancelled cleanly.
        }
    }

    @Test func attachmentUploadTransportStreamsFileWithProgressAndResetsIdleTimer() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "oau")
        defer { try? FileManager.default.removeItem(atPath: root) }

        // 200 KiB payload (> 3 chunks of 64 KiB) with per-read delay so total duration
        // exceeds the short idle timeout, proving the idle timer resets on bytes moved.
        var payload = Data(capacity: 200 * 1024)
        for index in 0..<(200 * 1024) {
            payload.append(UInt8(index & 0xFF))
        }
        let fileURL = URL(fileURLWithPath: root).appendingPathComponent("attachment.bin")
        try payload.write(to: fileURL)

        let server = try EchoBodyUnixHTTPServer(path: sockPath, readDelayMs: 60)
        defer { server.close() }

        let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
        let config = URLSessionConfiguration.ephemeral
        UnixSocketURLProtocol.register(on: config)
        let transport = AttachmentUploadTransport(configuration: config)
        defer { transport.invalidate() }

        var request = URLRequest(url: baseURL.appendingPathComponent("workspaces/w1/sessions/s1/attachments/a1"))
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer at_upload", forHTTPHeaderField: "Authorization")

        let progressEvents = Mutex<[(Int64, Int64)]>([])
        let (responseData, response) = try await transport.upload(
            request,
            fromFile: fileURL,
            trust: PinnedServerTrustDelegate(pinnedLeafFingerprint: nil),
            progress: { sent, total in
                progressEvents.withLock { $0.append((sent, total)) }
            }
        )

        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(String(decoding: responseData, as: UTF8.self) == "\(payload.count)")
        #expect(server.capturedHeaders.contains("PUT /workspaces/w1/sessions/s1/attachments/a1 HTTP/1.1"))
        #expect(server.capturedHeaders.contains("Content-Length: \(payload.count)"))
        #expect(server.capturedBody == payload)

        let recorded = progressEvents.withLock { $0 }
        #expect(recorded.count >= 3)
        #expect(recorded.last?.0 == Int64(payload.count))
        #expect(recorded.last?.1 == Int64(payload.count))
    }

    // MARK: - UnixSocketWebSocketTransport & Upgrade Framer

    @MainActor
    @Test func webSocketTransportHandles101SplitHeadersPiggybackFragmentedAndEcho() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "ows")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let server = try ScriptedUnixWebSocketServer(path: sockPath) { clientFD, handshake in
            guard let accept = ScriptedUnixWebSocketServer.acceptHeader(from: handshake) else { return }
            // Deliver 101 response headers split across multiple writes, with a piggybacked
            // text frame appended directly onto the final header write.
            let headPart1 = Data("HTTP/1.1 101 Switching ".utf8)
            let headPart2 = Data("Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n".utf8)
            let piggyback = ScriptedUnixWebSocketServer.encodeServerFrame(
                opcode: 0x01,
                fin: true,
                payload: Data("piggybacked".utf8)
            )
            var headPart3 = Data("Sec-WebSocket-Accept: \(accept)\r\n\r\n".utf8)
            headPart3.append(piggyback)

            ScriptedUnixWebSocketServer.writeAll(clientFD, headPart1)
            usleep(10_000)
            ScriptedUnixWebSocketServer.writeAll(clientFD, headPart2)
            usleep(10_000)
            ScriptedUnixWebSocketServer.writeAll(clientFD, headPart3)

            // Send a fragmented text message across initial frame (FIN=0) + continuation frame (FIN=1).
            let frag1 = ScriptedUnixWebSocketServer.encodeServerFrame(
                opcode: 0x01,
                fin: false,
                payload: Data("hello ".utf8)
            )
            let frag2 = ScriptedUnixWebSocketServer.encodeServerFrame(
                opcode: 0x00,
                fin: true,
                payload: Data("fragments".utf8)
            )
            ScriptedUnixWebSocketServer.writeAll(clientFD, frag1)
            usleep(10_000)
            ScriptedUnixWebSocketServer.writeAll(clientFD, frag2)

            // Read one masked client text frame and echo it back.
            if let echoed = ScriptedUnixWebSocketServer.readMaskedClientFrame(clientFD) {
                let reply = ScriptedUnixWebSocketServer.encodeServerFrame(
                    opcode: 0x01,
                    fin: true,
                    payload: echoed
                )
                ScriptedUnixWebSocketServer.writeAll(clientFD, reply)
            }
            usleep(50_000)
        }
        defer { server.close() }

        let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
        var wsComponents = try #require(URLComponents(url: baseURL, resolvingAgainstBaseURL: false))
        wsComponents.scheme = "ws"
        wsComponents.path = "/app/events/stream"
        wsComponents.query = "resume=1"
        var request = URLRequest(url: try #require(wsComponents.url))
        request.setValue("Bearer at_ws_test", forHTTPHeaderField: "Authorization")

        let transport = UnixSocketWebSocketTransport.makeTransport(socketPath: sockPath, request: request)
        defer { transport.cancel(.normalClosure, nil) }
        transport.resume()

        let msg1 = try await transport.receive()
        guard case .string(let text1) = msg1 else {
            Issue.record("Expected piggybacked string frame")
            return
        }
        #expect(text1 == "piggybacked")

        let httpResp = try #require(transport.response() as? HTTPURLResponse)
        #expect(httpResp.statusCode == 101)
        #expect(server.capturedHandshake.contains("GET /app/events/stream?resume=1 HTTP/1.1"))
        #expect(server.capturedHandshake.contains("Authorization: Bearer at_ws_test"))

        let msg2 = try await transport.receive()
        guard case .string(let text2) = msg2 else {
            Issue.record("Expected fragmented string frame")
            return
        }
        #expect(text2 == "hello fragments")

        try await transport.send(.string("client-ping"))
        let msg3 = try await transport.receive()
        guard case .string(let text3) = msg3 else {
            Issue.record("Expected echoed string frame")
            return
        }
        #expect(text3 == "client-ping")
    }

    @MainActor
    @Test func webSocketTransportCapturesNon101HTTPStatusCodes() async throws {
        for status in [401, 404] {
            let (root, sockPath) = try makePrivateSocketPath(prefix: "w\(status)")
            defer { try? FileManager.default.removeItem(atPath: root) }

            let server = try ScriptedUnixWebSocketServer(path: sockPath) { clientFD, _ in
                let response = Data("HTTP/1.1 \(status) Refused\r\nContent-Length: 0\r\n\r\n".utf8)
                ScriptedUnixWebSocketServer.writeAll(clientFD, response)
            }
            defer { server.close() }

            let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
            let request = URLRequest(url: baseURL.appendingPathComponent("stream"))
            let transport = UnixSocketWebSocketTransport.makeTransport(socketPath: sockPath, request: request)
            defer { transport.cancel(.goingAway, nil) }
            transport.resume()

            do {
                _ = try await transport.receive()
                Issue.record("Expected handshake failure for HTTP \(status)")
            } catch {
                let http = try #require(transport.response() as? HTTPURLResponse)
                #expect(http.statusCode == status)
            }
        }
    }

    @MainActor
    @Test func webSocketTransportPreservesCloseCodes1008And4001() async throws {
        for rawCode: UInt16 in [1008, 4001] {
            let (root, sockPath) = try makePrivateSocketPath(prefix: "wc\(rawCode)")
            defer { try? FileManager.default.removeItem(atPath: root) }

            let server = try ScriptedUnixWebSocketServer(path: sockPath) { clientFD, handshake in
                guard let accept = ScriptedUnixWebSocketServer.acceptHeader(from: handshake) else { return }
                let head = Data(
                    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8
                )
                ScriptedUnixWebSocketServer.writeAll(clientFD, head)
                var closePayload = Data([UInt8(rawCode >> 8), UInt8(rawCode & 0xFF)])
                closePayload.append(Data("closed".utf8))
                let closeFrame = ScriptedUnixWebSocketServer.encodeServerFrame(
                    opcode: 0x08,
                    fin: true,
                    payload: closePayload
                )
                ScriptedUnixWebSocketServer.writeAll(clientFD, closeFrame)
                usleep(50_000)
            }
            defer { server.close() }

            let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
            let request = URLRequest(url: baseURL.appendingPathComponent("stream"))
            let transport = UnixSocketWebSocketTransport.makeTransport(socketPath: sockPath, request: request)
            defer { transport.cancel(.goingAway, nil) }
            transport.resume()

            do {
                _ = try await transport.receive()
                Issue.record("Expected close throw for close code \(rawCode)")
            } catch {
                #expect(transport.closeCode().rawValue == Int(rawCode))
                if rawCode == 1008 {
                    #expect(transport.closeCode() == .policyViolation)
                } else if rawCode == 4001 {
                    #expect(WebSocketRecoveryPolicy.isAuthExpiredCloseCode(transport.closeCode()))
                }
            }
        }
    }

    @MainActor
    @Test func webSocketTransportMapsOversizedFrameToEMSGSIZEForRecoveryPolicy() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "wbg")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let server = try ScriptedUnixWebSocketServer(path: sockPath) { clientFD, handshake in
            guard let accept = ScriptedUnixWebSocketServer.acceptHeader(from: handshake) else { return }
            let head = Data(
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8
            )
            ScriptedUnixWebSocketServer.writeAll(clientFD, head)
            let oversized = Data(repeating: 0x78, count: 4096)
            let frame = ScriptedUnixWebSocketServer.encodeServerFrame(
                opcode: 0x01,
                fin: true,
                payload: oversized
            )
            ScriptedUnixWebSocketServer.writeAll(clientFD, frame)
            usleep(100_000)
        }
        defer { server.close() }

        let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
        let request = URLRequest(url: baseURL.appendingPathComponent("stream"))
        let transport = UnixSocketWebSocketTransport.makeTransport(
            socketPath: sockPath,
            request: request,
            maximumMessageSize: 512
        )
        defer { transport.cancel(.goingAway, nil) }
        transport.resume()

        do {
            _ = try await transport.receive()
            Issue.record("Expected EMSGSIZE error for oversized frame")
        } catch {
            #expect(WebSocketRecoveryPolicy.isMessageTooBig(error, closeCode: transport.closeCode()))
            #expect(WebSocketRecoveryPolicy.isTerminalReceiveFailure(error, closeCode: transport.closeCode()))
        }
    }

    @MainActor
    @Test func webSocketTransportCancelDuringHandshakeUnblocksReceiveWithoutHanging() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "wcn")
        defer { try? FileManager.default.removeItem(atPath: root) }

        // Server accepts connection and never responds to the upgrade handshake.
        let server = try ScriptedUnixWebSocketServer(path: sockPath) { _, _ in
            usleep(1_000_000)
        }
        defer { server.close() }

        let baseURL = try #require(UnixSocketURL.baseURL(socketPath: sockPath))
        let request = URLRequest(url: baseURL.appendingPathComponent("stream"))
        let transport = UnixSocketWebSocketTransport.makeTransport(socketPath: sockPath, request: request)
        transport.resume()

        let receiveTask = Task {
            try await transport.receive()
        }
        try await Task.sleep(for: .milliseconds(50))
        transport.cancel(.goingAway, nil)

        let started = ContinuousClock.now
        do {
            _ = try await receiveTask.value
            Issue.record("Expected cancellation error")
        } catch {
            let elapsed = ContinuousClock.now - started
            #expect(elapsed < .seconds(2))
        }
    }

    // MARK: - LocalServerPairingService Orchestration Flows

    @MainActor
    @Test func pairingServiceRevokedMarksDeclinedAndManualConnectReusesOrRotatesKey() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "lps")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let (pem, fingerprint) = makeTestIdentityPEM()
        try Data(pem.utf8).write(to: URL(fileURLWithPath: LocalServerSocketPath.identityPublicKeyPath(dataDir: root)))
        try Data(#"{"token":"sk_owner_test"}"#.utf8).write(to: URL(fileURLWithPath: LocalServerSocketPath.configFilePath(dataDir: root)))

        let listener = try ListeningUnixSocket(path: sockPath)
        defer { listener.close() }

        let suiteName = "LocalServerPairingServiceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let declinedStore = LocalServerDeclinedStore(defaults: defaults)
        let keySlots = InMemoryKeySlotMap()
        let keyProvider = DeviceKeyProvider(
            localStorageFactory: { keySlots.storage(for: $0) },
            useEnclave: { false }
        )
        let serverStore = ServerStore(inMemoryOnlyForLocalQA: true)
        serverStore.load()
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        let makeStubClient: (URL) -> APIClient = { baseURL in
            let config = URLSessionConfiguration.ephemeral
            TestURLProtocol.install(in: config)
            return APIClient(baseURL: baseURL, token: "", configuration: config)
        }

        // Scenario 1: Automatic discovery hits 403 revoked -> marks server declined.
        let revokedScope = TestURLProtocol.routeScope { request in
            let url = request.url ?? URL(string: "http://localhost")!
            let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"revoked"}"#.utf8), resp)
        }
        let service = LocalServerPairingService(
            declinedStore: declinedStore,
            keyProvider: keyProvider,
            makeEnrollClient: makeStubClient,
            addServerReadyHandler: { coord, server, _ in
                coord.serverStore.addOrUpdate(server)
                return .selected
            },
            isPlatformSupported: { true }
        )
        let autoResult = await service.discoverAndEnrollIfNeeded(coordinator: coordinator, dataDir: root)
        revokedScope.end()
        #expect(autoResult == nil)
        #expect(declinedStore.isDeclined(fingerprint))

        // A declined server is skipped by later automatic discovery: no enroll request.
        var declinedPaths: [String] = []
        let declinedScope = TestURLProtocol.routeScope { request in
            let url = request.url ?? URL(string: "http://localhost")!
            declinedPaths.append(url.path)
            let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"revoked"}"#.utf8), resp)
        }
        let declinedResult = await service.discoverAndEnrollIfNeeded(coordinator: coordinator, dataDir: root)
        declinedScope.end()
        #expect(declinedResult == nil)
        #expect(!declinedPaths.contains("/auth/local-enroll"))

        let keyBeforeManual = try keyProvider.loadOrCreateLocal(serverFingerprint: fingerprint).publicKey

        // Scenario 2: connectManually on a still-active key REUSES the existing key
        // via /auth/local-enroll (no accessToken) + signed /auth/refresh proof, without rotating.
        var enrollKeysSeen: [DevicePublicKey] = []
        var sawRefreshProof = false
        let reuseScope = TestURLProtocol.routeScope { request in
            let url = request.url ?? URL(string: "http://localhost")!
            if url.path == "/auth/local-enroll" {
                struct Body: Decodable { let devicePublicKey: DevicePublicKey }
                if let bodyData = Self.readBody(from: request),
                   let body = try? JSONDecoder().decode(Body.self, from: bodyData) {
                    enrollKeysSeen.append(body.devicePublicKey)
                }
                let json = """
                {
                  "deviceId": "dev_local_1",
                  "refreshChallenge": { "nonce": "nonce_reuse", "audience": "oppi:refresh:v1", "expiresAt": 1900000000000 },
                  "serverFingerprint": "\(fingerprint)",
                  "serverName": "Mac Studio"
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            }
            if url.path == "/auth/refresh" {
                sawRefreshProof = true
                let json = """
                {
                  "accessToken": "at_reused_proven",
                  "expiresAt": 1900000000000,
                  "refreshChallenge": { "nonce": "nonce_next", "audience": "oppi:refresh:v1", "expiresAt": 1900000000000 }
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (Data("{}".utf8), resp)
        }
        let reusedServer = try await service.connectManually(coordinator: coordinator, dataDir: root)
        reuseScope.end()

        #expect(reusedServer.id == fingerprint)
        #expect(reusedServer.deviceCredential?.accessToken == "at_reused_proven")
        #expect(sawRefreshProof)
        #expect(enrollKeysSeen == [keyBeforeManual])
        #expect(try keyProvider.loadOrCreateLocal(serverFingerprint: fingerprint).publicKey == keyBeforeManual)
        #expect(!declinedStore.isDeclined(fingerprint))

        // Scenario 3: connectManually when existing key is revoked -> retries once with rotated key,
        // commits new key ONLY after enrollment succeeds, and keeps declined if addServerReady fails!
        declinedStore.markDeclined(fingerprint)
        var rotatedAttemptKeys: [DevicePublicKey] = []
        let failingConnectService = LocalServerPairingService(
            declinedStore: declinedStore,
            keyProvider: keyProvider,
            makeEnrollClient: makeStubClient,
            addServerReadyHandler: { _, _, _ in .failed },
            isPlatformSupported: { true }
        )
        let rotateFailScope = TestURLProtocol.routeScope { request in
            let url = request.url ?? URL(string: "http://localhost")!
            if url.path == "/auth/local-enroll" {
                struct Body: Decodable { let devicePublicKey: DevicePublicKey }
                if let bodyData = Self.readBody(from: request),
                   let body = try? JSONDecoder().decode(Body.self, from: bodyData) {
                    rotatedAttemptKeys.append(body.devicePublicKey)
                }
                if rotatedAttemptKeys.count == 1 {
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!
                    return (Data(#"{"error":"revoked"}"#.utf8), resp)
                }
                let json = """
                {
                  "deviceId": "dev_local_2",
                  "accessToken": "at_rotated",
                  "expiresAt": 1900000000000,
                  "refreshChallenge": { "nonce": "nonce_rot", "audience": "oppi:refresh:v1", "expiresAt": 1900000000000 },
                  "serverFingerprint": "\(fingerprint)",
                  "serverName": "Mac Studio"
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), resp)
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (Data("{}".utf8), resp)
        }
        do {
            _ = try await failingConnectService.connectManually(coordinator: coordinator, dataDir: root)
            Issue.record("Expected connectionFailed")
        } catch let error as LocalServerPairingError {
            #expect(error == .connectionFailed)
        }
        rotateFailScope.end()

        // First attempt used old key, second rotated; declined stays set because connect failed.
        #expect(rotatedAttemptKeys.count == 2)
        if rotatedAttemptKeys.count == 2 {
            #expect(rotatedAttemptKeys[0] == keyBeforeManual)
            #expect(rotatedAttemptKeys[1] != keyBeforeManual)
            #expect(try keyProvider.loadOrCreateLocal(serverFingerprint: fingerprint).publicKey == rotatedAttemptKeys[1])
        }
        #expect(declinedStore.isDeclined(fingerprint))
    }

    @MainActor
    @Test func pairingService404SetsUpdateNoticeAndUnknownDeviceTriggersReenroll() async throws {
        let (root, sockPath) = try makePrivateSocketPath(prefix: "lpu")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let (pem, fingerprint) = makeTestIdentityPEM()
        try Data(pem.utf8).write(to: URL(fileURLWithPath: LocalServerSocketPath.identityPublicKeyPath(dataDir: root)))
        try Data(#"{"token":"sk_owner_test"}"#.utf8).write(to: URL(fileURLWithPath: LocalServerSocketPath.configFilePath(dataDir: root)))

        let listener = try ListeningUnixSocket(path: sockPath)
        defer { listener.close() }

        let suiteName = "LocalServerPairingServiceUnknown.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let declinedStore = LocalServerDeclinedStore(defaults: defaults)
        let keySlots = InMemoryKeySlotMap()
        let keyProvider = DeviceKeyProvider(
            localStorageFactory: { keySlots.storage(for: $0) },
            useEnclave: { false }
        )
        let serverStore = ServerStore(inMemoryOnlyForLocalQA: true)
        serverStore.load()
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        let makeStubClient: (URL) -> APIClient = { baseURL in
            let config = URLSessionConfiguration.ephemeral
            TestURLProtocol.install(in: config)
            return APIClient(baseURL: baseURL, token: "", configuration: config)
        }

        let service = LocalServerPairingService(
            declinedStore: declinedStore,
            keyProvider: keyProvider,
            makeEnrollClient: makeStubClient,
            addServerReadyHandler: { coord, server, _ in
                coord.serverStore.addOrUpdate(server)
                return .selected
            },
            isPlatformSupported: { true }
        )

        // 404 -> sets serverUpdateRequired notice and does not mark declined.
        let notFoundScope = TestURLProtocol.routeScope { request in
            let url = request.url ?? URL(string: "http://localhost")!
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"Not found"}"#.utf8), resp)
        }
        let notFoundResult = await service.discoverAndEnrollIfNeeded(coordinator: coordinator, dataDir: root)
        notFoundScope.end()
        #expect(notFoundResult == nil)
        #expect(service.notice == LocalServerPairingService.Notice.serverUpdateRequired)
        #expect(service.visibleNotice(for: .notConnected) != nil)
        #expect(service.visibleNotice(for: .connected(serverName: "Mac")) == nil)
        #expect(!declinedStore.isDeclined(fingerprint))

        // Seed an existing local server whose connection is rejected with `unknown_device`
        // (simulating a server data reset): status is `.disconnected` (not `.revoked`)
        // and automatic discovery re-enrolls cleanly.
        let creds = ServerCredentials(
            host: sockPath,
            port: 0,
            token: "",
            name: "Mac Studio",
            scheme: .unix,
            serverFingerprint: fingerprint,
            deviceCredential: DeviceCredential(
                deviceId: "dev_old",
                accessToken: "at_old",
                expiresAt: 1,
                refreshChallenge: nil
            )
        )
        let existingServer = try #require(PairedServer(from: creds))
        serverStore.addOrUpdate(existingServer)
        let conn = ServerConnection()
        coordinator.installPreviewConnection(conn, serverId: fingerprint)
        conn.devicePairingWasRejected(
            code: "unknown_device",
            scheme: .unix,
            serverId: fingerprint,
            declinedStore: declinedStore
        )
        #expect(!declinedStore.isDeclined(fingerprint))
        #expect(service.status(in: coordinator) == .disconnected(serverName: "Mac Studio"))

        let reenrollScope = TestURLProtocol.routeScope { request in
            let url = request.url ?? URL(string: "http://localhost")!
            let json = """
            {
              "deviceId": "dev_new_after_reset",
              "accessToken": "at_new",
              "expiresAt": 1900000000000,
              "refreshChallenge": { "nonce": "n_reset", "audience": "oppi:refresh:v1", "expiresAt": 1900000000000 },
              "serverFingerprint": "\(fingerprint)",
              "serverName": "Mac Studio"
            }
            """
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        }
        let reenrolled = await service.discoverAndEnrollIfNeeded(coordinator: coordinator, dataDir: root)
        reenrollScope.end()
        #expect(reenrolled?.deviceCredential?.deviceId == "dev_new_after_reset")
        #expect(service.notice == nil)
    }

    // MARK: - Transport Plan, iOS Guard, Declined Store, Naming, PairAgainFlow

    @Test func transportPlanAndURLProtocolFollowPlatformCapability() throws {
        let sockPath = "/Users/alice/.config/oppi/run/oppi.sock"
        let creds = ServerCredentials(
            host: sockPath,
            port: 0,
            token: "",
            name: "Mac Studio",
            scheme: .unix,
            serverFingerprint: "sha256:abc"
        )
        let lan = LANDiscoveredEndpoint(
            host: "192.168.1.5",
            port: 7749,
            serverFingerprintPrefix: "abc",
            tlsCertFingerprintPrefix: nil
        )
        let defaultConfig = TunnelRoute.defaultSessionConfiguration(route: .direct)
        let hasUnixProtocol = defaultConfig.protocolClasses?.contains(where: { $0 == UnixSocketURLProtocol.self }) == true

        #if targetEnvironment(macCatalyst)
        let candidates = try ServerTransportPlanResolver.candidates(
            credentials: creds,
            discoveredLANEndpoint: lan
        )
        #expect(candidates.count == 1)
        #expect(candidates.first?.transportPath == .unix)
        #expect(UnixSocketURL.socketPath(from: candidates.first?.baseURL) == sockPath)
        #expect(hasUnixProtocol)
        #else
        // On iOS, `.unix` routes and UnixSocketURLProtocol registration must stay completely disabled.
        #expect(LANEndpointSelection.select(credentials: creds, discoveredEndpoint: lan) == nil)
        #expect(throws: APIError.self) {
            _ = try ServerTransportPlanResolver.candidates(credentials: creds, discoveredLANEndpoint: lan)
        }
        #expect(!hasUnixProtocol)
        #endif
    }

    @MainActor
    @Test func declinedStoreAndDeviceNaming() {
        let suiteName = "LocalUnixSocketPairingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = LocalServerDeclinedStore(defaults: defaults)
        #expect(!store.isDeclined("sha256:aaa"))
        store.markDeclined("sha256:aaa")
        #expect(store.isDeclined("sha256:aaa"))
        store.clearDeclined("sha256:aaa")
        #expect(!store.isDeclined("sha256:aaa"))

        #expect(LocalServerPairingService.localDeviceName(deviceName: "Mac Studio", hostName: "studio.local") == "Mac Studio")
        #expect(LocalServerPairingService.localDeviceName(deviceName: "iPad", hostName: "Mac-Mini.local") == "Mac-Mini")
        let longName = LocalServerPairingService.localDeviceName(deviceName: String(repeating: "M", count: 80), hostName: "mac.local")
        #expect(longName.count <= PairingDeviceName.maxLength)
        // iOS display for "code" must remain unchanged; "local" formats as "Local".
        #expect(PairingApprovalPromptFormatting.method("code") == "code")
        #expect(PairingApprovalPromptFormatting.method("local") == "Local")
    }

    @MainActor
    @Test func pairAgainFlowOnUnixServerPresentsSheetWithoutTrapping() throws {
        let root = makeTestAppRoot()
        let host = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let creds = ServerCredentials(
            host: "/Users/alice/.config/oppi/run/oppi.sock",
            port: 0,
            token: "",
            name: "Mac Studio",
            scheme: .unix,
            serverFingerprint: "sha256:unix-pair-again"
        )
        let unixServer = try #require(PairedServer(from: creds))

        PairAgainFlow.present(
            for: unixServer,
            from: host,
            root: root,
            localUnixSocketPairing: true
        )

        let nav = try #require(host.presentedViewController as? RouterNavigationController)
        let macSettings = try #require(nav.viewControllers.first as? MacServerSettingsViewController)
        #expect(macSettings.navigationItem.leftBarButtonItem != nil)
    }

    @MainActor
    @Test func coldLaunchRevocationOfUnixServerMarksDeclinedBeforeRouteCommits() {
        let suiteName = "ColdLaunchRevocationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let declinedStore = LocalServerDeclinedStore(defaults: defaults)

        let connection = ServerConnection()
        #expect(connection.credentials == nil)
        #expect(connection.currentServerId == nil)

        connection.devicePairingWasRejected(
            code: "revoked",
            scheme: .unix,
            serverId: "sha256:cold-launch-unix",
            declinedStore: declinedStore
        )

        #expect(connection.devicePairing == .rejected)
        #expect(connection.rejectedCode == "revoked")
        #expect(declinedStore.isDeclined("sha256:cold-launch-unix"))
    }

    // MARK: - Helpers

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }

    private func makeShortTempDir(prefix: String) -> String {
        let path = "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func makePrivateSocketPath(prefix: String) throws -> (root: String, sockPath: String) {
        let root = makeShortTempDir(prefix: prefix)
        let runDir = (root as NSString).appendingPathComponent("run")
        try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        #expect(Darwin.chmod(runDir, 0o700) == 0)
        let sockPath = (runDir as NSString).appendingPathComponent("oppi.sock")
        return (root, sockPath)
    }

    private func makeTestIdentityPEM() -> (pem: String, fingerprint: String) {
        let key = Curve25519.Signing.PrivateKey()
        let rawPublicKey = key.publicKey.rawRepresentation
        let spkiPrefix = Data([0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00])
        let spkiBase64 = (spkiPrefix + rawPublicKey).base64EncodedString()
        let pem = "-----BEGIN PUBLIC KEY-----\n\(spkiBase64)\n-----END PUBLIC KEY-----\n"
        let expectedDigest = Data(SHA256.hash(data: rawPublicKey))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return (pem, "sha256:\(expectedDigest)")
    }
}

private final class InMemoryKeySlot: DeviceKeySealedStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var blob: Data?

    func load() throws -> Data? { lock.withLock { blob } }
    func save(_ data: Data) throws { lock.withLock { blob = data } }
}

private final class InMemoryKeySlotMap: @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [String: InMemoryKeySlot] = [:]

    func storage(for fingerprint: String) -> InMemoryKeySlot {
        lock.withLock {
            if let existing = slots[fingerprint] { return existing }
            let slot = InMemoryKeySlot()
            slots[fingerprint] = slot
            return slot
        }
    }
}

private final class ListeningUnixSocket {
    let fd: Int32
    let path: String

    init(path: String) throws {
        self.path = path
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (idx, byte) in bytes.enumerated() { buf[idx] = byte }
            buf[bytes.count] = 0
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(sock)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        guard Darwin.listen(sock, 8) == 0 else {
            let err = errno
            Darwin.close(sock)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        self.fd = sock
    }

    func close() {
        Darwin.close(fd)
        unlink(path)
    }
}

private final class SingleResponseUnixHTTPServer: @unchecked Sendable {
    private let listener: ListeningUnixSocket
    private let lock = NSLock()
    private var _capturedRequest = ""

    var capturedRequest: String {
        lock.withLock { _capturedRequest }
    }

    init(path: String, response: String) throws {
        self.listener = try ListeningUnixSocket(path: path)
        let listenFD = listener.fd
        let responseBytes = Array(response.utf8)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let clientFD = Darwin.accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }
            var buffer = [UInt8](repeating: 0, count: 8192)
            let readCount = Darwin.read(clientFD, &buffer, buffer.count)
            if readCount > 0 {
                let text = String(decoding: buffer.prefix(readCount), as: UTF8.self)
                self?.lock.withLock { self?._capturedRequest = text }
                _ = responseBytes.withUnsafeBytes { raw in
                    Darwin.write(clientFD, raw.baseAddress, raw.count)
                }
            }
        }
    }

    func close() {
        listener.close()
    }
}

private final class StallingUnixHTTPServer: @unchecked Sendable {
    private let listener: ListeningUnixSocket

    init(path: String) throws {
        self.listener = try ListeningUnixSocket(path: path)
        let listenFD = listener.fd
        DispatchQueue.global(qos: .userInitiated).async {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }
            var buffer = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.read(clientFD, &buffer, buffer.count)
            let head = Array("HTTP/1.1 200 OK\r\nContent-Length: 10000\r\n\r\npartial".utf8)
            _ = head.withUnsafeBytes { raw in Darwin.write(clientFD, raw.baseAddress, raw.count) }
            usleep(1_000_000)
        }
    }

    func close() {
        listener.close()
    }
}

private final class EchoBodyUnixHTTPServer: @unchecked Sendable {
    private let listener: ListeningUnixSocket
    private let lock = NSLock()
    private var _capturedHeaders = ""
    private var _capturedBody = Data()

    var capturedHeaders: String { lock.withLock { _capturedHeaders } }
    var capturedBody: Data { lock.withLock { _capturedBody } }

    init(path: String, readDelayMs: UInt32 = 0) throws {
        self.listener = try ListeningUnixSocket(path: path)
        let listenFD = listener.fd
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let clientFD = Darwin.accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }

            let headerTerm = Data([0x0D, 0x0A, 0x0D, 0x0A])
            var raw = Data()
            var buf = [UInt8](repeating: 0, count: 16_384)
            var headRange: Range<Data.Index>?
            while headRange == nil {
                let n = Darwin.read(clientFD, &buf, buf.count)
                if n <= 0 { return }
                raw.append(buf, count: n)
                headRange = raw.range(of: headerTerm)
            }
            guard let range = headRange else { return }
            let headerText = String(decoding: raw.subdata(in: raw.startIndex..<range.lowerBound), as: UTF8.self)
            self?.lock.withLock { self?._capturedHeaders = headerText }
            var remainder = Data(raw.subdata(in: range.upperBound..<raw.endIndex))

            let body: Data
            if headerText.lowercased().contains("transfer-encoding: chunked") {
                body = Self.readChunkedBody(fd: clientFD, initial: remainder)
            } else {
                let contentLength = Self.parseContentLength(headerText) ?? 0
                while remainder.count < contentLength {
                    if readDelayMs > 0 { usleep(readDelayMs * 1000) }
                    let n = Darwin.read(clientFD, &buf, buf.count)
                    if n <= 0 { break }
                    remainder.append(buf, count: n)
                }
                body = Data(remainder.prefix(contentLength))
            }

            self?.lock.withLock { self?._capturedBody = body }
            let bodyText = "\(body.count)"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(bodyText.utf8.count)\r\n\r\n\(bodyText)"
            ScriptedUnixWebSocketServer.writeAll(clientFD, Data(response.utf8))
        }
    }

    func close() {
        listener.close()
    }

    private static func parseContentLength(_ headerText: String) -> Int? {
        for line in headerText.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            if parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private static func readChunkedBody(fd: Int32, initial: Data) -> Data {
        var buffer = initial
        var result = Data()
        var readBuf = [UInt8](repeating: 0, count: 16_384)
        let crlf = Data([0x0D, 0x0A])

        func ensure(_ count: Int) -> Bool {
            while buffer.count < count {
                let n = Darwin.read(fd, &readBuf, readBuf.count)
                if n <= 0 { return false }
                buffer.append(readBuf, count: n)
            }
            return true
        }

        while true {
            while buffer.range(of: crlf) == nil {
                let n = Darwin.read(fd, &readBuf, readBuf.count)
                if n <= 0 { return result }
                buffer.append(readBuf, count: n)
            }
            guard let lineRange = buffer.range(of: crlf) else { return result }
            let sizeText = String(decoding: buffer.subdata(in: buffer.startIndex..<lineRange.lowerBound), as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            buffer.removeSubrange(buffer.startIndex..<lineRange.upperBound)
            guard let chunkSize = Int(sizeText, radix: 16) else { return result }
            if chunkSize == 0 {
                return result
            }
            guard ensure(chunkSize + 2) else { return result }
            result.append(buffer.prefix(chunkSize))
            buffer.removeFirst(chunkSize + 2)
        }
    }
}

private final class ScriptedUnixWebSocketServer: @unchecked Sendable {
    private let listener: ListeningUnixSocket
    private let lock = NSLock()
    private var _capturedHandshake = ""

    var capturedHandshake: String { lock.withLock { _capturedHandshake } }

    init(path: String, handler: @escaping @Sendable (Int32, String) -> Void) throws {
        self.listener = try ListeningUnixSocket(path: path)
        let listenFD = listener.fd
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let clientFD = Darwin.accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }

            let term = Data([0x0D, 0x0A, 0x0D, 0x0A])
            var raw = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while raw.range(of: term) == nil {
                let n = Darwin.read(clientFD, &buf, buf.count)
                if n <= 0 { return }
                raw.append(buf, count: n)
            }
            let handshake = String(decoding: raw, as: UTF8.self)
            self?.lock.withLock { self?._capturedHandshake = handshake }
            handler(clientFD, handshake)
        }
    }

    func close() {
        listener.close()
    }

    static func acceptHeader(from handshake: String) -> String? {
        for line in handshake.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            if parts[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Sec-WebSocket-Key") == .orderedSame {
                let key = parts[1].trimmingCharacters(in: .whitespaces)
                return UnixWebSocketUpgradeFramer.expectedAccept(for: key)
            }
        }
        return nil
    }

    static func encodeServerFrame(opcode: UInt8, fin: Bool, payload: Data) -> Data {
        var frame = Data()
        frame.append((fin ? 0x80 : 0x00) | (opcode & 0x0F))
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len))
        } else if len <= Int(UInt16.max) {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }

    static func readMaskedClientFrame(_ fd: Int32) -> Data? {
        func readExact(_ count: Int) -> Data? {
            var data = Data()
            var buf = [UInt8](repeating: 0, count: count)
            while data.count < count {
                let n = Darwin.read(fd, &buf, count - data.count)
                if n <= 0 { return nil }
                data.append(buf, count: n)
            }
            return data
        }

        guard let header = readExact(2) else { return nil }
        let masked = (header[1] & 0x80) != 0
        var length = Int(header[1] & 0x7F)
        if length == 126 {
            guard let ext = readExact(2) else { return nil }
            length = (Int(ext[0]) << 8) | Int(ext[1])
        } else if length == 127 {
            guard let ext = readExact(8) else { return nil }
            length = ext.reduce(0) { ($0 << 8) | Int($1) }
        }
        let maskKey = masked ? readExact(4) : nil
        guard var payload = readExact(length) else { return nil }
        if let maskKey {
            for i in 0..<payload.count {
                payload[i] ^= maskKey[i % 4]
            }
        }
        return payload
    }

    static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }
}
