import CryptoKit
import Darwin
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Security
import Synchronization
import Testing
@testable import Oppi

@Suite("NIOSSH public-key PTY session", .serialized)
struct SSHPTYSessionTests {
    @Test func unknownAndMismatchedHostKeysCloseBeforeUserAuthentication() async throws {
        for saved in [Optional<SSHHostKey>.none, SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMismatch") ] {
            let fixture = try await SSHFixture.start()
            defer { fixture.close() }
            do {
                _ = try await SSHPTYSession.connect(
                    configuration: fixture.clientConfiguration(savedHostKey: saved),
                    socket: fixture.clientSocket,
                    sink: { _ in }
                )
                Issue.record("Untrusted host key unexpectedly connected")
            } catch let error as SSHConnectionError {
                if saved == nil {
                    guard case .unknownHostKey = error else {
                        Issue.record("Expected unknown host key, got \(error)")
                        continue
                    }
                } else {
                    guard case .hostKeyMismatch = error else {
                        Issue.record("Expected host key mismatch, got \(error)")
                        continue
                    }
                }
            }
            #expect(fixture.authRequests == 0)
        }
    }

    @Test func keyExchangeFailureHasAnActionableMapping() async throws {
        let fixture = try await SSHFixture.start(failKeyExchange: true)
        defer { fixture.close() }

        do {
            _ = try await fixture.connect(sink: { _ in })
            Issue.record("Connection with no mutually supported algorithms unexpectedly succeeded")
        } catch let error as SSHConnectionError {
            guard case .unsupportedAlgorithms = error else {
                Issue.record("Expected key-exchange failure, got \(error)")
                return
            }
            #expect(error.message.contains("no supported algorithm"))
        }
    }

    @Test func passwordSignInSharesThePreflightOfferAndRejectsWithoutRetry() async throws {
        for credential in ["fixture-correct", "fixture-wrong"] {
            let fixture = try await SSHFixture.start(auth: .passwordOnly)
            defer { fixture.close() }
            do {
                let session = try await SSHPTYSession.connect(configuration: .init(
                    username: "fixture", authentication: .password(credential), savedHostKey: SSHHostKey(openSSH: String(openSSHPublicKey: fixture.hostKey.publicKey))
                ), socket: fixture.clientSocket, sink: { _ in })
                #expect(credential == "fixture-correct")
                #expect(fixture.channelRequests.filter { !$0.hasPrefix("env:") }.prefix(2).elementsEqual(["pty", "shell"]))
                await session.cancel()
            } catch let error as SSHConnectionError {
                #expect(credential == "fixture-wrong")
                #expect(error == .authenticationFailed)
                #expect(fixture.channelRequests.isEmpty)
            }
            #expect(fixture.authKinds == ["password"])
        }
    }

    @Test func setupCheckUsesTheSharedConnectionAndKeepsItsOwnWording() async throws {
        let fixture = try await SSHFixture.start(auth: .passwordOnly)
        defer { fixture.close() }
        await #expect(throws: SSHPreflightFailure.authenticationFailed) {
            _ = try await SSHPreflightClient.run(
                .init(username: "fixture", password: "fixture-wrong", savedHostKey: fixture.savedHostKey),
                socket: fixture.clientSocket, installer: nil
            )
        }
        #expect(fixture.authKinds == ["password"])

