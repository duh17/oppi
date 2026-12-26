import CryptoKit
import Foundation
import os
import Testing
import UIKit
@testable import Oppi

// A yes signed on this device, against a scripted server that keeps the rules of the real one (`phone/approvals.ts` of its
// plugin) and checks every signature itself: what is signed and when, what asks for a face, and what is shown or not.

/// The server's half: one request, one paired device, one key at most.
final class ApprovalServer: Sendable {
    static let device = "dev-1", server = "sha256:garden", person = "person-1", request = "req-1"

    struct State: Sendable {
        var print = "print-1"
        var headline = "Make: document \u{201C}Hay\u{201D}"
        var key: DevicePublicKey?
        var nonces: [String: String] = [:]
        var made = 0
        var approved = 0
        var calls: [String] = []
        /// More fields of the card, as JSON after a comma.
        var more = ""
        var person = ApprovalServer.person
        /// Answers instead, by "METHOD path".
        var instead: [String: (status: Int, json: String)] = [:]
        /// Runs before a call is answered.
        var before: (@Sendable (String, inout State) -> Void)?
        var expiresAt = (Date().timeIntervalSince1970 + 3600) * 1000
        var answersFor = ApprovalServer.request
        /// The chat the card names.
        var session: String? = "s1"
        /// Calls that are done, and whose answers get lost.
        var lost: Set<String> = []
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())
    let deviceKey: DevicePublicKey
    init(deviceKey: DevicePublicKey) { self.deviceKey = deviceKey }

    subscript<T>(_ path: KeyPath<State, T>) -> T { state.withLockUnchecked { $0[keyPath: path] } }
    func change(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }

    static func card(_ state: State) -> String {
        """
        "card":{"request":"\(state.answersFor)","version":1,"type":"garden.make","headline":"\(state.headline)",
        "source":{"who":"\u{201C}Barn work\u{201D}","place":"\u{201C}Barn\u{201D}",\(state.session.map { "\"session\":\"\($0)\"," } ?? "")"at":1764316800000},
        "facts":[{"label":"Name","value":"\u{201C}Hay\u{201D}"},{"label":"Where","value":"\u{201C}Barn\u{201D}, and everything inside it"},{"label":"Made by","value":"You: it counts as yours"}],
        "context":"**For** the winter.","verbatim":{"title":"What it starts with, written by the agent","text":"markdown:\\n| # Hay\\n| Forty bales."},
        "approve":"Make","expiresAt":\(state.expiresAt)\(state.more)},"print":"\(state.print)"
        """
    }

