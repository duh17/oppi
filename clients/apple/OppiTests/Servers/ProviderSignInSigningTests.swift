import CryptoKit
import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Providers on a server that has each sign-in signed for (`capabilities.providerSignIn`): what is signed and sent,
/// what the page offers and where, and what the sheet shows and forgets.
@Suite("Provider sign-in, signed for")
@MainActor
struct ProviderSignInSigningTests {
    private let serverId = "sha256:greenhouse"
    private static let garden = ProviderPlace(id: "p_garden", title: "Garden")
    private static let new = ProviderSignInTarget(place: garden, kind: "acme.providers.plum", thing: nil, address: nil)
    private static let again = ProviderSignInTarget(
        place: garden, kind: "acme.providers.pear", thing: "t_pear", address: "https://pear.example/v1"
    )

    // MARK: What is signed

    /// The lines are the server's own (`phone/provider-sign-in.ts` in `pi-extensions/oppi-roam`), one by one.
    @Test func theSignedLinesNameAllThatTheServerChecks() {
        #expect(Self.new.signedLines(method: .oauth, person: "p", device: "d", server: "s", nonce: "n") == [
            "oppi-provider-sign-in-v1", "add", "p", "d", "s", "p_garden", "acme.providers.plum", "none", "oauth", "none", "n",
        ])
        #expect(Self.again.signedLines(method: .apiKey, person: "p", device: "d", server: "s", nonce: "n") == [
            "oppi-provider-sign-in-v1", "again", "p", "d", "s", "p_garden", "acme.providers.pear", "t_pear", "api_key", "https://pear.example/v1", "n",
        ])
    }

    @Test func aValueThatCouldPassForTwoLinesIsNeverSigned() throws {
        let signer = DeviceSigner(deviceId: "dev-1", server: serverId, key: InMemoryP256DeviceKey())
        #expect(try !signer.sign(["purpose", "one"]).isEmpty)
        for lines in [["purpose", "one\ntwo"], ["purpose", ""], ["purpose", "a\u{0}"]] {
            #expect(throws: DeviceSignerError.self) { try signer.sign(lines) }
        }
    }

    private struct Asked: Sendable {
        var paths: [String] = []
        var bodies: [String] = []
        var isRight = false
    }

    @Test func aStartAsksForAChallengeAndAnswersItAndAKeyGoesOnceInAnAnswersBody() async throws {
        let key = InMemoryP256DeviceKey()
        let asked = OSAllocatedUnfairLock(initialState: Asked())
        let flow = #"{"flow":{"flowId":"pa_1","providerId":"pear","flowType":"oauth","launchMode":"phone_browser","status":"awaiting_prompt","prompt":{"id":"q-1","message":"Enter Pear key","secret":true},"createdAt":1,"updatedAt":2,"expiresAt":3}}"#
        let scope = TestURLProtocol.routeScope { request in
            let data = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
            asked.withLock {
                $0.paths.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
                $0.bodies.append(String(decoding: data, as: UTF8.self))
            }
            if request.url?.path == "/provider-auth/challenge" {
                return try mockJSONResponse(json: #"{"nonce":"n-1","person":"person-1","expiresAt":0}"#, for: request)
            }
            if request.url?.path == "/provider-auth/flows" {
                let signature = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["signature"] as? String ?? ""
                let lines = "oppi-provider-sign-in-v1\nagain\nperson-1\ndev-1\nsha256:greenhouse\np_garden\nacme.providers.pear\nt_pear\napi_key\nhttps://pear.example/v1\nn-1"
                let isRight = try Self.verifies(signature, of: Data(lines.utf8), by: key.publicKey)
                asked.withLock { $0.isRight = isRight }
            }
            return try mockJSONResponse(json: flow, for: request)
        }
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let started = try await api.startProviderAuthFlow(
            for: Self.again, method: .apiKey, as: DeviceSigner(deviceId: "dev-1", server: serverId, key: key)
        )
        #expect(asked.withLock { $0.isRight }, "the server checks the signature over its own lines")
        let attempt = ProviderAuthFlowAttempt(
            flow: started, client: api, serverId: serverId, serverName: "Greenhouse", providerName: "Pear", target: Self.again
        )
        await attempt.submitPromptResponse("sk-made-up-1", for: try #require(attempt.question))
        let sent = asked.withLock { $0 }
        #expect(sent.paths == ["POST /provider-auth/challenge", "POST /provider-auth/flows", "POST /provider-auth/flows/pa_1/prompt-response"])
        #expect(sent.bodies.filter { $0.contains("sk-made-up-1") }.count == 1)
        #expect(sent.bodies.last?.contains(#""prompt":"q-1""#) == true, "the answer names its question")
        #expect(attempt.input.isEmpty)
    }

    // MARK: The page

    private func provider(_ id: String, _ name: String, authenticated: Bool, signIn: ProviderSignInTarget?, needsSignIn: Bool? = nil, oauth: Bool = false, note: String? = nil) -> ProviderAuthProviderStatus {
        ProviderAuthProviderStatus(
            id: id, name: name, supportsApiKey: signIn != nil,
            oauth: oauth ? .init(
                flowType: .oauth, supportsServerBrowserLaunch: false, supportsPhoneBrowserLaunch: true,
                supportsManualCodeInput: true, mayPromptForInput: true
            ) : nil,
            authenticated: authenticated,
            credentialType: authenticated ? .apiKey : nil, expiresAt: nil, maskedKey: nil, signIn: signIn,
            needsSignIn: needsSignIn, signInNote: note
        )
    }

    /// The page of a server that says `signs`, or takes sign-ins by access alone (`access`), with what it was asked for.
    private func page(
        placeId: String? = nil, signs: Bool = true, access: Bool = false, adding: Bool = true,
        providers: [ProviderAuthProviderStatus]? = nil, flows: OSAllocatedUnfairLock<Int> = .init(initialState: 0),
        _ check: @MainActor (ModelProvidersViewController, @escaping @MainActor () -> [String]) async throws -> Void
    ) async throws {
        let status = ProviderAuthStatusResponse(
            providers: providers ?? [
                provider("pear", "Pear", authenticated: true, signIn: Self.again),
                provider("fig", "Fig", authenticated: true, signIn: Self.again, needsSignIn: true),
                provider("quince", "Quince", authenticated: true, signIn: nil),
            ],
            adding: adding ? ProviderAdding(place: Self.garden, providers: [
                provider("pear", "Pear", authenticated: false, signIn: Self.new),
                provider("plum", "Plum", authenticated: false, signIn: Self.new),
            ]) : nil
        )
        let queries = OSAllocatedUnfairLock(initialState: [String]())
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            switch request.url?.path {
            case "/provider-auth/status":
                queries.withLock { $0.append(request.url?.query ?? "") }
                return try mockJSONResponse(encoding: status, for: request)
            case "/provider-auth/flows", "/provider-auth/flows/pa_1":
                flows.withLock { $0 += 1 }
                return try mockJSONResponse(json: #"{"flow":{"flowId":"pa_1","providerId":"fig","flowType":"oauth","launchMode":"phone_browser","status":"awaiting_external","createdAt":1,"updatedAt":2,"expiresAt":3}}"#, for: request)
            case "/server/provider-quotas": return try mockJSONResponse(json: #"{"providers":[],"fetchedAt":0}"#, for: request)
            default: return nil
            }
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test"))
        let connection = try #require(root.coordinator.connection(for: serverId))
        // As a server that has them signed for says it: its switch is off, for an app from before.
        connection.serverCapabilities?.features = ["providerAuth": access]
        connection.serverCapabilities?.providerSignIn = signs ? .init(version: 1) : nil
        let page = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: serverId, placeId: placeId), root: root)
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return page.shownItems.contains(.addProvider) || page.shownItems.contains(.signInOff)
        })
        try await check(page) { queries.withLock { $0 } }
    }

    @Test func thePageOffersWhatTheServerSaysAndNoSignOut() async throws {
        try await page { page, queries in
            #expect(page.shownItems.contains(.addProvider) && !page.shownItems.contains(.signInOff))
            let menu = try #require(Self.button("server.modelProviders.pear.manage", in: page.view)?.menu)
            #expect(menu.children.map(\.title) == ["Replace API Key"], "signing out isn't offered there")
            #expect(Self.button("server.modelProviders.fig.connect", in: page.view)?.configuration?.title == "Replace API Key")
            #expect(Self.labels(in: page.view).contains("Sign in again to use it"))
            for control in ["manage", "connect"] {
                #expect(Self.button("server.modelProviders.quince.\(control)", in: page.view) == nil, "nothing for one this person can't change")
            }
            #expect(queries().last == "endpoints=1&signIn=1")
            #expect(page.navigationItem.subtitle == nil)

            page.presentAddProvider()
            var sheet: ModelProviderAddViewController?
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                sheet = (page.presentedViewController as? UINavigationController)?.topViewController as? ModelProviderAddViewController
                sheet?.view.layoutIfNeeded()
                return sheet.map { Self.labels(in: $0.view).contains("Plum") } ?? false
            })
            let add = try #require(sheet)
            // One of a sort that is there already can be added too, and where it goes stands above all.
            #expect(add.sections().map(\.items) == [[.place], [.provider("pear"), .provider("plum")]])
            #expect(Self.labels(in: add.view).contains("Garden"))
            #expect(add.sections().first?.footer == "Sessions in Garden, and in the projects inside it, can use it.")
        }
    }

    @Test func aProjectsPageAsksForItsPlaceAndNamesIt() async throws {
        try await page(placeId: "p garden") { page, queries in
            #expect(queries().last == "endpoints=1&signIn=1&place=p%20garden")
            #expect(page.navigationItem.subtitle == "Garden")
            #expect(Self.labels(in: page.view).contains("Garden"), "each provider says where it is")
        }
    }

    @Test(arguments: [(true, false), (false, true)])
    func withoutAWayToAddTheresNoButton(signs: Bool, adding: Bool) async throws {
        try await page(signs: signs, adding: adding) { page, _ in
            #expect(!page.shownItems.contains(.addProvider) && page.shownItems.contains(.signInOff))
            #expect((Self.button("server.modelProviders.pear.manage", in: page.view) != nil) == signs)
        }
    }

    @Test(arguments: [true, false])
    func theFirstStepIsOfferedOnlyBesideItsButton(adding: Bool) async throws {
        try await page(adding: adding, providers: []) { page, _ in
            #expect(page.shownItems.contains(.onboarding) == adding)
            #expect(page.shownItems.contains(.addProvider) == adding)
        }
    }

    /// The server takes the way to sign in to it away, and says where there is one.
    @Test func aProviderToSignInToElsewhereSaysSo() async throws {
        let note = "Sign in to it on the computer."
        try await page(providers: [
            provider("pear", "Pear", authenticated: true, signIn: nil, note: note),
            provider("fig", "Fig", authenticated: true, signIn: nil, needsSignIn: true, note: note),
        ]) { page, _ in
            for id in ["pear", "fig"] {
                let row = try #require(page.indexPath(for: .provider(id)).flatMap(page.collectionView.cellForItem(at:)))
                #expect(Self.labels(in: row).contains { $0.hasSuffix(note) }, "\(Self.labels(in: row))")
                #expect(Self.button("server.modelProviders.\(id).manage", in: row) == nil)
                #expect(Self.button("server.modelProviders.\(id).connect", in: row) == nil)
            }
        }
    }

    /// The provider's address changes while its row says the same: the open row's menu must not sign for the old one.
    @Test func theMenuOfARowIsForTheAddressItHasNow() throws {
        func row(_ signIn: ProviderSignInTarget, _ act: @escaping @MainActor () -> Void) -> ProviderRowConfiguration {
            ProviderRowConfiguration(
                provider: provider("pear", "Pear", authenticated: true, signIn: signIn), usage: nil,
                action: .menu(UIMenu(children: [UIAction(title: "Replace API Key") { _ in act() }])),
                themeID: ThemeRuntimeState.currentThemeID(), now: Date(), hostLabel: "Greenhouse", inHostSection: false
            )
        }
        var signed: [String] = []
        let view = row(Self.again) { signed.append("old") }.makeContentView()
        func button() throws -> UIButton { try #require(Self.button("server.modelProviders.pear.manage", in: view)) }
        let first = try #require(button().menu)
        view.configuration = row(Self.again) { signed.append("same") }
        #expect(try button().menu === first, "a usage refresh leaves an open menu alone")
        view.configuration = row(.init(place: Self.garden, kind: Self.again.kind, thing: Self.again.thing, address: "https://plum.example/v1")) {
            signed.append("new")
        }
        try #require(button().menu?.children.first as? UIAction).performWithSender(nil, target: nil)
        #expect(signed == ["new"])
    }

    // MARK: A locked project

    @Test func aLockedProjectsPageIsItsCoverWithoutSheetsLoadsOrStarts() async throws {
        let locks = ScopedLockService.shared
        let project = ScopedLockTarget.workspace(serverId: serverId, workspaceId: Self.garden.id)
        defer { locks.forgetServer(serverId) }
        let flows = OSAllocatedUnfairLock(initialState: 0)
        try await page(placeId: Self.garden.id, signs: false, access: true, providers: [
            provider("pear", "Pear", authenticated: true, signIn: Self.again),
            provider("fig", "Fig", authenticated: true, signIn: nil, needsSignIn: true, oauth: true),
        ], flows: flows) { page, queries in
            @MainActor func top<Screen>(_: Screen.Type) -> Screen? {
                (page.presentedViewController as? UINavigationController)?.topViewController as? Screen
            }
            @MainActor func isCovered() -> Bool { page.children.contains { $0 is ScopedLockCoverViewController } }
            @MainActor func isCoverAlone() -> Bool {
                page.view.layoutIfNeeded()
                return page.presentedViewController == nil && page.shownItems.isEmpty && isCovered()
            }
            let signIn = try #require(Self.button("server.modelProviders.fig.connect", in: page.view))
            signIn.sendActions(for: .primaryActionTriggered)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { top(ProviderSignInViewController.self) != nil })

            // The unlock ends: neither the sheet nor a row is left, and nothing of the server's is asked.
            locks.lock(project.scope)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { isCoverAlone() })
            let asked = queries().count, polled = flows.withLock { $0 }
            page.setNeedsLoad()
            page.presentAddProvider()
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            #expect(await waitForMainActorConditionToStayTrue(for: .seconds(2)) {
                isCoverAlone() && queries().count == asked && flows.withLock { $0 } == polled
            })

            // Unlocked, the page loads again and the sign-in that was started is in reach.
            locks.noteCreated(project)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                !isCovered() && page.shownItems.contains(.provider("pear")) && page.shownItems.contains(.signInAttempt)
            })
            #expect(queries().count > asked)

            page.presentAddProvider()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { top(ModelProviderAddViewController.self) != nil })
            locks.forgetServer(serverId)
            locks.lock(project.scope)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { isCoverAlone() })
        }
    }

    // MARK: The sheet

    private func flow(_ status: ProviderAuthFlowSnapshot.Status, _ prompt: ProviderAuthFlowSnapshot.Prompt?) -> ProviderAuthFlowSnapshot {
        ProviderAuthFlowSnapshot(
            flowId: "pa_1", providerId: "pear", flowType: .oauth, launchMode: .phoneBrowser, status: status, auth: nil,
            prompt: prompt, lastProgress: nil, error: nil, createdAt: 0, updatedAt: 1, expiresAt: 600_000
        )
    }

    @Test func aKeyIsMaskedAndForgottenWithTheSheetAndThePlaceAndAddressShow() async throws {
        let api = makeTestURLProtocolClient()
        let attempt = ProviderAuthFlowAttempt(
            flow: flow(.awaitingPrompt, .init(message: "Enter Pear key", placeholder: nil, allowEmpty: nil, options: nil, id: "q-1", secret: true)),
            client: api, serverId: serverId, serverName: "Greenhouse", providerName: "Pear", title: "Replace API Key", target: Self.again
        )
        let sheet = ProviderSignInViewController(attempt: attempt, root: makeTestAppRoot(), visibleServerId: { self.serverId }, onDone: {}, onCancel: {})
        let window = makeSceneWindow()
        window.rootViewController = UINavigationController(rootViewController: sheet)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        var field: UITextField?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            field = Self.views(in: sheet.view).lazy.compactMap { $0 as? UITextField }.first
            return field != nil
        })
        #expect(field?.isSecureTextEntry == true)
        // Masked by itself, and none of the types iOS offers to save.
        #expect(![nil, .password, .newPassword, .username].contains(field?.textContentType))
        #expect(sheet.title == "Replace API Key")
        #expect(sheet.sections().first?.items == [.value("Provider"), .value("Place"), .value("Address"), .value("Status")])
        let labels = Self.labels(in: sheet.view)
        #expect(labels.contains("Garden") && labels.contains("https://pear.example/v1"), "\(labels)")
        let prompt = try #require(sheet.sections().first { $0.id == .prompt })
        #expect(prompt.header == "Enter Pear key")
        #expect(prompt.footer?.contains("Greenhouse") == true)
        attempt.input = "sk-made-up-2"
        #expect(attempt.sheetDismissed(), "the sign-in goes on")
        #expect(attempt.input.isEmpty)
    }

    @Test func thePasteStepSaysWhatToPaste() {
        let words = "After signing in, your browser shows a page that can't load (localhost:1). Copy that page's address and paste it here."
        func header(_ prompt: ProviderAuthFlowSnapshot.Prompt?) -> String? {
            let attempt = ProviderAuthFlowAttempt(
                flow: flow(.awaitingManualCode, prompt), client: makeTestURLProtocolClient(), serverId: serverId, serverName: "Greenhouse", providerName: "Pear"
            )
            let sheet = ProviderSignInViewController(attempt: attempt, root: makeTestAppRoot(), visibleServerId: { nil }, onDone: {}, onCancel: {})
            #expect(sheet.sections().first?.items.contains(.value("Place")) == false, "a server without places names none")
            return sheet.sections().first { $0.id == .manualCode }?.header
        }
        #expect(header(.init(message: words, placeholder: nil, allowEmpty: nil, options: nil, id: "q")) == words)
        #expect(header(nil) == "Authorization Code")
    }

    // MARK: Helpers

    private static func views(in view: UIView) -> [UIView] {
        view.isHidden || view.alpha == 0 ? [] : [view] + view.subviews.flatMap(views)
    }

    private static func labels(in root: UIView) -> [String] {
        views(in: root).compactMap { ($0 as? UILabel)?.text ?? ($0 as? UITextView)?.text }
    }

    private static func button(_ id: String, in root: UIView) -> UIButton? {
        views(in: root).first { $0.accessibilityIdentifier == id } as? UIButton
    }

    nonisolated private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return data
    }

    /// Whether `signature` (base64url, raw) is by `key` over `data`, as the server checks it.
    nonisolated private static func verifies(_ signature: String, of data: Data, by key: DevicePublicKey) throws -> Bool {
        guard let x = Data(base64URLEncoded: key.x), let y = Data(base64URLEncoded: key.y),
              let raw = Data(base64URLEncoded: signature), raw.count == 64 else { return false }
        return try P256.Signing.PublicKey(x963Representation: Data([4]) + x + y)
            .isValidSignature(P256.Signing.ECDSASignature(rawRepresentation: raw), for: data)
    }
}