        let unknown = try await SSHFixture.start(auth: .passwordOnly)
        defer { unknown.close() }
        do {
            _ = try await SSHPreflightClient.run(
                .init(username: "fixture", password: "fixture-correct", savedHostKey: nil),
                socket: unknown.clientSocket, installer: nil
            )
            Issue.record("Unknown host key unexpectedly signed in")
        } catch SSHPreflightFailure.unknownHostKey(let presented) {
            #expect(presented == unknown.savedHostKey)
        }
        #expect(unknown.authRequests == 0)
    }

    @Test func cancellingDuringSignInClosesTheConnectionNow() async throws {
        // The server never answers user authentication, so only Cancel (or the
        // 20 s sign-in deadline) can end the attempt.
        let fixture = try await SSHFixture.start(auth: .passwordOnly, holdAuthentication: true)
        defer { fixture.close() }
        let checking = Task {
            try await SSHPreflightClient.run(
                .init(username: "fixture", password: "fixture-correct", savedHostKey: fixture.savedHostKey),
                socket: fixture.clientSocket, installer: nil
            )
        }
        try await fixture.authenticationHeld.futureResult.get()
        let cancelled = ContinuousClock.now
        checking.cancel()
        await #expect(throws: CancellationError.self) { _ = try await checking.value }
        try await fixture.clientClosed.futureResult.get()
        #expect(ContinuousClock.now - cancelled < .seconds(5))
    }

    @Test func acceptedPublicKeyOpensPTYThenShellAndSupportsWindowChange() async throws {
        let fixture = try await SSHFixture.start()
        let collector = EventCollector()
        let session = try await fixture.connect(sink: collector.receive)
        defer { fixture.close() }

        #expect(fixture.authRequests == 1)
        #expect(fixture.authKinds == ["publickey"])
        #expect(fixture.channelRequests.filter { !$0.hasPrefix("env:") }.prefix(2).elementsEqual(["pty", "shell"]))

        try await session.resize(columns: 132, rows: 43, pixelWidth: 1200, pixelHeight: 800)
        try await fixture.windowChanged.futureResult.get()
        #expect(fixture.lastWindow == .init(columns: 132, rows: 43, pixelWidth: 1200, pixelHeight: 800))
        await session.cancel()
    }

    /// pi picks its image protocol from env, and sshd takes only `LANG`/`LC_*`: the
    /// terminal names itself as `LC_TERMINAL` once the PTY is granted, ahead of the shell
    /// or the startup command, and a host that ignores the requests changes nothing.
    @Test func terminalNamesItselfWithEnvironmentRequestsBetweenThePTYAndTheShell() async throws {
        let shell = try await SSHFixture.start()
        let shellSession = try await shell.connect(sink: { _ in })
        defer { shell.close() }
        let requests = shell.channelRequests
        #expect(requests.count == 4)
        #expect(requests.first == "pty" && requests.last == "shell")
        #expect(requests[1] == "env:LC_TERMINAL=Oppi")
        #expect(requests[2].hasPrefix("env:LC_TERMINAL_VERSION=") && requests[2].count > "env:LC_TERMINAL_VERSION=".count)
        await shellSession.cancel()

        let command = try await SSHFixture.start()
        let commandSession = try await command.connect(command: "herdr", sink: { _ in })
        defer { command.close() }
        #expect(command.channelRequests.map { $0.hasPrefix("env:") ? "env" : $0 } == ["pty", "env", "env", "exec:herdr"])
        await commandSession.cancel()
    }

    @Test func startupCommandReplacesTheShellAndSideCommandsUseTheirOwnChannel() async throws {
        let fixture = try await SSHFixture.start()
        let collector = EventCollector()
        let session = try await fixture.connect(command: "herdr", sink: collector.receive)
        defer { fixture.close() }
        #expect(fixture.channelRequests.filter { !$0.hasPrefix("env:") }.prefix(2).elementsEqual(["pty", "exec:herdr"]))

        let result = try await session.run("herdr api snapshot")
        #expect(result == SSHExecResult(output: Data("ran herdr api snapshot".utf8), errorOutput: Data("warn".utf8), exitStatus: 3))
        #expect(!fixture.channelRequests.contains("shell"))
        // The side command's close does not end the terminal.
        try await session.send(Data("still here".utf8))
        #expect(!collector.events.contains(.closed))
        await #expect(throws: SSHConnectionError.commandOutputTooLarge) {
            try await session.run("big", maximumOutputBytes: 4)
        }
        await session.cancel()
    }

    @Test func sideCommandStdinLargerThanTheReceiveWindowArrivesWholeBeforeEOF() async throws {
        // 64 × 32 KiB packets = a 2 MiB window, so this upload must wait for
        // window adjusts; EOF may only follow the last byte.
        let fixture = try await SSHFixture.start(maximumPacketSize: 32 * 1024)
        let session = try await fixture.connect(sink: { _ in })
        defer { fixture.close() }

        let input = Data(repeating: 0x41, count: 3 * 1024 * 1024)
        let result = try await session.run("count-stdin", input: input, timeout: .seconds(30))
        #expect(result == SSHExecResult(output: Data("\(input.count)".utf8), errorOutput: Data(), exitStatus: 0))
        await session.cancel()
    }

    @Test func rejectedPublicKeyNeverFallsBackToPassword() async throws {
        let fixture = try await SSHFixture.start(auth: .rejectPublicKey)
        defer { fixture.close() }

        await #expect(throws: SSHConnectionError.authenticationFailed) {
            _ = try await fixture.connect(sink: { _ in })
        }
        #expect(fixture.authRequests == 1)
        #expect(fixture.authKinds == ["publickey"])
    }

    @Test func passwordOnlyServerFailsClosedWithoutAnAuthenticationRequest() async throws {
        let fixture = try await SSHFixture.start(auth: .passwordOnly)
        defer { fixture.close() }

        await #expect(throws: SSHConnectionError.publicKeyNotAllowed) {
            _ = try await fixture.connect(sink: { _ in })
        }
        // NIOSSH starts with the configured public key before the server's
        // first failure advertises password-only. It must never offer password.
        #expect(fixture.authKinds == ["publickey"])
    }

    @Test func rejectedPTYReplySurfacesTheSpecificFailure() async throws {
        let fixture = try await SSHFixture.start(rejectPTY: true)
        defer { fixture.close() }

        await #expect(throws: SSHConnectionError.ptyRequestRejected) {
            _ = try await fixture.connect(sink: { _ in })
        }
        #expect(fixture.channelRequests == ["pty"])
    }

    @Test func inputBurstLargerThanReceiveWindowArrivesWithoutApplicationBuffering() async throws {
        let fixture = try await SSHFixture.start(maximumPacketSize: 32 * 1024, expectedInputBytes: 3 * 1024 * 1024)
        let collector = EventCollector()
        let session = try await fixture.connect(sink: collector.receive)
        defer { fixture.close() }

        // The advertised receive window is 64 × 32 KiB = 2 MiB. This single
        // write must be fragmented, become non-writable, and resume only after
        // window-adjust messages; the application owner queues no extra input.
        let burst = Data(repeating: 0x5A, count: 3 * 1024 * 1024)
        try await session.send(burst)
        try await fixture.inputReceived.futureResult.get()
        #expect(fixture.inputBytes == burst.count)
        #expect(collector.events.contains(.writabilityChanged(false)))
        #expect(collector.events.last(where: {
            if case .writabilityChanged = $0 { true } else { false }
        }) == .writabilityChanged(true))
        await session.cancel()
    }

    @Test func serverDroppingAfterAuthenticationBeforeThePTYOpensFailsConnect() async throws {
        // Regression: when opening the PTY channel throws before the child
        // handler is installed, the `ready` promise used to be dropped
        // uncompleted. NIO traps on that in Debug, which crashes the process.
        for _ in 0..<5 {
            let fixture = try await SSHFixture.start(closeAfterAuth: true)
            defer { fixture.close() }
            await #expect(throws: SSHConnectionError.self) {
                _ = try await fixture.connect(sink: { _ in })
            }
            #expect(fixture.authRequests == 1)
            #expect(fixture.channelRequests.isEmpty)
        }
    }

    @Test func failureOpeningThePTYChannelCompletesTheReadyPromise() async throws {
        // A parent channel with no NIOSSHHandler makes opening throw before the
        // child handler exists, as when the connection drops right after
        // sign-in. `ready` must still complete; the sentinel fails the test
        // instead of hanging or leaking the promise.
        var descriptors = [Int32](repeating: 0, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        defer { Darwin.close(descriptors[1]) }
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let parent = try await ClientBootstrap(group: loop).withConnectedSocket(descriptors[0]).get()
        defer { parent.close(promise: nil) }
        struct Hung: Error {}
        let ready = loop.makePromise(of: Void.self)
        let sentinel = loop.scheduleTask(in: .seconds(2)) { ready.fail(Hung()) }
        defer { sentinel.cancel() }

        await #expect(throws: (any Error).self) {
            _ = try await SSHPTYSession.openTerminal(
                on: parent,
                configuration: .init(
                    username: "u",
                    authentication: .deviceKey(SSHIdentity(
                        privateKey: NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey()), isHardwareBacked: false
                    )),
                    savedHostKey: nil
                ),
                ready: ready,
                sink: { _ in }
            )
        }
        do {
            try await ready.futureResult.get()
            Issue.record("ready unexpectedly succeeded")
        } catch is Hung {
            Issue.record("ready was never completed when opening the PTY channel failed")
        } catch {}
    }

    @Test func exitStatusSentAfterEOFStillReachesTheEventStream() async throws {
        let fixture = try await SSHFixture.start()
        let collector = EventCollector()
        let session = try await fixture.connect(sink: collector.receive)
        defer { fixture.close() }

        fixture.finishTerminal(exitStatus: 3, eofBeforeExitStatus: true)
        try await collector.closed.futureResult.get()

        let terminalEvents = collector.events.filter {
            switch $0 {
            case .eof, .exitStatus, .closed: true
            default: false
            }
        }
        #expect(terminalEvents == [.eof, .exitStatus(3), .closed])
        await session.cancel()
    }

    @Test(.timeLimit(.minutes(1)))
    func slowConsumerBackpressuresRemoteOutputInsteadOfOverflowingOrDroppingBytes() async throws {
        let fixture = try await SSHFixture.start(maximumPacketSize: 32 * 1024)
        defer { fixture.close() }
        // 12 MiB is three times the queue's fail-loud ceiling. The consumer is far
        // slower than loopback, so without read backpressure the queue overflows.
        let queue = SSHTerminalEventQueue()
        let session = try await fixture.connect(flow: queue.flow, sink: queue.push)
        let total = 12 * 1024 * 1024
        let chunkSize = 64 * 1024

        let sender = Task {
            var offset = 0
            while offset < total {
                var chunk = Data(count: chunkSize)
                chunk.withUnsafeMutableBytes { buffer in
                    for index in 0..<buffer.count { buffer[index] = backpressurePattern(at: offset + index) }
                }
                try await fixture.send(chunk)
                offset += chunkSize
            }
            fixture.finishTerminal(exitStatus: 0)
        }

        var received = 0
        var mismatches = 0
        var receivedWhenExitReported: Int?
        var events = [SSHPTYEvent]()
        var firstBatch = true
        for await _ in queue.wake {
            let items = queue.drain()
            var batchBytes = 0
            for item in items {
                switch item {
                case .event(.data(let bytes)):
                    for (index, byte) in bytes.enumerated() where byte != backpressurePattern(at: received + index) { mismatches += 1 }
                    received += bytes.count
                    batchBytes += bytes.count
                case .event(let event):
                    events.append(event)
                    if case .exitStatus = event { receivedWhenExitReported = received }
                case .overflow:
                    Issue.record("Queue overflowed: remote output was not slowed by backpressure")
                case .snapshot, .snapshotRecords, .ended, .disconnected, .data:
                    Issue.record("A PTY session queued an item only a Rex pane sends: \(item)")
                }
            }
            // A stalled main actor on the first batch, then a slow consumer.
            try await Task.sleep(for: firstBatch ? .milliseconds(500) : .milliseconds(20))
            firstBatch = false
            queue.release(bytes: batchBytes)
        }
        try await sender.value

        #expect(received == total)
        #expect(mismatches == 0)
        // Exit status is reported only after every byte that preceded it.
        #expect(receivedWhenExitReported == total)
        #expect(events.contains(.exitStatus(0)))
        #expect(events.last == .closed)
        // Bounded by the low-water mark plus one 2 MiB receive window, not by the volume.
        #expect(queue.peakQueuedBytes < 3 * 1024 * 1024)
        await session.cancel()
    }

    /// A terminal whose screen already has a size asks for its PTY at that
    /// size, so the host lays out its first prompt and MOTD for the screen.
    @Test func thePTYOpensAtTheRequestedWindow() async throws {
        let fixture = try await SSHFixture.start()
        defer { fixture.close() }
        let session = try await SSHPTYSession.connect(
            username: "fixture-user", savedHostKey: fixture.savedHostKey,
            window: SSHPTYWindow(columns: 46, rows: 53, pixelWidth: 1104, pixelHeight: 2491),
            prepareAuthentication: { .deviceKey(SSHIdentity(privateKey: fixture.userKey, isHardwareBacked: false)) },
            dial: { fixture.clientSocket },
            sink: { _ in }
        )
        #expect(fixture.ptyWindow == .init(columns: 46, rows: 53, pixelWidth: 1104, pixelHeight: 2491))
        await session.cancel()
    }

    @Test func presenceEvaluationPrecedesDialAndSignInDeadline() async throws {
        let context = ControlledPresenceContext()
        let fixture = try await SSHFixture.start(auth: .passwordOnly)
        defer { fixture.close() }
        let dialed = Mutex(false)
        let connecting = Task {
            try await SSHPTYSession.connect(
                username: "fixture", savedHostKey: SSHHostKey(openSSH: String(openSSHPublicKey: fixture.hostKey.publicKey)),
                signInTimeout: .seconds(1),
                prepareAuthentication: {
                    _ = try await SSHIdentityKeyStore.authenticatedIdentity(context: context)
                    return .password("fixture-correct")
                }, dial: {
                    #expect(context.evaluated.withLock { $0 })
                    dialed.withLock { $0 = true }
                    return fixture.clientSocket
                }, sink: { _ in }
            )
        }
        await context.started.first(where: { _ in true })
        #expect(!dialed.withLock { $0 })
        #expect(fixture.authRequests == 0)
        // Presence outlasts the (shortened) network sign-in timeout. Once
        // approved, a fresh deadline must still allow authentication to finish.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(!dialed.withLock { $0 })
        context.approve()
        let session = try await connecting.value
        #expect(dialed.withLock { $0 })
        #expect(fixture.authRequests == 1)
        await session.cancel()
    }

    @Test func cancellationDuringPresenceInvalidatesContextAndNeverDialsEvenAfterApproval() async throws {
        let context = ControlledPresenceContext()
        let dialed = Mutex(false)
        let connecting = Task {
            try await SSHPTYSession.connect(
                username: "fixture", savedHostKey: nil,
                prepareAuthentication: { .deviceKey(try await SSHIdentityKeyStore.authenticatedIdentity(context: context)) },
                dial: { dialed.withLock { $0 = true }; throw SSHConnectionError.connectionClosed },
                sink: { _ in }
            )
        }
        await context.started.first(where: { _ in true })
        connecting.cancel()
        context.approve() // adversarial late success from the system sheet
        await #expect(throws: CancellationError.self) { _ = try await connecting.value }
        #expect(context.invalidated.withLock { $0 })
        #expect(!context.loaded.withLock { $0 })
        #expect(!dialed.withLock { $0 })
    }

    @Test func missingEnclaveKeyRequiresExplicitReplacementButTransientErrorsPreserveSealedData() throws {
        for status in [errSecItemNotFound, errSecInteractionNotAllowed, errSecUserCanceled, errSecAuthFailed, errSecDecode] {
            let storage = MemorySSHIdentityStorage()
            let sealed = Data([1, 2, 3])
            try storage.save(sealed)
            let expected: SSHIdentityKeyStoreError = status == errSecItemNotFound ? .devicePasscodeChanged : .keychain(status)
            #expect(throws: expected) {
                let _: Data = try SSHIdentityKeyStore.restore(sealed: sealed, storage: storage) { _ in
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
            }
            if status == errSecItemNotFound {
                #expect(throws: SSHIdentityKeyStoreError.devicePasscodeChanged) { _ = try storage.load() }
                #expect(throws: SSHIdentityKeyStoreError.devicePasscodeChanged) { _ = try SSHIdentityKeyStore.loadOrCreate(storage: storage) }
                let replacement = try SSHIdentityKeyStore.loadOrCreate(storage: storage, createReplacement: true)
                #expect(replacement.publicKeyOpenSSH == (try SSHIdentityKeyStore.loadOrCreate(storage: storage)).publicKeyOpenSSH)
            } else {
                #expect(try storage.load() == sealed)
            }
            #expect(!expected.localizedDescription.contains("couldn’t be completed"))
        }
        #expect(SSHConnectionError(mapping: NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)))
            == .keyExchangeFailed(SSHIdentityKeyStoreError.authenticationExpired.localizedDescription))
        #expect(SSHIdentityKeyStoreError.devicePasscodeChanged.localizedDescription == "Device passcode changed — create a new key")
    }

    @Test func realKeychainPersistsReplacementState() throws {
        func query(_ account: String) -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: SharedConstants.keychainService,
                kSecAttrAccount as String: account,
            ]
        }
        let current = query("oppi.ssh.identity.presence.v2")
        let marker = query("oppi.ssh.identity.replacement-required")
        defer { for item in [current, marker] { SecItemDelete(item as CFDictionary) } }
        let storage = KeychainSSHIdentityStorage()
        try storage.save(Data([2, 3]))
        #expect(try storage.load() == Data([2, 3]))
        try storage.requireReplacement()
        #expect(SecItemCopyMatching(current as CFDictionary, nil) == errSecItemNotFound)
        #expect(throws: SSHIdentityKeyStoreError.devicePasscodeChanged) { _ = try KeychainSSHIdentityStorage().load() }
        _ = try SSHIdentityKeyStore.loadOrCreate(storage: storage, createReplacement: true)
        #expect(SecItemCopyMatching(marker as CFDictionary, nil) == errSecItemNotFound)
        #expect(try storage.load() != nil)
    }

    @Test func simulatorIdentityIsPersistentExportableAndExplicitlySoftwareBacked() throws {
        let storage = MemorySSHIdentityStorage()
        let first = try SSHIdentityKeyStore.loadOrCreate(storage: storage)
        let second = try SSHIdentityKeyStore.loadOrCreate(storage: storage)

        #expect(!first.isHardwareBacked)
        #expect(first.backingDescription.contains("not hardware-backed"))
        #expect(first.publicKeyOpenSSH == second.publicKeyOpenSSH)
        #expect(first.publicKeyOpenSSH.hasPrefix("ecdsa-sha2-nistp256 "))
        #expect(first.publicKeyOpenSSH.hasSuffix(" oppi-ios"))
    }

    @Test func bytesEOFExitStatusCloseAndCancelAreReportedAndCloseEverything() async throws {
        let fixture = try await SSHFixture.start()
        let collector = EventCollector()
        let session = try await fixture.connect(sink: collector.receive)
        defer { fixture.close() }

        try await fixture.send(Data("hello".utf8))
        fixture.finishTerminal(exitStatus: 7)
        try await collector.closed.futureResult.get()

        let events = collector.events
        #expect(events.contains(.data(Data("hello".utf8))))
        #expect(events.contains(.exitStatus(7)))
        #expect(events.contains(.eof))
        #expect(events.contains(.closed))

        await session.cancel()
        await session.cancel()
        try await fixture.clientClosed.futureResult.get()
        await #expect(throws: SSHConnectionError.notConnected) {
            try await session.send(Data([1]))
        }
    }
}