    func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let call = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
        let sent = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let body = (try? JSONSerialization.jsonObject(with: sent) as? [String: Any]) ?? [:]
        let text = { (name: String) in body[name] as? String ?? "" }
        let (status, json) = try state.withLockUnchecked { state -> (Int, String) in
            state.before?(call, &state)
            state.calls.append(call)
            if let instead = state.instead[call] { return instead }
            func nonce(_ purpose: String) -> String {
                state.made += 1
                state.nonces["n-\(state.made)"] = purpose
                return "n-\(state.made)"
            }
            func changed() -> (Int, String) { (409, #"{"error":"This request changed.",\#(Self.card(state))}"#) }
            switch call {
            case "GET /requests/\(Self.request)/approval":
                return (200, #"{\#(Self.card(state)),"approvalKey":\#(state.key.map { "\"\($0.thumbprint)\"" } ?? "null")}"#)
            case "POST /requests/\(Self.request)/approval/challenge":
                guard text("print") == state.print else { return changed() }
                guard state.key != nil else { return (403, #"{"error":"This phone has no key for approvals."}"#) }
                return (200, #"{"nonce":"\#(nonce(state.print))","person":"\#(state.person)","expiresAt":0}"#)
            case "POST /requests/\(Self.request)/approval":
                guard let print = state.nonces.removeValue(forKey: text("nonce")) else { return (410, #"{"error":"This took too long, or was used already. Try again."}"#) }
                let lines = ["oppi-request-approval-v1", "yes", Self.request, "1", print, Self.person, Self.device, Self.server, text("nonce")]
                guard try state.key?.verifies(text("signature"), lines) == true else { return (401, #"{"error":"The signature isn't right."}"#) }
                guard print == state.print else { return changed() }
                state.approved += 1
                return (200, #"{"ok":true}"#)
            case "POST /auth/approval-key/challenge":
                return (200, #"{"nonce":"\#(nonce("key"))","person":"\#(state.person)","expiresAt":0,"current":\#(state.key.map { "\"\($0.thumbprint)\"" } ?? "null")}"#)
            case "PUT /auth/approval-key":
                guard state.nonces.removeValue(forKey: text("nonce")) == "key", state.key == nil,
                      let fields = body["publicKey"], let key = try? JSONDecoder().decode(DevicePublicKey.self, from: JSONSerialization.data(withJSONObject: fields))
                else { return (403, #"{"error":"This phone has another key for approvals."}"#) }
                let lines = ["oppi-approval-key-v1", Self.device, Self.person, Self.server, key.thumbprint, "none", text("nonce")]
                guard key != deviceKey, try deviceKey.verifies(text("signature"), lines), try key.verifies(text("proof"), lines) else {
                    return (401, #"{"error":"The signature isn't right."}"#)
                }
                state.key = key
                return (200, #"{"ok":true,"approvalKey":"\#(key.thumbprint)"}"#)
            default:
                return (400, #"{"error":"This request is gone."}"#)
            }
        }
        if self[\.lost].contains(call) { throw URLError(.networkConnectionLost) }
        return try mockJSONResponse(status: status, json: json, for: request)
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return data
    }
}

private extension DevicePublicKey {
    /// As the server checks it: base64url, raw, over the lines joined by a line feed.
    func verifies(_ signature: String, _ lines: [String]) throws -> Bool {
        guard let x = Data(base64URLEncoded: x), let y = Data(base64URLEncoded: y), let raw = Data(base64URLEncoded: signature), raw.count == 64 else { return false }
        return try P256.Signing.PublicKey(x963Representation: Data([4]) + x + y)
            .isValidSignature(.init(rawRepresentation: raw), for: Data(lines.joined(separator: "\n").utf8))
    }
}

/// How often this device's owner was asked, and what they did.
@MainActor
final class ApprovalOwner {
    var answers: [DeviceOwnerAuthentication.Outcome]
    private(set) var reasons: [String] = []
    let keychain = MemoryKeychain()
    /// Runs while the system asks.
    var meanwhile: () -> Void = {}
    init(_ answers: [DeviceOwnerAuthentication.Outcome] = [.success]) { self.answers = answers }

    var key: ApprovalKeyStore {
        ApprovalKeyStore(keychain: keychain, hasPasscode: { true }, ask: { reason, _ in
            self.reasons.append(reason)
            self.meanwhile()
            return self.answers.isEmpty ? .cancelled : self.answers.removeFirst()
        })
    }
}

@MainActor
@Suite("Request approvals: a signed yes")
struct RequestApprovalSigningTests {
    private let deviceKey = InMemoryP256DeviceKey()

    private struct Setup {
        let server: ApprovalServer
        let scope: TestURLProtocol.RouteScope
        let approver: RequestApprover
        let owner: ApprovalOwner

        @MainActor func shown() async throws -> RequestApproval { try await approver.api.requestApproval(ApprovalServer.request) }
        /// The calls after the first look at the request.
        var calls: [String] { Array(server[\.calls].drop { $0.hasPrefix("GET") }) }
    }

    private func setUp(_ answers: [DeviceOwnerAuthentication.Outcome] = [.success], enrolled: Bool = false) async throws -> Setup {
        let server = ApprovalServer(deviceKey: deviceKey.publicKey)
        let scope = TestURLProtocol.routeScope { try server.answer($0) }
        let owner = ApprovalOwner(answers)
        if enrolled {
            owner.answers.insert(.success, at: 0)
            let name = try await owner.key.released(for: "", creating: true) { $0.publicKey }
            server.change { $0.key = name }
        }
        let key = deviceKey
        return Setup(server: server, scope: scope, approver: RequestApprover(
            api: makeTestURLProtocolClient(), device: ApprovalServer.device, server: ApprovalServer.server, deviceKey: { key }, key: owner.key
        ), owner: owner)
    }

    /// The bytes are the plugin's own lists of lines (`phone/approvals.ts`), joined as it joins them.
    @Test func theLinesAreTheServersByteForByte() async throws {
        let setup = try await setUp()
        defer { setup.scope.end() }
        let card = try await setup.shown().card
        let yes = "oppi-request-approval-v1\nyes\nreq-1\n1\nprint-1\nperson-1\ndev-1\nsha256:garden\nn-1"
        let first = "oppi-approval-key-v1\ndev-1\nperson-1\nsha256:garden\nthumb\nnone\nn-1"
        #expect(ApprovalLines.yes(to: card, print: "print-1", person: "person-1", device: "dev-1", server: "sha256:garden", nonce: "n-1") == Data(yes.utf8))
        #expect(ApprovalLines.firstKey("thumb", person: "person-1", device: "dev-1", server: "sha256:garden", nonce: "n-1") == Data(first.utf8))
        for wrong in ["", "n-1\nmore", "n-1\u{2028}more"] {
            #expect(ApprovalLines.yes(to: card, print: "print-1", person: "person-1", device: "dev-1", server: "sha256:garden", nonce: wrong) == nil)
            #expect(ApprovalLines.firstKey("thumb", person: wrong, device: "dev-1", server: "sha256:garden", nonce: "n-1") == nil)
        }
    }

    @Test func theFirstYesEnrolsAKeyAndApprovesWithOneFace() async throws {
        let setup = try await setUp([.success, .success])
        defer { setup.scope.end() }
        #expect(try setup.owner.key.thumbprint() == nil)
        let shown = try await setup.shown()
        #expect(await setup.approver.approve(shown) { true } == .approved)
        #expect(setup.server[\.approved] == 1 && setup.owner.reasons == [shown.card.headline])
        #expect(setup.calls == [
            "POST /auth/approval-key/challenge", "PUT /auth/approval-key", "POST /requests/req-1/approval/challenge", "POST /requests/req-1/approval",
        ])
        #expect(try setup.owner.key.thumbprint() == setup.server[\.key]?.thumbprint)
        #expect(setup.server[\.key] != deviceKey.publicKey)
        // The next one has a key, and asks for the face again.
        let next = try await setup.shown()
        #expect(next.approvalKey == setup.server[\.key]?.thumbprint)
        #expect(await setup.approver.approve(next) { true } == .approved)
        #expect(setup.server[\.approved] == 2 && setup.owner.reasons.count == 2)
        #expect(!setup.calls.dropFirst(4).contains { $0.contains("approval-key") })
    }

    @Test func aSecondDeviceHasAKeyOfItsOwn() async throws {
        let first = try await setUp()
        #expect(await first.approver.approve(try await first.shown()) { true } == .approved)
        first.scope.end()
        let second = try await setUp()
        defer { second.scope.end() }
        #expect(await second.approver.approve(try await second.shown()) { true } == .approved)
        #expect(first.server[\.key] != nil && first.server[\.key] != second.server[\.key])
    }

    @Test(arguments: [DeviceOwnerAuthentication.Outcome.cancelled, .failed, .unavailable])
    func withoutTheFaceNothingIsMadeOrSent(outcome: DeviceOwnerAuthentication.Outcome) async throws {
        for enrolled in [false, true] {
            let setup = try await setUp([outcome], enrolled: enrolled)
            defer { setup.scope.end() }
            let name = try setup.owner.key.thumbprint()
            let result = await setup.approver.approve(try await setup.shown()) { true }
            if case .refused = result { #expect(outcome != .cancelled) } else { #expect(outcome == .cancelled && result == .cancelled) }
            #expect(setup.server[\.approved] == 0 && !setup.calls.contains { $0.hasSuffix("/approval") || $0.hasPrefix("PUT") })
            #expect(try setup.owner.key.thumbprint() == name, "Neither made nor changed")
        }
    }

    @Test func aRequestThatChangedIsShownAnewAndNotApproved() async throws {
        for call in ["POST /requests/req-1/approval/challenge", "POST /requests/req-1/approval"] {
            let setup = try await setUp(enrolled: true)
            defer { setup.scope.end() }
            let shown = try await setup.shown()
            setup.server.change {
                $0.before = { now, state in
                    guard now == call else { return }
                    (state.print, state.headline) = ("print-2", "Make: document \u{201C}Straw\u{201D}")
                }
            }
            guard case .changed(let now) = await setup.approver.approve(shown, stands: { true }) else {
                Issue.record("not told that it changed at \(call)")
                continue
            }
            #expect(now.print == "print-2" && now.card.headline.contains("Straw") && now.approvalKey == shown.approvalKey)
            #expect(setup.server[\.approved] == 0)
            // A face is asked for only once the server took the print.
            #expect(setup.owner.reasons.count == (call.hasSuffix("challenge") ? 1 : 2))
        }
    }

    @Test func aChallengeThatIsTooOldApprovesNothingAndSaysSo() async throws {
        let setup = try await setUp(enrolled: true)
        defer { setup.scope.end() }
        let shown = try await setup.shown()
        setup.server.change { $0.before = { call, state in if call == "POST /requests/req-1/approval" { state.nonces = [:] } } }
        #expect(await setup.approver.approve(shown) { true } == .refused("This took too long, or was used already. Try again."))
        #expect(setup.server[\.approved] == 0)
    }

    @Test func aYesWhoseAnswerGotLostMayHaveCounted() async throws {
        let yes = "POST /requests/req-1/approval"
        for isLost in [true, false] {
            let setup = try await setUp(enrolled: true)
            defer { setup.scope.end() }
            let shown = try await setup.shown()
            setup.server.change { if isLost { $0.lost = [yes] } else { $0.instead[yes] = (502, "Bad Gateway") } }
            #expect(await setup.approver.approve(shown) { true } == .unknown)
        }
        let lost = try await setUp(enrolled: true)
        defer { lost.scope.end() }
        let shown = try await lost.shown()
        lost.server.change { $0.lost = [yes] }
        _ = await lost.approver.approve(shown) { true }
        #expect(lost.server[\.approved] == 1, "It was taken, though nobody heard")
        #expect(RequestApprover.unknownWords.contains("may have been approved"))
        // Before the yes left nothing can have counted.
        lost.server.change { $0.lost = [yes + "/challenge"] }
        guard case .refused = await lost.approver.approve(shown, stands: { true }) else { Issue.record("no refusal"); return }
        #expect(lost.server[\.approved] == 1)
    }

    /// A key that doesn't sign.
    private struct FailingKey: DeviceKey {
        let publicKey = InMemoryP256DeviceKey().publicKey
        let error: any Error
        func sign(_ data: Data) throws -> Data { throw error }
    }

    private nonisolated static func status(_ status: OSStatus) -> any Error { NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }

    @Test func aFaultThatMayPassNeverCostsTheKey() async throws {
        for (error, isGone) in [(Self.status(errSecInteractionNotAllowed), false), (Self.status(errSecItemNotFound), true), (CocoaError(.featureUnsupported) as any Error, false)] {
            for atRestore in [true, false] {
                let owner = ApprovalOwner([.success, .success])
                _ = try await owner.key.released(for: "", creating: true) { $0.publicKey }
                let before = try owner.keychain.load(account: "key.v1", requirePresence: false, authenticationContext: nil)
                var store = owner.key
                store.maker.restore = { _, _ in
                    if atRestore { throw error }
                    return FailingKey(error: error)
                }
                let made = try? await store.released(for: "", creating: true) { $0.publicKey }
                let after = try owner.keychain.load(account: "key.v1", requirePresence: false, authenticationContext: nil)
                #expect(before != nil && (made != nil) == isGone && (after != before) == isGone, "\(error) \(atRestore)")
            }
        }
    }

    @Test func aDeadKeyTheServerKnowsSaysHowToGetAnother() async throws {
        let setup = try await setUp(enrolled: true)
        defer { setup.scope.end() }
        let shown = try await setup.shown()
        let name = try #require(setup.server[\.key])
        struct Dead: DeviceKey {
            let publicKey: DevicePublicKey
            func sign(_ data: Data) throws -> Data { throw RequestApprovalSigningTests.status(errSecItemNotFound) }
        }
        var store = setup.owner.key
        store.maker.restore = { _, _ in Dead(publicKey: name) }
        let approver = RequestApprover(api: setup.approver.api, device: ApprovalServer.device, server: ApprovalServer.server, deviceKey: setup.approver.deviceKey, key: store)
        guard case .refused(let words) = await approver.approve(shown, stands: { true }) else { Issue.record("no refusal"); return }
        #expect(words.contains("remove this server from Oppi and pair again") && !words.contains("someone else") && !words.contains("Try again"))
    }

    @Test func aFaultIsToldInWords() async throws {
        let setup = try await setUp(enrolled: true)
        defer { setup.scope.end() }
        let shown = try await setup.shown()
        var approver = setup.approver
        // It signs the store's own trial, then no more.
        let kept = try await setup.owner.key.released(for: "", creating: true) { $0 }
        setup.owner.answers = [.success]
        final class Once: DeviceKey, @unchecked Sendable {
            let key: any DeviceKey
            var left = 1
            init(_ key: any DeviceKey) { self.key = key }
            var publicKey: DevicePublicKey { key.publicKey }
            func sign(_ data: Data) throws -> Data {
                left -= 1
                guard left >= 0 else { throw CryptoKitError.underlyingCoreCryptoError(error: -25293) }
                return try key.sign(data)
            }
        }
        var store = setup.owner.key
        store.maker.restore = { _, _ in Once(kept) }
        approver = RequestApprover(api: approver.api, device: approver.device, server: approver.server, deviceKey: approver.deviceKey, key: store)
        #expect(await approver.approve(shown) { true } == .refused(RequestApprover.words(for: ApprovalKeyStore.Failure.unavailable)))
        struct Odd: Error {}
        for error: any Error in [Odd(), CryptoKitError.incorrectParameterSize] {
            #expect(RequestApprover.words(for: error).hasPrefix("That didn\u{2019}t work. Nothing was approved."))
        }
        #expect(RequestApprover.words(for: RequestApprover.OtherKey()).contains("If you didn\u{2019}t set this up, someone else may have."))
    }

    @Test func anotherKeyAtTheServerIsNeverReplacedNorSignedFor() async throws {
        let setup = try await setUp([.success, .success])
        defer { setup.scope.end() }
        let unknown = try await setup.shown()
        setup.server.change { $0.key = InMemoryP256DeviceKey().publicKey }
        for shown in [unknown, try await setup.shown()] {
            #expect(await setup.approver.approve(shown) { true } == .refused(RequestApprover.words(for: RequestApprover.OtherKey())))
        }
        #expect(setup.owner.reasons.count == 1, "Known beforehand, it asks for no face")
        #expect(setup.server[\.approved] == 0 && !setup.calls.contains { $0.hasPrefix("PUT") || $0.hasSuffix("/approval") })
    }

    @Test func whatWentOutOfSightIsNotSigned() async throws {
        for enrolled in [false, true] {
            let setup = try await setUp(enrolled: enrolled)
            defer { setup.scope.end() }
            let shown = try await setup.shown()
            var isShown = true
            setup.owner.meanwhile = { isShown = false }
            #expect(await setup.approver.approve(shown) { isShown } == .cancelled)
            #expect(setup.server[\.approved] == 0 && !setup.calls.contains { $0.hasSuffix("/approval") || $0.hasPrefix("PUT") })
        }
    }

    @Test func aServerThatSlipsInALineGetsNoSignature() async throws {
        for enrolled in [false, true] {
            let setup = try await setUp(enrolled: enrolled)
            defer { setup.scope.end() }
            let shown = try await setup.shown()
            setup.server.change { $0.person = "person-1\\ndev-2" }
            guard case .refused = await setup.approver.approve(shown, stands: { true }) else { Issue.record("signed"); continue }
            #expect(!setup.calls.contains { $0.hasSuffix("/approval") || $0.hasPrefix("PUT") })
        }
    }

    @Test func anUnknownIdAndAnAnswerForAnotherRequestSaySo() async throws {
        let setup = try await setUp(enrolled: true)
        defer { setup.scope.end() }
        do {
            _ = try await setup.approver.api.requestApproval("nobodys")
            Issue.record("read")
        } catch { #expect(RequestApprover.words(for: error) == "This request is gone.") }
        let shown = try await setup.shown()
        setup.server.change { $0.answersFor = "req-2" }
        await #expect(throws: RequestApprovalForeign.self) { try await setup.approver.api.requestApproval(ApprovalServer.request) }
        // Nor does a "changed" bring in another one.
        setup.server.change { $0.print = "print-2" }
        #expect(await setup.approver.approve(shown) { true } == .refused(RequestApprover.words(for: RequestApprovalForeign())))
        #expect(setup.owner.reasons == [""] && setup.server[\.approved] == 0 && !setup.calls.contains { $0.hasSuffix("/approval") })
    }

    @Test func aCardThatSaysMoreThanTheAppDrawsIsNoticed() throws {
        func card(_ change: (inout [String: Any]) -> Void) throws -> RequestApproval.Card {
            var state = ApprovalServer.State()
            state.more = #","blocked":"Too long.""#
            var fields = try #require(JSONSerialization.jsonObject(with: Data("{\(ApprovalServer.card(state))}".utf8)) as? [String: Any])["card"] as? [String: Any] ?? [:]
            change(&fields)
            return try JSONDecoder().decode(RequestApproval.Card.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let plain = try card { _ in }
        #expect(!plain.saysMore && plain.blocked == "Too long." && plain.facts.map(\.label) == ["Name", "Where", "Made by"] && plain.source.session == "s1")
        #expect(try card { $0["cost"] = "9 dollars" }.saysMore)
        #expect(try card { $0["version"] = 2 }.saysMore)
        #expect(try card { $0["facts"] = [["label": "Name", "value": "Hay", "note": "Not hay"]] }.saysMore)
        #expect(try card { $0["source"] = ["who": "a", "place": "b", "at": 1, "for": "c"] }.saysMore)
        #expect(try card { $0["verbatim"] = ["title": "a", "text": "b", "cut": true] }.saysMore)
        #expect(throws: (any Error).self) { try card { $0["facts"] = nil } }
    }

    @Test func aLongTextIsAllThereInRowsOfABoundedSize() {
        let lines = (0..<900).map { $0 % 7 == 0 ? "" : "| line \($0)" }.joined(separator: "\n")
        for text in [lines, String(repeating: "word ", count: 4000), String(repeating: "x", count: 5000), "a", "\n", "a\n\n\nb\n"] {
            let pieces = RequestApprovalViewController.pieces(of: text)
            #expect(pieces.joined() == text)
            #expect(pieces.allSatisfy { $0.count <= 1600 && $0.count(where: \.isNewline) <= 30 })
        }
        #expect(RequestApprovalViewController.pieces(of: "").isEmpty)
    }
}
