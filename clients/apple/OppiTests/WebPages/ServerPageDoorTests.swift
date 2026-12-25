import CryptoKit
import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// What a server's page may say and what opens it, without a web view.
@Suite("Server page: its words and its door")
@MainActor
struct ServerPageDoorTests {
    // MARK: Door

    /// The bytes are the server plugin's own (`pageLines` in `phone/pages.ts`, joined as it joins them).
    @Test func theSignedLinesAreTheServersByteForByte() throws {
        let servers = try #require(Data(base64Encoded:
            "b3BwaS13ZWItcGFnZS12MQpwZXJzb24tMQpkZXYtMQpzaGEyNTY6d2ViLXBhZ2UKL2F0L3cvcC90L2JvYXJkP2FwcD1vcHBpLm1vYmlsZS50aGluZwpuLTE="))
        let path = "/at/w/p/t/board?app=oppi.mobile.thing"
        #expect(WebPageSigner.lines(person: "person-1", device: "dev-1", server: "sha256:web-page", path: path, nonce: "n-1") == servers)
        // A server that slips in a line of its own gets nothing signed.
        #expect(WebPageSigner.lines(person: "person-1\ndev-2", device: "dev-1", server: "sha256:web-page", path: path, nonce: "n-1") == nil)
        #expect(WebPageSigner.lines(person: "person-1", device: "dev-1", server: "sha256:web-page", path: path, nonce: "") == nil)
    }

    private struct Answered: Sendable {
        var challenges = 0
        var opens: [String] = []
        var isFailing = false
    }

    /// `refusals`: how many signatures the server refuses first.
    private func open(refusals: Int) async -> (result: Result<String, any Error>, answered: Answered) {
        let key = InMemoryP256DeviceKey()
        let state = OSAllocatedUnfairLock(initialState: Answered())
        let scope = TestURLProtocol.routeScope { request in
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()) as? [String: String]
            if request.url?.path == "/web-pages/challenge" {
                let count = state.withLock { state in
                    state.challenges += 1
                    return state.challenges
                }
                return try mockJSONResponse(json: #"{"nonce":"n-\#(count)","person":"person-1","expiresAt":0}"#, for: request)
            }
            let nonce = body?["nonce"] ?? ""
            let opens = state.withLock { state in
                state.opens.append(nonce)
                return state.opens.count
            }
            let lines = "oppi-web-page-v1\nperson-1\ndev-1\nsha256:garden\n/at/w/p/t/board?app=a\n\(nonce)"
            let isRight = try key.publicKey.verifies(body?["signature"] ?? "", of: Data(lines.utf8))
            guard isRight, opens > refusals else {
                return try mockJSONResponse(status: 401, json: #"{"error":"The signature isn't right."}"#, for: request)
            }
            return try mockJSONResponse(json: ##"{"url":"/web-pages/sign-in#code"}"##, for: request)
        }
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        api.setResponseFailureObserver { _ in state.withLock { $0.isFailing = true } }
        do {
            let link = try await api.openWebPage("/at/w/p/t/board?app=a", as: WebPageSigner(deviceId: "dev-1", server: "sha256:garden", key: key))
            return (.success(link), state.withLock { $0 })
        } catch {
            // The observer hears of a failure a moment later.
            try? await Task.sleep(for: .milliseconds(300))
            return (.failure(error), state.withLock { $0 })
        }
    }

    @Test func aRefusedSignatureIsMadeOnceMoreWithANewChallengeAndThenItSaysSo() async throws {
        let (first, asked) = await open(refusals: 0)
        #expect(try first.get() == "/web-pages/sign-in#code")
        #expect(asked.challenges == 1)

        let (second, again) = await open(refusals: 1)
        #expect(try second.get() == "/web-pages/sign-in#code")
        #expect(again.opens == ["n-1", "n-2"])

        let (third, given) = await open(refusals: 9)
        #expect(throws: WebPageRefused.self) { try third.get() }
        #expect(given.opens == ["n-1", "n-2"])
        // A 401 elsewhere means that this device's access is gone, which ends the connection.
        #expect(!given.isFailing)
        #expect(WebPageViewController.words(for: WebPageRefused()).contains("signature"))
    }

    @Test func onlyTheOneFormOfAnAddressIsAPage() throws {
        let address = try #require(ServerPageAddress("/at/w/p-1/t/board?app=oppi.mobile.thing"))
        #expect(address.at("deep").path == "/at/w/p-1/t/deep?app=oppi.mobile.thing")
        #expect(address.isSamePlace(as: address.at("deep")))
        for other in ["/at/w/p-2/t/board?app=oppi.mobile.thing", "/at/w/p-1/t/board?app=another"] {
            #expect(!address.isSamePlace(as: try #require(ServerPageAddress(other))))
        }
        for wrong in [
            "", "/", "/w/p-1/t/board?app=a", "/at/w/p-1/t/board", "/at/w/p-1/t/board?app=a&view=b", "/at/w/p-1/t/board?app=a#x", "/at/w/../t/board?app=a",
            "/at/w/p-1/t/bo%61rd?app=a", "/at/w/p-1/t/board?app=a\nx", "https://outside.example/at/w/p-1/t/board?app=a", "/at/w/p-1/t/" + String(repeating: "a", count: 65) + "?app=a",
        ] {
            #expect(ServerPageAddress(wrong) == nil, "\(wrong.prefix(60))")
        }
        let item = try JSONDecoder().decode(PlaceItemPage.self, from: Data(#"{"title":"T","show":"dressed","path":"/settings"}"#.utf8))
        #expect(item.step == .elsewhere(message: nil))
    }

    // MARK: Words

    private func page(_ fields: [String: Any]) -> WebPageSaid? {
        let whole: [String: Any] = ["kind": "oppi.page", "version": 1, "title": "Board", "thing": "board", "menu": [Any](), "main": NSNull()]
        guard case .page(let said)? = WebPageBridge.read(whole.merging(fields) { _, given in given }) else { return nil }
        return said
    }

    @Test func whatThePageSaysIsCutToItsBoundsAndNothingHiddenGetsIntoTheBar() throws {
        #expect(page([:])?.title == "Board")
        #expect(page(["title": "Bo\u{0}ard\n\u{202E}x"])?.title == "Bo ard  x")
        #expect(page(["title": String(repeating: "a", count: 100_000)])?.title.count == WebPageSaid.longestTitle)
        #expect(page(["title": "", "thing": ""])?.thing.isEmpty == true)
        // Not a message of this kind at all.
        for wrong: [String: Any] in [["version": 2], ["title": 1], ["thing": "../a"], ["thing": String(repeating: "a", count: 65)], ["menu": "all"]] {
            #expect(page(wrong) == nil, "\(wrong)")
        }
        // More than this app knows is no fault.
        #expect(page(["mood": "good"]) != nil)

        let rows: [Any] = [
            ["id": "a", "title": "Pen", "on": true], ["id": "b", "title": "Clear…", "destructive": true, "symbol": "trash"],
            ["id": "a", "title": "Twice"], ["id": "c", "title": "\n"], ["id": "d\n", "title": "Line"], ["title": "No id"], "text",
        ]
        #expect(page(["menu": rows])?.menu == [
            .init(id: "a", title: "Pen", isOn: true), .init(id: "b", title: "Clear…", symbol: "trash", isDestructive: true),
        ])
        #expect(page(["menu": (0..<5000).map { ["id": "\($0)", "title": "Row"] }])?.menu.count == WebPageSaid.mostCommands)
        #expect(page(["main": ["title": "Share"]])?.main == "Share")
        #expect(page(["main": ["title": " "]])?.main == nil)
    }
}

extension ServerPageDoorTests {
    nonisolated static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return data
    }
}

extension DevicePublicKey {
    /// Whether `signature` (base64url, raw) is this key's over `data`, as a server checks it.
    func verifies(_ signature: String, of data: Data) throws -> Bool {
        guard let x = Data(base64URLEncoded: x), let y = Data(base64URLEncoded: y), let raw = Data(base64URLEncoded: signature), raw.count == 64 else { return false }
        return try P256.Signing.PublicKey(x963Representation: Data([4]) + x + y)
            .isValidSignature(P256.Signing.ECDSASignature(rawRepresentation: raw), for: data)
    }
}