private func backpressurePattern(at offset: Int) -> UInt8 {
    UInt8(truncatingIfNeeded: offset ^ (offset >> 8) ^ (offset >> 16))
}

private final class MemorySSHIdentityStorage: SSHIdentitySealedStorage, @unchecked Sendable {
    private let sealed = Mutex<Data?>(nil)
    private let replacement = Mutex(false)

    func load() throws -> Data? {
        if replacement.withLock({ $0 }) { throw SSHIdentityKeyStoreError.devicePasscodeChanged }
        return sealed.withLock { $0 }
    }
    func save(_ data: Data) throws {
        sealed.withLock { $0 = data }
        replacement.withLock { $0 = false }
    }
    func requireReplacement() throws {
        replacement.withLock { $0 = true }
        sealed.withLock { $0 = nil }
    }
}

private final class ControlledPresenceContext: SSHKeyPresenceContext, Sendable {
    let evaluated = Mutex(false)
    let invalidated = Mutex(false)
    let loaded = Mutex(false)
    let started: AsyncStream<Void>
    private let start: AsyncStream<Void>.Continuation
    private let approval: AsyncStream<Void>
    private let completion: AsyncStream<Void>.Continuation

    init() {
        (started, start) = AsyncStream.makeStream()
        (approval, completion) = AsyncStream.makeStream()
    }
    func evaluate() async throws {
        start.yield(())
        // Intentionally ignore cancellation, as a late system success can race
        // invalidate(). The production owner must check cancellation itself.
        await withCheckedContinuation { continuation in
            Task.detached {
                await self.approval.first(where: { _ in true })
                self.evaluated.withLock { $0 = true }
                continuation.resume()
            }
        }
    }
    func identity() throws -> SSHIdentity {
        loaded.withLock { $0 = true }
        return SSHIdentity(privateKey: NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey()), isHardwareBacked: false)
    }
    func invalidate() { invalidated.withLock { $0 = true } }
    func approve() { completion.yield(()) }
}

@Suite("Install & Start over SSH", .serialized)
struct SSHInstallTransportTests {
    private static func data(_ text: String) -> Data { Data(text.utf8) }

    private static let installCommand = SSHInstallScript.command(editProfile: true)

    private static func request(_ fixture: SSHFixture) -> SSHPreflightClient.Request {
        .init(username: "fixture", password: "fixture-correct", savedHostKey: fixture.savedHostKey)
    }

    /// Progress lines cut mid-line and mid-key across channel-data messages.
    private static let splitProgress = [
        "Installing Oppi\noppi-install: step=node sta",
        "tus=begin detail=looking\noppi-install: step=node status=ok detail=v22.20.0\n",
        "oppi-install: step=oppi status=ok detail=installed oppi-server 0.53.0\noppi-install: step=service status=warn detail=stops at logout\n",
        "oppi-install: step=start status=ok detail=answers\noppi-install: do",
        "ne version=0.53.0 port=17749\n",
    ].map(data)

    private static let httpsStatus = #"{"ok":true,"data":{"status":{"paired":false,"server":{"port":17749,"transport":"https","tlsMode":"self-signed"}}}}"#
    private static let inviteJSON = #"{"name":"box","pairingToken":"pt","fingerprint":"sha256:abc","host":"box.local","port":17749,"scheme":"https","inviteURL":"oppi://connect?host=box.local"}"#

    /// The installer, then the fresh check, status, and pair scripts, each
    /// told apart by its whole stdin as on a real host, so each answers once
    /// our EOF arrives and its exit status is what `mint` checks.
    private static func machine(installer: FixtureExecReply) -> @Sendable (String, Data) -> FixtureExecReply {
        { command, stdin in
            if command == installCommand || command == SSHInstallScript.command(editProfile: false) {
                return installer
            }
            let script = String(decoding: stdin, as: UTF8.self)
            if script == SSHPreflightProbe.script {
                return FixtureExecReply(chunks: [data("""
                user=alex
                kernel=Linux
                release=6.8.0
                arch=x86_64
                node=/home/alex/.oppi/runtime/node/bin/node
                node_version=v22.20.0
                oppi=/home/alex/.oppi/bin/oppi
                oppi_status=\(httpsStatus)
                oppi_health=1
                end=1

                """)])
            }
            if script == SSHPairMint.statusScript {
                return FixtureExecReply(chunks: [data("oppi_status=\(httpsStatus)\nend=1\n")])
            }
            if script == SSHPairMint.pairScript {
                return FixtureExecReply(chunks: [data(inviteJSON + "\n")])
            }
            return FixtureExecReply(exitStatus: 127)
        }
    }

    @MainActor
    private final class ProgressLog {
        var states: [SSHInstallProgress] = []
    }

    @Test func streamedStdoutArrivesInOrderAndAnExitStatusAfterEOFIsKept() async throws {
        // The host answers on stdin larger than its 2 MiB receive window, so
        // our EOF cannot reach it first: its EOF comes before its exit status.
        let chunks = Self.splitProgress
        let fixture = try await SSHFixture.start(auth: .passwordOnly, maximumPacketSize: 32 * 1024) { _, _ in
            FixtureExecReply(chunks: chunks, stderr: Self.data("npm warn deprecated"), exitStatus: 0, answersOnFirstInput: true)
        }
        defer { fixture.close() }
        let connection = try await SSHConnection.open(
            username: "fixture", authentication: .password("fixture-correct"),
            savedHostKey: fixture.savedHostKey, socket: fixture.clientSocket
        )
        defer { connection.close() }
        let received = Mutex<[Data]>([])
        let script = Data(repeating: UInt8(ascii: "#"), count: 3 * 1024 * 1024)
        let result = try await connection.run(
            Self.installCommand, input: script, maximumOutputBytes: 1 << 20, timeout: .seconds(10)
        ) { chunk in received.withLock { $0.append(chunk) } }
        #expect(received.withLock { $0.reduce(Data(), +) } == chunks.reduce(Data(), +))
        // Streaming keeps nothing: stdout went to the callback, stderr was counted and dropped.
        #expect(result == SSHExecResult(output: Data(), errorOutput: Data(), exitStatus: 0))
    }

    @Test func installStreamsProgressThenChecksAgainAndMintsOnTheSameConnection() async throws {
        let fixture = try await SSHFixture.start(
            auth: .passwordOnly,
            execReply: Self.machine(installer: FixtureExecReply(chunks: Self.splitProgress, exitStatus: 0))
        )
        defer { fixture.close() }
        let log = ProgressLog()
        let outcome = try await SSHPreflightClient.install(
            Self.request(fixture), script: Self.data("#!/bin/sh\n"), editProfile: true, socket: fixture.clientSocket
        ) { log.states.append($0) }
        guard case .ready(let report, let invite) = outcome else {
            Issue.record("Expected an invite, got \(outcome)")
            return
        }
        #expect(report.nextStep == .pair)
        #expect(invite.inviteURL == "oppi://connect?host=box.local")
        let last = try #require(await log.states.last)
        #expect(last.state(of: .node) == .finished("v22.20.0"))
        #expect(last.state(of: .service) == .warning("stops at logout"))
        #expect(last.verdict(exitStatus: 0) == .success(.init(version: "0.53.0", port: 17749)))
        // One sign-in: installer, fresh check, status, pair.
        #expect(fixture.authKinds == ["password"])
        #expect(fixture.channelRequests == ["exec:\(Self.installCommand)"] + Array(repeating: "exec:\(SSHPreflightProbe.command)", count: 3))
    }

    /// The check asks the bundled installer, which changes nothing, what it
    /// would add to a shell profile, only when Install & Start is next.
    @Test func theCheckNamesTheProfileLineAnInstallWouldAdd() async throws {
        let installer = Self.data("#!/bin/sh\n# install.sh\n")
        let bareLinux = Self.data("user=alex\nkernel=Linux\nrelease=6.8.0\narch=x86_64\nend=1\n")
        let fixture = try await SSHFixture.start(auth: .passwordOnly) { command, stdin in
            if command == SSHInstallScript.planCommand, stdin == installer {
                return FixtureExecReply(chunks: [Self.data(
                    "oppi-install: plan profile=~/.profile\noppi-install: plan path=~/.local/bin\n"
                )])
            }
            if String(decoding: stdin, as: UTF8.self) == SSHPreflightProbe.script {
                return FixtureExecReply(chunks: [bareLinux])
            }
            return FixtureExecReply(exitStatus: 127)
        }
        defer { fixture.close() }
        let report = try await SSHPreflightClient.run(
            Self.request(fixture), socket: fixture.clientSocket, installer: installer
        )
        #expect(report.profileEdit == SSHProfileEdit(profile: "~/.profile", path: "~/.local/bin"))
        let row = try #require(report.checks.first { $0.title == "Shell Profile" })
        #expect(row.detail.contains("~/.local/bin to PATH in ~/.profile"))
        #expect(row.status == .installs)
        #expect(fixture.channelRequests == ["exec:\(SSHPreflightProbe.command)", "exec:\(SSHInstallScript.planCommand)"])

        // A computer whose Oppi answers needs no install, so the installer is not asked.
        let ready = try await SSHFixture.start(
            auth: .passwordOnly, execReply: Self.machine(installer: FixtureExecReply(exitStatus: 1))
        )
        defer { ready.close() }
        let paired = try await SSHPreflightClient.run(Self.request(ready), socket: ready.clientSocket, installer: installer)
        #expect(paired.profileEdit == nil)
        #expect(!paired.checks.contains { $0.title == "Shell Profile" })
        #expect(ready.channelRequests == ["exec:\(SSHPreflightProbe.command)"])
    }

    /// "Install Without It" is the terminal's `n`: the installer runs with `--no-profile`.
    @Test func installingWithoutTheProfileLineTellsTheInstaller() async throws {
        let fixture = try await SSHFixture.start(
            auth: .passwordOnly,
            execReply: Self.machine(installer: FixtureExecReply(chunks: Self.splitProgress, exitStatus: 0))
        )
        defer { fixture.close() }
        _ = try await SSHPreflightClient.install(
            Self.request(fixture), script: Self.data("#!/bin/sh\n"), editProfile: false, socket: fixture.clientSocket
        ) { _ in }
        #expect(fixture.channelRequests.first == "exec:/bin/sh -s -- --non-interactive --no-profile")
    }

    @Test func anErrorLineFailsTheInstallEvenWhenTheScriptExitsZero() async throws {
        let installer = FixtureExecReply(chunks: [
            Self.data("oppi-install: step=oppi status=begin detail=npm install\noppi-install: step=oppi status=fail detail=ETIMEDOUT\n"),
            Self.data("oppi-install: error code=npm detail=ETIMEDOUT registry.npmjs.org\n"),
        ], exitStatus: 0)
        let fixture = try await SSHFixture.start(auth: .passwordOnly, execReply: Self.machine(installer: installer))
        defer { fixture.close() }
        await #expect(throws: SSHPreflightFailure.installFailed(code: "npm", detail: "ETIMEDOUT registry.npmjs.org")) {
            _ = try await SSHPreflightClient.install(
                Self.request(fixture), script: Self.data("#!/bin/sh\n"), editProfile: true, socket: fixture.clientSocket
            ) { _ in }
        }
        // Nothing after the installer ran: no check, no invite.
        #expect(fixture.channelRequests == ["exec:\(Self.installCommand)"])
    }

    @Test func anInstallerThatStopsBeforeReadingAllOfStdinReportsItsOwnError() async throws {
        // `install.sh` can exit early (`busy`, `usage`, `server_too_old`)
        // while the app is still writing it. Here the script is larger than
        // the 2 MiB receive window and the host answers on its first bytes:
        // error line, EOF, exit status, close, with stdin still being sent.
        // The installer's error must show, not a dropped connection.
        let installer = FixtureExecReply(chunks: [
            Self.data("oppi-install: step=node status=begin detail=checking\n"),
            Self.data("oppi-install: error code=busy detail=another install holds ~/.oppi/install/.lock\n"),
        ], exitStatus: 1, answersOnFirstInput: true)
        let fixture = try await SSHFixture.start(
            auth: .passwordOnly, maximumPacketSize: 32 * 1024, execReply: Self.machine(installer: installer)
        )
        defer { fixture.close() }
        let script = Data(repeating: UInt8(ascii: "#"), count: 3 * 1024 * 1024)
        await #expect(throws: SSHPreflightFailure.installFailed(code: "busy", detail: "another install holds ~/.oppi/install/.lock")) {
            _ = try await SSHPreflightClient.install(
                Self.request(fixture), script: script, editProfile: true, socket: fixture.clientSocket
            ) { _ in }
        }
        #expect(fixture.channelRequests == ["exec:\(Self.installCommand)"])
    }

    @Test func losingTheConnectionMidInstallSaysSetupWasInterrupted() async throws {
        let installer = FixtureExecReply(
            chunks: [Self.data("oppi-install: step=node status=begin detail=downloading Node.js\n")],
            exitStatus: nil, staysOpen: true, answersOnFirstInput: true
        )
        let fixture = try await SSHFixture.start(auth: .passwordOnly, execReply: Self.machine(installer: installer))
        defer { fixture.close() }
        let (progress, reported) = AsyncStream.makeStream(of: Void.self)
        let installing = Task {
            try await SSHPreflightClient.install(
                Self.request(fixture), script: Self.data("#!/bin/sh\n"), editProfile: true, socket: fixture.clientSocket
            ) { _ in reported.yield() }
        }
        // Mid-install: the first step has started and the script is still running.
        for await _ in progress { break }
        fixture.dropConnection()
        // The screen shows "The connection closed before setup finished" with Try
        // Again, not "Setup ended before it finished", which means the script stopped.
        await #expect(throws: SSHPreflightFailure.installInterrupted) { _ = try await installing.value }
    }

    @Test func cancellingAnInstallClosesItsChannel() async throws {
        let fixture = try await SSHFixture.start(
            auth: .passwordOnly,
            execReply: Self.machine(installer: FixtureExecReply(hold: true))
        )
        defer { fixture.close() }
        let installing = Task {
            try await SSHPreflightClient.install(
                Self.request(fixture), script: Self.data("#!/bin/sh\n"), editProfile: true, socket: fixture.clientSocket
            ) { _ in }
        }
        try await fixture.execStarted.futureResult.get()
        let cancelled = ContinuousClock.now
        installing.cancel()
        await #expect(throws: CancellationError.self) { _ = try await installing.value }
        try await fixture.execClosed.futureResult.get()
        try await fixture.clientClosed.futureResult.get()
        #expect(ContinuousClock.now - cancelled < .seconds(5))
    }
}

/// What Oppi runs on a host to reach its Rex: only what the person opened there
/// may start Rex.
@Suite("Rex over SSH", .serialized)
@MainActor
struct RexOverSSHTests {
    /// A pane opened on the host runs the bridge that starts Rex (no autostart
    /// flag, so the host's `REX_AUTOSTART` decides); a list reading the same
    /// host asks with `--autostart=false` and reports Rex not running.
    @Test func aPaneStartsRexAndAListOnlyAsks() async throws {
        // Every bridge answers as `rex` does with no server and none started: exit 4.
        let fixture = try await SSHFixture.start(auth: .passwordOnly) { _, _ in
            FixtureExecReply(exitStatus: 4, answersOnFirstInput: true)
        }
        defer { fixture.close() }
        let connection = try await SSHConnection.open(
            username: "fixture", authentication: .password("fixture-correct"),
            savedHostKey: fixture.savedHostKey, socket: fixture.clientSocket
        )
        defer { connection.close() }

        await #expect(throws: RexClientError.notRunning) { _ = try await RexHostTransport.open(connection: connection) }
        #expect(fixture.channelRequests == ["exec:\(RexBridge.command)"])

        let monitor = RexMonitor(retryDelay: { _, _ in .seconds(30) })
        let reading = Task { await monitor.run(over: connection) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { monitor.absence == .notRunning })
        reading.cancel()
        await reading.value
        #expect(fixture.channelRequests == ["exec:\(RexBridge.command)", "exec:\(RexBridge.commandWithoutAutostart)"])
    }
}

private final class EventCollector: @unchecked Sendable {
    private let storage = Mutex<[SSHPTYEvent]>([])
    private let loop = MultiThreadedEventLoopGroup.singleton.next()
    lazy var closed = loop.makePromise(of: Void.self)

    var events: [SSHPTYEvent] { storage.withLock { $0 } }

    func receive(_ event: SSHPTYEvent) {
        storage.withLock { $0.append(event) }
        if event == .closed { closed.succeed(()) }
    }
}

private final class SSHFixture: @unchecked Sendable {
    enum Authentication: Equatable {
        case acceptPublicKey
        case rejectPublicKey
        case passwordOnly
    }

    struct Window: Equatable, Sendable {
        let columns: Int
        let rows: Int
        let pixelWidth: Int
        let pixelHeight: Int
    }

    let clientSocket: Int32
    let hostKey: NIOSSHPrivateKey
    let userKey: NIOSSHPrivateKey
    let state: State
    private let server: Channel

    var authRequests: Int { state.authRequests.withLock { $0 } }
    var authKinds: [String] { state.authKinds.withLock { $0 } }
    var channelRequests: [String] { state.channelRequests.withLock { $0 } }
    var lastWindow: Window? { state.lastWindow.withLock { $0 } }
    /// The size the client's `pty-req` asked for.
    var ptyWindow: Window? { state.ptyWindow.withLock { $0 } }
    var inputBytes: Int { state.inputBytes.withLock { $0 } }
    var windowChanged: EventLoopPromise<Void> { state.windowChanged }
    var inputReceived: EventLoopPromise<Void> { state.inputReceived }
    var clientClosed: EventLoopPromise<Void> { state.clientClosed }
    /// Completed when a held password request arrives (`holdAuthentication`).
    var authenticationHeld: EventLoopPromise<Void> { state.authenticationHeld }
    var savedHostKey: SSHHostKey { SSHHostKey(openSSH: String(openSSHPublicKey: hostKey.publicKey)) }

    /// Completed when a scripted exec request arrives (`execReply`).
    var execStarted: EventLoopPromise<Void> { state.execStarted }
    /// Completed when a scripted exec channel closes.
    var execClosed: EventLoopPromise<Void> { state.execClosed }

    static func start(
        auth: Authentication = .acceptPublicKey,
        rejectPTY: Bool = false,
        maximumPacketSize: Int = 128 * 1024,
        expectedInputBytes: Int = 0,
        failKeyExchange: Bool = false,
        closeAfterAuth: Bool = false,
        holdAuthentication: Bool = false,
        execReply: (@Sendable (_ command: String, _ stdin: Data) -> FixtureExecReply)? = nil
    ) async throws -> SSHFixture {
        var descriptors = [Int32](repeating: 0, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw POSIXError(.ENOTCONN)
        }

        let hostKey = NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey())
        let userKey = NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey())
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let state = State(
            loop: loop,
            acceptedKey: userKey.publicKey,
            auth: auth,
            rejectPTY: rejectPTY,
            expectedInputBytes: expectedInputBytes,
            closeAfterAuth: closeAfterAuth,
            holdAuthentication: holdAuthentication,
            execReply: execReply
        )
        do {
            let server = try await ClientBootstrap(group: loop)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        var configuration = SSHServerConfiguration(
                            hostKeys: [hostKey],
                            userAuthDelegate: FixtureAuthDelegate(state: state)
                        )
                        configuration.maximumPacketSize = maximumPacketSize
                        if failKeyExchange { configuration.transportProtectionSchemes = [] }
                        let ssh = NIOSSHHandler(
                            role: .server(configuration),
                            allocator: channel.allocator
                        ) { child, _ in
                            child.eventLoop.makeCompletedFuture {
                                state.terminal.withLock { $0 = child }
                                try child.pipeline.syncOperations.addHandler(FixtureTerminalHandler(state: state))
                            }
                        }
                        state.parent.withLock { $0 = channel }
                        try channel.pipeline.syncOperations.addHandlers(ssh, FixtureErrorHandler())
                    }
                }
                .withConnectedSocket(descriptors[0])
                .get()
            server.closeFuture.whenComplete { _ in
                state.clientClosed.succeed(())
                state.heldAuthentication.withLock { $0 }?.succeed(.failure)
            }
            return SSHFixture(
                clientSocket: descriptors[1],
                hostKey: hostKey,
                userKey: userKey,
                state: state,
                server: server
            )
        } catch {
            Darwin.close(descriptors[0])
            Darwin.close(descriptors[1])
            throw error
        }
    }

    private init(clientSocket: Int32, hostKey: NIOSSHPrivateKey, userKey: NIOSSHPrivateKey, state: State, server: Channel) {
        self.clientSocket = clientSocket
        self.hostKey = hostKey
        self.userKey = userKey
        self.state = state
        self.server = server
    }

    func clientConfiguration(savedHostKey: SSHHostKey?) -> SSHPTYConfiguration {
        SSHPTYConfiguration(
            username: "fixture-user",
            authentication: .deviceKey(SSHIdentity(privateKey: userKey, isHardwareBacked: false)),
            savedHostKey: savedHostKey
        )
    }

    func connect(flow: SSHPTYInboundFlow? = nil, command: String? = nil, sink: @escaping SSHPTYByteSink) async throws -> SSHPTYSession {
        var configuration = clientConfiguration(savedHostKey: savedHostKey)
        configuration.inboundFlow = flow
        configuration.command = command
        return try await SSHPTYSession.connect(
            configuration: configuration,
            socket: clientSocket,
            sink: sink
        )
    }

    /// Closes the server's end of the whole SSH connection, as when the
    /// network drops or the app is suspended.
    func dropConnection() {
        state.parent.withLock { $0 }?.close(promise: nil)
    }

    func send(_ bytes: Data) async throws {
        let terminal = try #require(state.terminal.withLock { $0 })
        var buffer = terminal.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await terminal.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer))).get()
    }

    func finishTerminal(exitStatus: Int, eofBeforeExitStatus: Bool = false) {
        guard let terminal = state.terminal.withLock({ $0 }) else { return }
        terminal.eventLoop.execute {
            let exit = SSHChannelRequestEvent.ExitStatus(exitStatus: exitStatus)
            if eofBeforeExitStatus {
                let eof = terminal.eventLoop.makePromise(of: Void.self)
                terminal.close(mode: .output, promise: eof)
                eof.futureResult.whenComplete { _ in
                    terminal.triggerUserOutboundEvent(exit, promise: nil)
                    terminal.close(promise: nil)
                }
            } else {
                terminal.triggerUserOutboundEvent(exit, promise: nil)
                let eof = terminal.eventLoop.makePromise(of: Void.self)
                terminal.close(mode: .output, promise: eof)
                eof.futureResult.whenComplete { _ in terminal.close(promise: nil) }
            }
        }
    }

    func close() {
        // Every fixture signal is a real promise so an unexpectedly skipped
        // branch is diagnosed by assertions rather than leaked by teardown.
        state.windowChanged.succeed(())
        state.inputReceived.succeed(())
        state.clientClosed.succeed(())
        state.authenticationHeld.succeed(())
        state.execStarted.succeed(())
        state.execClosed.succeed(())
        server.close(promise: nil)
    }

    final class State: @unchecked Sendable {
        let acceptedKey: NIOSSHPublicKey
        let auth: Authentication
        let rejectPTY: Bool
        let expectedInputBytes: Int
        let closeAfterAuth: Bool
        let holdAuthentication: Bool
        let execReply: (@Sendable (String, Data) -> FixtureExecReply)?
        /// Answered with `.failure` only when the connection closes.
        let heldAuthentication = Mutex<EventLoopPromise<NIOSSHUserAuthenticationOutcome>?>(nil)
        let parent = Mutex<Channel?>(nil)
        let authRequests = Mutex(0)
        let authKinds = Mutex<[String]>([])
        let channelRequests = Mutex<[String]>([])
        let lastWindow = Mutex<Window?>(nil)
        let ptyWindow = Mutex<Window?>(nil)
        let inputBytes = Mutex(0)
        let terminal = Mutex<Channel?>(nil)
        let windowChanged: EventLoopPromise<Void>
        let inputReceived: EventLoopPromise<Void>
        let clientClosed: EventLoopPromise<Void>
        let authenticationHeld: EventLoopPromise<Void>
        let execStarted: EventLoopPromise<Void>
        let execClosed: EventLoopPromise<Void>

        init(
            loop: EventLoop,
            acceptedKey: NIOSSHPublicKey,
            auth: Authentication,
            rejectPTY: Bool,
            expectedInputBytes: Int,
            closeAfterAuth: Bool,
            holdAuthentication: Bool,
            execReply: (@Sendable (String, Data) -> FixtureExecReply)?
        ) {
            self.closeAfterAuth = closeAfterAuth
            self.holdAuthentication = holdAuthentication
            self.execReply = execReply
            execStarted = loop.makePromise(of: Void.self)
            execClosed = loop.makePromise(of: Void.self)
            self.acceptedKey = acceptedKey
            self.auth = auth
            self.rejectPTY = rejectPTY
            self.expectedInputBytes = expectedInputBytes
            windowChanged = loop.makePromise(of: Void.self)
            inputReceived = loop.makePromise(of: Void.self)
            clientClosed = loop.makePromise(of: Void.self)
            authenticationHeld = loop.makePromise(of: Void.self)
        }
    }
}

private final class FixtureAuthDelegate: NIOSSHServerUserAuthenticationDelegate {
    private let state: SSHFixture.State

    init(state: SSHFixture.State) {
        self.state = state
    }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
        switch state.auth {
        case .passwordOnly: .password
        case .acceptPublicKey, .rejectPublicKey: .publicKey
        }
    }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        state.authRequests.withLock { $0 += 1 }
        switch request.request {
        case .publicKey(let key):
            state.authKinds.withLock { $0.append("publickey") }
            guard state.auth == .acceptPublicKey, key.publicKey == state.acceptedKey else {
                responsePromise.succeed(.failure)
                return
            }
            responsePromise.succeed(.success)
            if state.closeAfterAuth {
                // Registered after NIOSSH's own completion callback, so the
                // success reply is already flushed when the socket closes.
                responsePromise.futureResult.whenSuccess { [state] _ in
                    state.parent.withLock { $0 }?.close(promise: nil)
                }
            }
        case .password(let password):
            state.authKinds.withLock { $0.append("password") }
            if state.holdAuthentication {
                state.heldAuthentication.withLock { $0 = responsePromise }
                state.authenticationHeld.succeed(())
                return
            }
            responsePromise.succeed(state.auth == .passwordOnly && password.password == "fixture-correct" ? .success : .failure)
        case .none:
            state.authKinds.withLock { $0.append("none") }
            responsePromise.succeed(.failure)
        case .hostBased:
            state.authKinds.withLock { $0.append("hostbased") }
            responsePromise.succeed(.failure)
        }
    }
}

private final class FixtureTerminalHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let state: SSHFixture.State
    private var sawPTY = false
    private var countingStdin: Int?
    /// A scripted exec (`execReply`): its command and the stdin read so far.
    private var scripted: (command: String, stdin: Data)?
    /// The client's EOF reached this handler. NIOSSH hands it over with the
    /// stdin read alongside it, before `channelReadComplete`.
    private var stdinClosed = false
    private var answered = false

    init(state: SSHFixture.State) {
        self.state = state
    }

    /// Writes `reply`: each stdout chunk as its own channel-data message, then
    /// stderr, then EOF, and only after EOF the exit status, as OpenSSH may
    /// order them. NIOSSH refuses to send an EOF once the peer's EOF arrived
    /// ("Sent EOF out of sequence") and drops the channel without the exit
    /// status, so a reply after the client's EOF sends its exit status and
    /// closes without one.
    private func answer(_ reply: FixtureExecReply, on channel: Channel) {
        guard !reply.hold, !answered else { return }
        answered = true
        for chunk in reply.chunks {
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(channel.allocator.buffer(bytes: chunk))), promise: nil)
        }
        guard !reply.staysOpen else { return }
        if !reply.stderr.isEmpty {
            channel.writeAndFlush(SSHChannelData(type: .stdErr, data: .byteBuffer(channel.allocator.buffer(bytes: reply.stderr))), promise: nil)
        }
        guard !stdinClosed else {
            if let status = reply.exitStatus {
                channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: status), promise: nil)
            }
            channel.close(promise: nil)
            return
        }
        let eof = channel.eventLoop.makePromise(of: Void.self)
        channel.close(mode: .output, promise: eof)
        eof.futureResult.whenComplete { _ in
            if let status = reply.exitStatus {
                channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: status), promise: nil)
            }
            channel.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if scripted != nil { state.execClosed.succeed(()) }
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let pty as SSHChannelRequestEvent.PseudoTerminalRequest:
            state.channelRequests.withLock { $0.append("pty") }
            state.ptyWindow.withLock {
                $0 = .init(
                    columns: pty.terminalCharacterWidth,
                    rows: pty.terminalRowHeight,
                    pixelWidth: pty.terminalPixelWidth,
                    pixelHeight: pty.terminalPixelHeight
                )
            }
            if state.rejectPTY {
                context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
            } else {
                sawPTY = true
                context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            }
        case let env as SSHChannelRequestEvent.EnvironmentRequest:
            // Asked without a reply, as sshd treats an env it does not accept.
            state.channelRequests.withLock { $0.append("env:\(env.name)=\(env.value)") }
        case let exec as SSHChannelRequestEvent.ExecRequest:
            state.channelRequests.withLock { $0.append("exec:\(exec.command)") }
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            guard !sawPTY else { return } // a startup command behaves like a shell
            if state.execReply != nil {
                scripted = (exec.command, Data())
                try? context.channel.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                state.execStarted.succeed(())
                return
            }
            if exec.command == "count-stdin" {
                // Reads stdin to EOF, then reports how many bytes arrived.
                countingStdin = 0
                try? context.channel.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                return
            }
            // A one-shot side command: stdout, stderr, exit status, close.
            let channel = context.channel
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(channel.allocator.buffer(string: "ran \(exec.command)"))), promise: nil)
            channel.writeAndFlush(SSHChannelData(type: .stdErr, data: .byteBuffer(channel.allocator.buffer(string: "warn"))), promise: nil)
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 3), promise: nil)
            channel.close(promise: nil)
        case is SSHChannelRequestEvent.ShellRequest:
            state.channelRequests.withLock { $0.append("shell") }
            if sawPTY {
                context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            } else {
                context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
            }
        case ChannelEvent.inputClosed where scripted != nil:
            stdinClosed = true
            if let scripted, let reply = state.execReply?(scripted.command, scripted.stdin) {
                answer(reply, on: context.channel)
            }
        case ChannelEvent.inputClosed where countingStdin != nil:
            let channel = context.channel
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(channel.allocator.buffer(string: "\(countingStdin ?? 0)"))), promise: nil)
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 0), promise: nil)
            channel.close(promise: nil)
        case let resize as SSHChannelRequestEvent.WindowChangeRequest:
            state.channelRequests.withLock { $0.append("window-change") }
            state.lastWindow.withLock {
                $0 = .init(
                    columns: resize.terminalCharacterWidth,
                    rows: resize.terminalRowHeight,
                    pixelWidth: resize.terminalPixelWidth,
                    pixelHeight: resize.terminalPixelHeight
                )
            }
            state.windowChanged.succeed(())
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard message.type == .channel, case .byteBuffer(let buffer) = message.data else { return }
        if scripted != nil {
            buffer.withUnsafeReadableBytes { scripted?.stdin.append(contentsOf: $0) }
            return
        }
        if let counted = countingStdin {
            countingStdin = counted + buffer.readableBytes
            return
        }
        let total = state.inputBytes.withLock { count -> Int in
            count += buffer.readableBytes
            return count
        }
        if state.expectedInputBytes > 0, total >= state.expectedInputBytes {
            state.inputReceived.succeed(())
        }
    }

    /// A first-input reply waits for the end of the read, by which point
    /// `stdinClosed` reflects a client EOF that arrived with the stdin.
    func channelReadComplete(context: ChannelHandlerContext) {
        if let scripted, !scripted.stdin.isEmpty,
           let reply = state.execReply?(scripted.command, scripted.stdin), reply.answersOnFirstInput {
            answer(reply, on: context.channel)
        }
        context.fireChannelReadComplete()
    }
}

/// What the fixture's scripted exec writes back.
private struct FixtureExecReply: Sendable {
    /// Stdout, each element its own SSH channel-data message.
    var chunks: [Data] = []
    var stderr = Data()
    /// Sent after EOF; nil sends none.
    var exitStatus: Int? = 0
    /// Never answer: only the client closing the channel ends it.
    var hold = false
    /// Write the chunks and then nothing more: a command still running.
    var staysOpen = false
    /// Answer on the first stdin read instead of after the client's EOF. The
    /// EOF-then-exit-status order needs the client's EOF still unsent, which
    /// only stdin larger than the receive window guarantees.
    var answersOnFirstInput = false
}

private final class FixtureErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}
