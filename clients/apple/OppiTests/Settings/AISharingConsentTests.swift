import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The one gating decision every send path asks before content leaves the device for a
/// model provider or voice backend (App Review 5.1.2(i)).
@Suite("AI sharing consent")
struct AISharingConsentTests {
    private let defaults: UserDefaults
    private let consent: AISharingConsent
    private let anthropic = AISharingConsent.Recipient.modelProvider("anthropic")

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "AISharingConsentTests.\(UUID().uuidString)"))
        consent = AISharingConsent(defaults: defaults)
    }

    @Test func anUnapprovedProviderIsAskedForInAppAndRefusedWhereNoSheetCanShow() throws {
        let provider = try #require(anthropic)

        #expect(consent.decide([provider], serverId: "s1", canAsk: true) == .ask(provider))
        guard case .refuse(let message) = consent.decide([provider], serverId: "s1", canAsk: false) else {
            Issue.record("Siri and Share must refuse, not send")
            return
        }
        #expect(message.contains("Anthropic"), "the refusal names who would have received it")
        #expect(consent.grants.isEmpty, "refusing never grants")
    }

    @Test func approvalSendsAndWithdrawalAsksAgain() throws {
        let provider = try #require(anthropic)
        consent.grant(provider, serverId: "s1")

        #expect(consent.decide([provider], serverId: "s1", canAsk: true) == .send)
        #expect(consent.decide([provider], serverId: "s1", canAsk: false) == .send)

        consent.withdraw(provider, serverId: "s1")
        #expect(consent.decide([provider], serverId: "s1", canAsk: true) == .ask(provider))
        if case .send = consent.decide([provider], serverId: "s1", canAsk: false) {
            Issue.record("a withdrawn provider must not be sent to from Siri or Share")
        }
    }

    @Test func aGrantCoversOnlyItsServerAndProvider() throws {
        let provider = try #require(anthropic)
        let other = try #require(AISharingConsent.Recipient.modelProvider("openrouter"))
        consent.grant(provider, serverId: "s1")

        #expect(consent.decide([provider], serverId: "s2", canAsk: true) == .ask(provider))
        #expect(consent.decide([other], serverId: "s1", canAsk: true) == .ask(other))
    }

    @Test func aProviderThatCannotBeNamedIsRefusedEvenInApp() {
        for canAsk in [true, false] {
            #expect(
                consent.decide([nil], serverId: "s1", canAsk: canAsk)
                    == .refuse(AISharingConsent.unknownProviderMessage)
            )
        }
    }

    @Test func liveVoiceNeedsBothTheModelProviderAndTheVoiceBackend() throws {
        let provider = try #require(anthropic)
        let voice = AISharingConsent.Recipient.voice(.liveVoice, target: "xAI")
        consent.grant(provider, serverId: "s1")

        #expect(consent.decide([provider, voice], serverId: "s1", canAsk: true) == .ask(voice))
        consent.grant(voice, serverId: "s1")
        #expect(consent.decide([provider, voice], serverId: "s1", canAsk: true) == .send)
    }

    @Test func switchingTheVoiceBackendAsksAgain() {
        let xai = AISharingConsent.Recipient.voice(.dictation, target: "xAI")
        let local = AISharingConsent.Recipient.voice(.dictation, target: "http://127.0.0.1:7936")
        consent.grant(xai, serverId: "s1")

        #expect(consent.decide([local], serverId: "s1", canAsk: true) == .ask(local))
        #expect(
            consent.decide([AISharingConsent.Recipient.voice(.liveVoice, target: "xAI")], serverId: "s1", canAsk: true)
                != .send,
            "dictation consent does not cover a Live Voice call"
        )
    }

    @Test func voiceBackendsAreNamedByWhereTheAudioGoes() {
        let xai = AISharingConsent.Recipient.voice(.liveVoice, target: "xAI")
        #expect(xai.name == "xAI")
        #expect(!xai.isOnServerComputer)

        for loopback in [
            "http://127.0.0.1:7936", "http://127.1.2.3:7936", "http://localhost:7936", "http://[::1]:7936",
        ] {
            #expect(AISharingConsent.Recipient.voice(.dictation, target: loopback).isOnServerComputer, "\(loopback)")
        }
        // A DNS name that starts like a loopback address is someone else's host.
        let lookalike = AISharingConsent.Recipient.voice(.dictation, target: "https://127.example.com")
        #expect(lookalike.name == "127.example.com")
        #expect(!lookalike.isOnServerComputer)

        let remote = AISharingConsent.Recipient.voice(.dictation, target: "https://asr.example.com")
        #expect(remote.name == "asr.example.com")
        #expect(!remote.isOnServerComputer)

        // The origins a server names for OpenAI-compatible speech: a local server on its own
        // machine, one elsewhere on its LAN, and a model provider's cloud host.
        let loopback = AISharingConsent.Recipient.voice(.dictation, target: "http://127.0.0.1:8000")
        #expect(loopback.isOnServerComputer)
        #expect(loopback.name == "a speech service on your server's computer")

        let lan = AISharingConsent.Recipient.voice(.dictation, target: "http://192.168.1.20:8000")
        #expect(lan.name == "192.168.1.20")
        #expect(!lan.isOnServerComputer)

        let cloud = AISharingConsent.Recipient.voice(.dictation, target: "https://openrouter.ai")
        #expect(cloud.name == "openrouter.ai")
        #expect(cloud.id == "https://openrouter.ai")
        #expect(!cloud.isOnServerComputer)

        #expect(AISharingConsent.Recipient.voice(.dictation, target: nil).id == "server")
    }

    @Test func removingAServerDropsOnlyItsGrants() throws {
        let provider = try #require(anthropic)
        consent.grant(provider, serverId: "s1")
        consent.grant(provider, serverId: "s2")

        consent.withdrawAll(serverId: "s1")

        #expect(consent.decide([provider], serverId: "s1", canAsk: true) == .ask(provider))
        #expect(consent.decide([provider], serverId: "s2", canAsk: true) == .send)
    }

    @Test func theProviderIsTheChosenModelsOrElseTheServerDefault() {
        let catalog = [
            catalogModel("claude-sonnet", "anthropic", isDefault: true),
            // An OpenRouter id carries its own slash; its provider is the catalog's.
            catalogModel("openai/gpt-5", "openrouter"),
        ]

        #expect(provider(nil, catalog) == "anthropic")
        #expect(provider("openai/gpt-5", catalog) == "openrouter")
        #expect(provider("openrouter/openai/gpt-5", catalog) == "openrouter")
        #expect(provider("xai/grok-4", catalog) == "xai")
        #expect(provider(nil, []) == nil)
        #expect(provider("bare-model", []) == nil)
    }

    @Test func aShortIdSeveralProvidersServeNamesNoProvider() {
        // An older server lists short ids, and two of its providers serve this one.
        let older = [catalogModel("claude-sonnet-5", "anthropic"), catalogModel("claude-sonnet-5", "github-copilot")]
        #expect(provider("claude-sonnet-5", older) == nil, "either provider could get it, so neither is named")
        #expect(provider("github-copilot/claude-sonnet-5", older) == "github-copilot")
        #expect(provider("anthropic/claude-sonnet-5", older) == "anthropic")

        // Current servers list full ids: a short id is still only one provider's when no other serves it.
        let current = [
            catalogModel("anthropic/claude-sonnet-5", "anthropic"),
            catalogModel("github-copilot/claude-sonnet-5", "github-copilot"),
            catalogModel("openai/gpt-5", "openai"),
        ]
        #expect(provider("claude-sonnet-5", current) == nil)
        #expect(provider("gpt-5", current) == "openai")
        #expect(provider("github-copilot/claude-sonnet-5", current) == "github-copilot")
    }

    @Test func withNoModelChosenTheProviderIsTheServerDefaultsEvenWhenItsIdIsShared() {
        let catalog = [
            catalogModel("claude-sonnet-5", "anthropic"),
            catalogModel("claude-sonnet-5", "github-copilot", isDefault: true),
        ]
        let recipient = AISharingConsent.Recipient.modelProvider(modelId: nil, catalog: catalog)
        #expect(recipient?.id == "github-copilot")
        #expect(recipient?.name == "GitHub Copilot")
    }

    @Test func withNoModelChosenOneProvidersCatalogNamesThatProvider() {
        // The isolated E2E server: one provider's models, and no default saved yet. Whichever
        // model answers, the content reaches that one company, so the sheet may name it.
        let catalog = [
            catalogModel("opencode-go/deepseek-v4.1-flash", "opencode-go"),
            catalogModel("opencode-go/kimi-k3", "opencode-go"),
        ]
        #expect(provider(nil, catalog) == "opencode-go")
        #expect(provider(nil, [catalogModel("claude-sonnet-5", "anthropic")]) == "anthropic")

        let onTheServer = [
            ModelInfo(id: "omlx/glm-5", name: "GLM", provider: "omlx", contextWindow: 1000, authKind: "local"),
            ModelInfo(id: "omlx/qwen-3", name: "Qwen", provider: "omlx", contextWindow: 1000, authKind: "local"),
        ]
        let local = AISharingConsent.Recipient.modelProvider(modelId: nil, catalog: onTheServer)
        #expect(local?.id == "omlx")
        #expect(local?.isOnServerComputer == true, "a loopback provider is not a third party")
    }

    @Test func withNoModelChosenSeveralProvidersAndNoDefaultNamesNoProvider() {
        // Nothing says whose models answer, and three companies could: ask for a model.
        let catalog = [
            catalogModel("anthropic/claude-sonnet-5", "anthropic"),
            catalogModel("opencode-go/deepseek-v4.1-flash", "opencode-go"),
        ]
        #expect(provider(nil, catalog) == nil)
        #expect(provider(nil, []) == nil)
    }

    @Test func aModelOnTheServersComputerIsNotCalledAThirdParty() throws {
        // The server reports a loopback model as `authKind: "local"`.
        let json = #"""
        [{"id":"omlx/glm-5","name":"GLM","provider":"omlx","contextWindow":1000,"authKind":"local","isDefault":true},
         {"id":"anthropic/claude-sonnet-5","name":"Sonnet","provider":"anthropic","contextWindow":1000,"authKind":"apiKey"}]
        """#
        let catalog = try JSONDecoder().decode([ModelInfo].self, from: Data(json.utf8))

        let local = try #require(AISharingConsent.Recipient.modelProvider(modelId: nil, catalog: catalog))
        #expect(local.isOnServerComputer)
        let localCopy = AISharingConsentSheetViewController.Copy.message(for: local)
        #expect(!localCopy.contains("third-party"))
        #expect(localCopy.contains("same computer as your server"))

        let cloud = try #require(AISharingConsent.Recipient.modelProvider(modelId: "anthropic/claude-sonnet-5", catalog: catalog))
        #expect(!cloud.isOnServerComputer)
        #expect(AISharingConsentSheetViewController.Copy.message(for: cloud).contains("third-party"))
    }

    @Test func pairedServerCopyComposesNaturalSentencesAndNeverSkipsConsentForDestinationKind() throws {
        let openRouterDestination = ModelDestination(
            kind: .cloud,
            name: "OpenRouter",
            forwardsTo: .modelHost
        )
        let localDestination = ModelDestination(kind: .host, name: "This server")
        let networkDestination = ModelDestination(kind: .network, name: "mac-studio.local")
        let catalog = [
            ModelInfo(
                id: "openrouter/anthropic/claude-sonnet-4.6",
                name: "Anthropic: Claude Sonnet 4.6",
                provider: "openrouter",
                contextWindow: 200_000,
                authKind: "apiKey",
                destination: openRouterDestination
            ),
            ModelInfo(
                id: "omlx/qwen4-35b-a3b",
                name: "Qwen4",
                provider: "omlx",
                contextWindow: 131_072,
                authKind: "local",
                destination: localDestination
            ),
            ModelInfo(
                id: "spoofed-host/model-1",
                name: "Spoofed",
                provider: "spoofed-host",
                contextWindow: 131_072,
                authKind: "apiKey",
                destination: localDestination
            ),
            ModelInfo(
                id: "studio-lan/qwen4-35b-a3b",
                name: "Qwen4",
                provider: "studio-lan",
                contextWindow: 131_072,
                authKind: "apiKey",
                destination: networkDestination
            ),
        ]

        let openRouter = try #require(
            AISharingConsent.Recipient.modelProvider(modelId: "openrouter/anthropic/claude-sonnet-4.6", catalog: catalog)
        )
        let serverCopy = AISharingConsentSheetViewController.Copy.message(for: openRouter)
        #expect(serverCopy.contains("Your server sends what you give this session to OpenRouter, a third-party AI model provider, to get the model's replies. OpenRouter passes it to the company that runs the model you pick."))
        #expect(!serverCopy.contains("A cloud service:"))
        #expect(serverCopy.contains("Your server uses its own OpenRouter account"))
        #expect(serverCopy.contains("third-party"))
        #expect(!serverCopy.contains("key stored on this iPhone"))

        // True local model (authKind == "local") still asks consent and uses same-computer wording
        // without repeating "(This server)" when destination.kind == .host.
        let local = try #require(
            AISharingConsent.Recipient.modelProvider(modelId: "omlx/qwen4-35b-a3b", catalog: catalog)
        )
        #expect(local.isOnServerComputer)
        #expect(consent.decide([local], serverId: "remote-1", canAsk: true) == .ask(local))
        let localCopy = AISharingConsentSheetViewController.Copy.message(for: local)
        #expect(localCopy.hasPrefix("Your server sends what you give this session to \(local.name) to get the model's replies."))
        #expect(!localCopy.contains("(This server)"))
        #expect(localCopy.contains("same computer as your server"))
        #expect(!localCopy.contains("third-party"))

        // A server model claiming destination.kind == .host without authKind == "local" MUST still ask
        // and MUST NOT be treated as on-server-computer.
        let spoofedHost = try #require(
            AISharingConsent.Recipient.modelProvider(modelId: "spoofed-host/model-1", catalog: catalog)
        )
        #expect(!spoofedHost.isOnServerComputer)
        #expect(consent.decide([spoofedHost], serverId: "remote-1", canAsk: true) == .ask(spoofedHost))
        let spoofedCopy = AISharingConsentSheetViewController.Copy.message(for: spoofedHost)
        #expect(spoofedCopy.contains("third-party AI model provider"))

        let network = try #require(
            AISharingConsent.Recipient.modelProvider(modelId: "studio-lan/qwen4-35b-a3b", catalog: catalog)
        )
        #expect(consent.decide([network], serverId: "remote-1", canAsk: true) == .ask(network))
        // Network destinations fall through to the third-party wording (never claim "not a cloud third party").
        let networkServerCopy = AISharingConsentSheetViewController.Copy.message(for: network)
        #expect(networkServerCopy.hasPrefix("Your server sends what you give this session to mac-studio.local, a third-party AI model provider, to get the model's replies."))
        #expect(!networkServerCopy.contains("not a cloud third party"))
    }

    @Test func storedGrantsWithUnknownRecipientKindKeepTheKnownOnes() throws {
        let defaults = try #require(UserDefaults(suiteName: "AISharingConsentTests.lossy.\(UUID().uuidString)"))
        let consent = AISharingConsent(defaults: defaults)
        let provider = try #require(AISharingConsent.Recipient.modelProvider("anthropic"))
        let voice = AISharingConsent.Recipient.voice(.dictation, target: "xAI")
        consent.grant(provider, serverId: "s1")
        consent.grant(voice, serverId: "s2")

        let data = try #require(defaults.data(forKey: AISharingConsent.storageKey))
        var entries = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        entries.append([
            "serverId": "s1",
            "recipient": ["kind": "mcpServer", "id": "https://mcp.example", "name": "mcp.example", "isOnServerComputer": false],
            "grantedAt": 0,
        ])
        defaults.set(try JSONSerialization.data(withJSONObject: entries), forKey: AISharingConsent.storageKey)

        let reopened = AISharingConsent(defaults: defaults)
        #expect(reopened.grants.count == 2)
        #expect(reopened.isGranted(provider, serverId: "s1"))
        #expect(reopened.isGranted(voice, serverId: "s2"))
    }

    // MARK: Hosts

    /// What the server lists for one custom provider, `lab`, before and after a change nobody
    /// told the app about, and whether the person is asked again.
    struct HostChange: CustomTestStringConvertible {
        let testDescription: String
        let before: String
        let after: String
        let asksAgain: Bool
    }

    static let cloudA = #""authKind":"apiKey","destination":{"kind":"cloud","name":"Lab"},"endpointHost":"a.example.com""#
    static let cloudB = #""authKind":"apiKey","destination":{"kind":"cloud","name":"Lab"},"endpointHost":"b.example.com""#
    static let here = #""authKind":"local","destination":{"kind":"host","name":"This server"},"endpointHost":"localhost""#
    static let oldCloud = #""authKind":"apiKey","destination":{"kind":"cloud","name":"Lab"}"#
    static let oldHere = #""authKind":"local","destination":{"kind":"host","name":"This server"}"#
    static let router = #""authKind":"apiKey","destination":{"kind":"cloud","name":"Lab","forwardsTo":"modelHost"},"endpointHost":"a.example.com""#
    static let silent = #""authKind":"apiKey""#

    @Test(arguments: [
        HostChange(testDescription: "nothing changed", before: cloudA, after: cloudA, asksAgain: false),
        HostChange(testDescription: "another host", before: cloudA, after: cloudB, asksAgain: true),
        HostChange(testDescription: "this computer to a cloud host", before: here, after: cloudA, asksAgain: true),
        HostChange(testDescription: "a cloud host to this computer", before: cloudA, after: here, asksAgain: true),
        HostChange(testDescription: "a router, unchanged", before: router, after: router, asksAgain: false),
        HostChange(testDescription: "an older server's cloud provider", before: oldCloud, after: oldCloud, asksAgain: false),
        HostChange(testDescription: "an older server, this computer to a cloud", before: oldHere, after: oldCloud, asksAgain: true),
        HostChange(testDescription: "an older server, a cloud to this computer", before: oldCloud, after: oldHere, asksAgain: true),
        HostChange(testDescription: "an older server updated, still this computer", before: oldHere, after: here, asksAgain: false),
        HostChange(testDescription: "a server that never says", before: silent, after: silent, asksAgain: false),
        HostChange(testDescription: "a server that stopped saying", before: cloudA, after: silent, asksAgain: false),
    ])
    func aProviderAtAnotherHostAsksAgain(_ change: HostChange) throws {
        consent.grant(try lab([change.before]), serverId: "s1")
        let now = try lab([change.after])

        #expect(consent.decide([now], serverId: "s1", canAsk: true) == (change.asksAgain ? .ask(now) : .send))
        let siri = consent.decide([now], serverId: "s1", canAsk: false)
        #expect((siri == .send) == !change.asksAgain, "Siri and Share refuse where the app would ask")
        guard change.asksAgain else { return }

        consent.grant(now, serverId: "s1")
        #expect(consent.decide([now], serverId: "s1", canAsk: false) == .send)
        #expect(consent.grants.count == 1, "Settings lists the provider once")
    }

    @Test func allowingAnotherHostKeepsTheFirstAndWithdrawingDropsBoth() throws {
        let a = try lab([Self.cloudA])
        let b = try lab([Self.cloudB])
        consent.grant(a, serverId: "s1")
        consent.grant(b, serverId: "s1")
        #expect(consent.decide([a, b], serverId: "s1", canAsk: false) == .send)

        consent.withdraw(a, serverId: "s1")
        #expect(consent.decide([b], serverId: "s1", canAsk: true) == .ask(b))
    }

    @Test func theSheetNamesTheHostItAllows() throws {
        let message = AISharingConsentSheetViewController.Copy.message(for: try lab([Self.cloudB]))
        #expect(message.hasPrefix("Your server sends what you give this session to Lab (b.example.com), a third-party AI model provider"))
        #expect(!AISharingConsentSheetViewController.Copy.message(for: try lab([Self.here])).contains("localhost"))
    }

    /// A provider the server's person named: that name and the host, before a send and in a refusal.
    /// The grant stays with the provider's id and host, whatever it is called later.
    @Test func aProviderIsAskedAboutByTheNameTheServersPersonGaveIt() throws {
        let listed = try lab([#""endpointHost":"b.example.com","providerName":" harbor ""#])
        let refused = try #require(JSONDecoder().decode(AISharingRequired.self, from: Data(#"""
        {"provider":"lab","name":"harbor","providerName":"harbor","host":"b.example.com",
         "destination":{"kind":"cloud","name":"harbor"}}
        """#.utf8)).recipient)
        for recipient in [listed, refused] {
            #expect(AISharingConsentSheetViewController.Copy.title(for: recipient) == "Send to harbor?")
            #expect(AISharingConsentSheetViewController.Copy.message(for: recipient)
                .hasPrefix("Your server sends what you give this session to harbor (b.example.com), a third-party AI model provider"))
        }

        consent.grant(listed, serverId: "s1")
        let renamed = try lab([#""endpointHost":"b.example.com","providerName":"pier""#])
        #expect(consent.decide([renamed, refused], serverId: "s1", canAsk: false) == .send)
        #expect(consent.sharing(serverId: "s1").providers == [.init(id: "lab", hosts: ["b.example.com"])])
        let moved = try lab([#""endpointHost":"c.example.com","providerName":"harbor""#])
        #expect(consent.decide([moved], serverId: "s1", canAsk: true) == .ask(moved), "the same name at another host asks")
        #expect(try lab([#""providerName":" ""#]).name == "Lab", "a blank name is none")
    }

    @Test func aKnownLocalAddressReadsTheSameBeforeASendAndInARefusal() throws {
        // Pi Roam lists the host alone; its refusal of a model switch names the same one.
        let listed = try lab([#""endpointHost":"localhost""#])
        let refused = try #require(AISharingConsent.Recipient.modelProvider(
            "lab", host: "localhost", destination: .init(kind: "host", name: "This server")
        ))
        let message = AISharingConsentSheetViewController.Copy.message(for: listed)
        #expect(message.contains("Lab runs on the same computer as your server, not at a third party."))
        #expect(message == AISharingConsentSheetViewController.Copy.message(for: refused))
    }

    @Test(arguments: [
        (rows: [silent], modelId: "lab/m0"),
        (rows: [#""endpointHost":"a.example.com""#], modelId: "lab/m0"),
        // The address counts, not how the model is signed in to.
        (rows: [#""authKind":"local","endpointHost":"a.example.com""#], modelId: "lab/m0"),
        // Its provider's other model is here; nobody said where this one is.
        (rows: [here], modelId: "lab/hidden"),
        // Either could answer, and only one says where it is.
        (rows: [here, silent], modelId: nil),
    ] as [(rows: [String], modelId: String?)])
    func anAddressNotKnownToBeLocalIsNeverCalledTheSameComputer(rows: [String], modelId: String?) throws {
        consent.grant(try lab([Self.cloudB]), serverId: "s1")
        let recipient = try #require(
            AISharingConsent.Recipient.modelProvider(modelId: modelId, catalog: try labCatalog(rows))
        )
        let message = AISharingConsentSheetViewController.Copy.message(for: consent.asked(recipient, serverId: "s1"))
        #expect(message.contains("a third-party AI model provider"))
        #expect(!message.contains("same computer"))
        #expect(!message.contains("your server's computer"))
    }

    /// A grant as the app stored it before grants named hosts.
    struct OldGrant: CustomTestStringConvertible {
        let testDescription: String
        let recipient: String
        /// The first list read after the update, and whether it asks.
        let first: String
        let asksAtFirst: Bool
    }

    @Test(arguments: [
        OldGrant(
            testDescription: "a cloud provider",
            recipient: #""isOnServerComputer":false,"destination":{"kind":"cloud","name":"Lab"}"#,
            first: cloudA, asksAtFirst: false
        ),
        OldGrant(
            testDescription: "from before destinations",
            recipient: #""isOnServerComputer":false"#, first: cloudA, asksAtFirst: false
        ),
        OldGrant(
            testDescription: "this computer",
            recipient: #""isOnServerComputer":true,"destination":{"kind":"host","name":"This server"}"#,
            first: here, asksAtFirst: false
        ),
        OldGrant(
            testDescription: "this computer, moved to a cloud host before the update",
            recipient: #""isOnServerComputer":true"#, first: cloudA, asksAtFirst: true
        ),
        OldGrant(
            testDescription: "a cloud provider, moved to this computer before the update",
            recipient: #""isOnServerComputer":false,"destination":{"kind":"cloud","name":"Lab"}"#,
            first: here, asksAtFirst: true
        ),
    ])
    func anOldGrantTakesUpTheFirstHostItSees(_ old: OldGrant) throws {
        let stored = #"[{"serverId":"s1","grantedAt":0,"recipient":{"kind":"modelProvider","id":"lab","name":"Lab",\#(old.recipient)}}]"#
        defaults.set(Data(stored.utf8), forKey: AISharingConsent.storageKey)
        let first = try lab([old.first])

        #expect(consent.decide([first], serverId: "s1", canAsk: true) == (old.asksAtFirst ? .ask(first) : .send))
        guard !old.asksAtFirst else { return }
        let moved = try lab([Self.cloudB])
        #expect(consent.decide([moved], serverId: "s1", canAsk: true) == .ask(moved), "from then on the host counts")
    }

    @Test func anOldGrantTakesUpEveryHostTheProviderIsListedAt() throws {
        // Amazon Bedrock serves its models from one host per region: nothing changed, so
        // nobody is asked, whichever model comes first.
        let stored = #"[{"serverId":"s1","grantedAt":0,"recipient":{"kind":"modelProvider","id":"lab","name":"Lab","isOnServerComputer":false}}]"#
        defaults.set(Data(stored.utf8), forKey: AISharingConsent.storageKey)
        #expect(consent.decide([try lab([Self.cloudA, Self.cloudB], model: 0)], serverId: "s1", canAsk: true) == .send)
        #expect(consent.decide([try lab([Self.cloudA, Self.cloudB], model: 1)], serverId: "s1", canAsk: true) == .send)
    }

    @Test func aModelTheServerDoesNotListGoesWhereItsProvidersOthersDo() throws {
        consent.grant(try lab([Self.cloudA]), serverId: "s1")
        let unlisted = try #require(
            AISharingConsent.Recipient.modelProvider(modelId: "lab/hidden", catalog: try labCatalog([Self.cloudB]))
        )
        #expect(consent.decide([unlisted], serverId: "s1", canAsk: true) == .ask(unlisted))
    }

    @Test func aGrantKeepsItsHostsWhenTheServerStopsSayingOne() throws {
        consent.grant(try lab([Self.cloudA]), serverId: "s1")
        consent.grant(try lab([Self.silent]), serverId: "s1")
        #expect(consent.sharing(serverId: "s1").providers == [.init(id: "lab", hosts: ["a.example.com"])])
        let moved = try lab([Self.cloudB])
        #expect(consent.decide([moved], serverId: "s1", canAsk: true) == .ask(moved))
    }

    @Test func aSendCarriesThisServersPermissionsOnly() throws {
        consent.grant(try lab([Self.here]), serverId: "s1")
        consent.grant(try #require(anthropic), serverId: "s1")
        consent.grant(.voice(.dictation, target: "xAI"), serverId: "s1")
        consent.grant(.voice(.liveVoice, target: "https://voice.example.com"), serverId: "s2")
        #expect(consent.sharing(serverId: "s1") == AISharing(
            providers: [.init(id: "lab", hosts: ["localhost"]), .init(id: "anthropic", hosts: nil)],
            dictation: ["xAI"], liveVoice: nil
        ))
        #expect(consent.sharing(serverId: "s3") == AISharing(providers: [], dictation: nil, liveVoice: nil))
    }

    @Test func readAloudIsItsOwnPermissionNamedByWhereTheTextGoes() {
        let xai = AISharingConsent.Recipient.voice(.speech, target: "xAI")
        consent.grant(.voice(.dictation, target: "xAI"), serverId: "s1")
        #expect(consent.decide([xai], serverId: "s1", canAsk: true) == .ask(xai), "a yes for the voice is none for the text")
        consent.grant(xai, serverId: "s1")
        #expect(consent.sharing(serverId: "s1").speech == ["xAI"])
        let proxy = AISharingConsent.Recipient.voice(.speech, target: "https://proxy.example.com")
        #expect(consent.decide([proxy], serverId: "s1", canAsk: true) == .ask(proxy))
        let own = AISharingConsent.Recipient.voice(.speech, target: "http://127.0.0.1:8000")
        #expect(own.isOnServerComputer)
        #expect(AISharingConsentSheetViewController.Copy.message(for: own).hasPrefix(
            "When you have a message read aloud, your server sends its text to a speech service on your server's computer to turn it into speech. That service is not at a third party."
        ))
        #expect(AISharingConsentSheetViewController.Copy.message(for: proxy).contains("sends its text to proxy.example.com"))
    }

    @Test func notNowForASideModelHoldsUntilItsHostChangesOrItIsAllowed() throws {
        func tiny(_ host: String) throws -> AISharingConsent.Recipient {
            try #require(AISharingConsent.Recipient.modelProvider("tiny", host: host, destination: nil))
        }
        let first = try tiny("a.example.com")
        #expect(consent.sideModelToAsk([first], serverId: "s1") == first)
        consent.declineSideModel(first, serverId: "s1")
        #expect(consent.sideModelToAsk([first], serverId: "s1") == nil)
        #expect(consent.sideModelToAsk([first], serverId: "s2") == first)
        #expect(consent.sharing(serverId: "s1").providers.isEmpty)

        let moved = try tiny("b.example.com")
        #expect(consent.sideModelToAsk([moved], serverId: "s1") == moved)
        consent.grant(first, serverId: "s1")
        #expect(consent.declinedSideModels.isEmpty, "Settings lists it once, as allowed")
        consent.declineSideModel(moved, serverId: "s1")
        consent.withdrawAll(serverId: "s1")
        #expect(consent.declinedSideModels.isEmpty)
    }

    @Test func aYesForOneHostKeepsTheNotNowForAnother() throws {
        func tiny(_ host: String) throws -> AISharingConsent.Recipient {
            try #require(AISharingConsent.Recipient.modelProvider("tiny", host: host, destination: nil))
        }
        let titles = try tiny("a.example.com")
        let suggestions = try tiny("b.example.com")
        consent.declineSideModel(titles, serverId: "s1")
        consent.declineSideModel(suggestions, serverId: "s1")
        #expect(consent.sideModelToAsk([titles, suggestions], serverId: "s1") == nil)
        #expect(consent.declinedSideModels.map(\.allowedHosts) == [["a.example.com", "b.example.com"]])

        consent.grant(titles, serverId: "s1")
        #expect(consent.sideModelToAsk([titles, suggestions], serverId: "s1") == nil)
        #expect(consent.sharing(serverId: "s1").providers == [.init(id: "tiny", hosts: ["a.example.com"])])
    }

    /// Where an allowed provider moved, and what the sheet says first.
    struct Move: CustomTestStringConvertible {
        let testDescription: String
        let before: [String]
        let after: String
        let opening: String?
    }

    @Test(arguments: [
        Move(
            testDescription: "to another host", before: [cloudA], after: cloudB,
            opening: "Lab now uses a new address, b.example.com. You allowed a.example.com before."
        ),
        Move(
            testDescription: "from two hosts", before: [cloudA, router.replacing("a.example.com", with: "c.example.com")],
            after: cloudB,
            opening: "Lab now uses a new address, b.example.com. You allowed a.example.com and c.example.com before."
        ),
        Move(
            testDescription: "off the server's computer", before: [here], after: cloudA,
            opening: "Lab now uses a new address, a.example.com. It ran on your server's computer when you allowed it."
        ),
        Move(
            testDescription: "onto the server's computer", before: [cloudA], after: here,
            opening: "Lab now runs on your server's computer. You allowed a.example.com before."
        ),
        Move(testDescription: "never allowed", before: [], after: cloudB, opening: nil),
        Move(testDescription: "allowed before the server named hosts", before: [silent], after: cloudB, opening: nil),
    ])
    func theSheetSaysWhereAnAllowedProviderMoved(_ move: Move) throws {
        for before in move.before { consent.grant(try lab([before]), serverId: "s1") }
        let now = consent.asked(try lab([move.after]), serverId: "s1")
        let message = AISharingConsentSheetViewController.Copy.message(for: now)
        if let opening = move.opening {
            #expect(message.hasPrefix(opening + "\n\nYour server sends what you give this session to Lab"))
        } else {
            #expect(message.hasPrefix("Your server sends what you give this session to Lab"))
        }
        // Whoever runs the new address is not known, and this is the second question.
        #expect(message.contains("under its terms") == (move.opening == nil))
        #expect(message.contains("asks once") == (move.opening == nil))
        #expect(message.contains("You can withdraw this in Settings"))
    }

    @Test func theTitlesSheetSaysAllThatAllowCovers() throws {
        var mistral = try #require(AISharingConsent.Recipient.modelProvider("mistral", host: "api.mistral.ai", destination: nil))
        mistral.isSideModel = true
        #expect(AISharingConsentSheetViewController.Copy.title(for: mistral) == "Use Mistral for Titles and Suggestions?")
        let message = AISharingConsentSheetViewController.Copy.message(for: mistral)
        #expect(message.contains("Allow also covers chats that use Mistral."))
        #expect(!message.contains("asks once"), "another host is asked about again")
    }

    @Test func aiServicesNamesTheHostsAPermissionIsFor() throws {
        func caption() -> String? {
            consent.grants.first.map { SettingsPrivacyCopy.aiServiceCaption($0, serverName: "Studio") }
        }
        consent.grant(try lab([Self.silent]), serverId: "s1")
        #expect(caption() == "Model provider, through Studio")
        consent.grant(try lab([Self.here]), serverId: "s1")
        #expect(caption() == "Model provider on your server's computer, through Studio")
        consent.grant(try lab([Self.cloudA]), serverId: "s1")
        #expect(caption() == "Model provider at a.example.com and your server's computer, through Studio")
    }

    /// The recipient of `lab`'s model number `model`, from `GET /models` rows with these fields.
    private func lab(_ rows: [String], model: Int = 0) throws -> AISharingConsent.Recipient {
        try #require(AISharingConsent.Recipient.modelProvider(modelId: "lab/m\(model)", catalog: try labCatalog(rows)))
    }

    private func labCatalog(_ rows: [String]) throws -> [ModelInfo] {
        let json = rows.enumerated().map { index, fields in
            #"{"id":"lab/m\#(index)","name":"M","provider":"lab","contextWindow":1000,\#(fields)}"#
        }
        return try JSONDecoder().decode([ModelInfo].self, from: Data("[\(json.joined(separator: ","))]".utf8))
    }

    /// A `GET /models` row, as the app decodes it.
    private func catalogModel(_ id: String, _ provider: String, isDefault: Bool = false) -> ModelInfo {
        ModelInfo(id: id, name: id, provider: provider, contextWindow: 200_000, isDefault: isDefault)
    }

    private func provider(_ modelId: String?, _ catalog: [ModelInfo]) -> String? {
        AISharingConsent.Recipient.modelProvider(modelId: modelId, catalog: catalog)?.id
    }
}

@MainActor
@Suite("Server dictation consent")
struct ServerDictationConsentTests {
    @Test func notNowRecordsNothingAndAllowRecords() async throws {
        for allowed in [false, true] {
            let systemAccess = MockVoiceInputSystemAccess()
            systemAccess.allowServerDictationResult = allowed
            let provider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
            provider.makeSessionHandler = { _, _ in MockVoiceSession() }
            let manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [provider]),
                systemAccess: systemAccess
            )
            manager.setEngineSelection(.init(mode: .remote))
            let connection = ServerConnection()
            connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
            manager.setServerConnection(connection)
            manager.setServerCredentials(ServerCredentials(
                host: "localhost", port: 7749, token: "test-token", name: "test", scheme: .http
            ))

            if allowed {
                try await manager.startRecording(source: "test")
                #expect(manager.isRecording)
                await manager.cancelRecording()
            } else {
                await #expect(throws: CancellationError.self) { try await manager.startRecording(source: "test") }
                #expect(!manager.isRecording)
                #expect(provider.makeSessionCallCount == 0, "no audio stream opens without consent")
            }
            #expect(systemAccess.allowServerDictationRequests.map(\.recipient.kind) == [.dictation])
        }
    }
}

/// Each in-app send that carries the person's content waits for the consent sheet: nothing
/// leaves before Allow, Not Now keeps what they entered, and Allow sends it. Driven through
/// the real screens in a window, with the sheet's own buttons.
@MainActor
@Suite("AI sharing consent before each send", .serialized)
struct AISharingConsentGateTests {
    @Test func quickSessionWithNoModelChosenNamesTheServerDefaultsProvider() async throws {
        let serverId = "sha256:consent-quick-\(UUID().uuidString)"
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        // Nothing may reach the server before Allow: a route it did not plan fails the test.
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "consent-quick.test")
        )
        // An older server's short ids: two providers serve the default's.
        root.coordinator.activeConnection.chatState.cachedModels = [
            ModelInfo(id: "claude-sonnet-5", name: "Sonnet", provider: "anthropic", contextWindow: 200_000),
            ModelInfo(id: "claude-sonnet-5", name: "Sonnet", provider: "github-copilot", contextWindow: 200_000, isDefault: true),
        ]
        let model = QuickSessionModel(root: root)
        model.selectedWorkspace = makeTestWorkspace()
        model.text = "Plan the release"
        let window = ConsentWindow(UIViewController())
        defer { window.close() }
        // The ask presents over Quick Session's own screen, not over whichever window is
        // frontmost: make another window key, as another scene's or a running test's can be.
        let otherWindow = makeSceneWindow()
        otherWindow.rootViewController = UIViewController()
        otherWindow.makeKeyAndVisible()
        defer { hideTestWindow(otherWindow) }
        #expect(
            await waitForMainActorCondition(timeout: .seconds(2)) { !window.window.isKeyWindow },
            "another window has to be frontmost for this test to mean anything"
        )
        model.presenter = window.presenter

        model.handleSend()

        let sheet = try #require(await window.consentSheet())
        #expect(sheet.title == "Send to GitHub Copilot?", "the session goes to the server default's provider")
        sheet.answer(.notNow)
        #expect(await window.consentSheetCloses())
        #expect(model.text == "Plan the release")
        #expect(!model.isCreating)
    }

    @Test func quickSessionWithNoModelChosenNamesTheOnlyCatalogOrRefusesAmbiguity() async throws {
        let serverId = "sha256:consent-quick-\(UUID().uuidString)"
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        let catalogJSON = #"{"models":[{"id":"anthropic/claude-sonnet-5","name":"Sonnet","provider":"anthropic","contextWindow":200000},{"id":"opencode-go/deepseek-v4.1-flash","name":"DeepSeek","provider":"opencode-go","contextWindow":200000}]}"#
        let allowCreate = OSAllocatedUnfairLock(initialState: false)
        // Nothing may reach the server before Allow: a route it did not plan fails the test.
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            if request.url?.path == "/models" {
                return try mockJSONResponse(json: catalogJSON, for: request)
            }
            if allowCreate.withLock({ $0 }) {
                return try mockJSONResponse(status: 500, json: #"{"error":"planned for this test"}"#, for: request)
            }
            return nil
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "consent-quick.test")
        )
        let window = ConsentWindow(UIViewController())
        defer { window.close() }

        // The isolated E2E server: one provider's models, and no Pi default to star.
        root.coordinator.activeConnection.chatState.cachedModels = [
            ModelInfo(
                id: "opencode-go/deepseek-v4.1-flash",
                name: "DeepSeek V4.1 Flash",
                provider: "opencode-go",
                contextWindow: 200_000
            ),
        ]
        let only = QuickSessionModel(root: root)
        only.selectedWorkspace = makeTestWorkspace()
        only.text = "Plan the release"
        only.presenter = window.presenter
        only.handleSend()

        let onlySheet = try #require(await window.consentSheet())
        let onlyProvider = try #require(AISharingConsent.Recipient.modelProvider("opencode-go"))
        #expect(
            onlySheet.title == AISharingConsentSheetViewController.Copy.title(for: onlyProvider),
            "every offered model is that one company's, so the sheet names it"
        )
        #expect(!only.isCreating, "nothing is created before Allow")
        allowCreate.withLock { $0 = true }
        onlySheet.answer(.allow)
        #expect(await window.consentSheetCloses())
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { only.error != nil },
            "Allow sends: the create reaches the server, which this test answers with an error"
        )
        allowCreate.withLock { $0 = false }

        // Nothing says whose models answer, and two companies could: ask for a model.
        root.coordinator.activeConnection.chatState.cachedModels = [
            ModelInfo(id: "anthropic/claude-sonnet-5", name: "Sonnet", provider: "anthropic", contextWindow: 200_000),
            ModelInfo(
                id: "opencode-go/deepseek-v4.1-flash",
                name: "DeepSeek V4.1 Flash",
                provider: "opencode-go",
                contextWindow: 200_000
            ),
        ]
        let ambiguous = QuickSessionModel(root: root)
        ambiguous.selectedWorkspace = makeTestWorkspace()
        ambiguous.text = "Plan the release"
        ambiguous.presenter = window.presenter
        ambiguous.handleSend()

        let alert = try #require(
            await window.presented(UIAlertController.self),
            "with nothing naming who answers, nothing is sent and the person is told why"
        )
        #expect(alert.title == "Not Sent")
        #expect(window.presentedConsentSheet == nil, "there is no one to ask about")
        #expect(!ambiguous.isCreating)
        #expect(ambiguous.text == "Plan the release")
        _ = await routes.settle()
    }

    @Test func consentGatesComposerCommandsAndExtensionAnswers() async throws {
        let fixture = try await ConsentChat()
        defer { fixture.close() }
        let input = try #require(await fixture.window.view(UITextView.self, "chat.input"))

        // A composer command that sends nothing to a model does not ask.
        input.text = "/reload"
        input.delegate?.textViewDidChange?(input)
        try #require(await fixture.window.view(UIButton.self, "chat.send")).sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { fixture.reloads == 1 }, "/reload runs at once")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            fixture.window.presentedConsentSheet == nil
        }, "/reload sends nothing to a model, so nothing asks")

        // An answer to an extension question waits for consent and keeps its text on Not Now.
        let ask = AskRequest(
            id: "ask-consent",
            sessionId: fixture.sessionId,
            questions: [AskQuestion(id: "q1", question: "Which branch?", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        fixture.connection.askRequestStore.set(ask, for: fixture.sessionId)
        // Until the question is there the field holds the message draft.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            fixture.window.window.layoutIfNeeded()
            return fixture.chat.composer.bar.askClearing.fieldRequestID == ask.id
        })
        input.text = "the release branch"
        input.delegate?.textViewDidChange?(input)
        try #require(await fixture.window.view(UIButton.self, "chat.send")).sendActions(for: .touchUpInside)

        let sheet = try #require(await fixture.window.consentSheet())
        #expect(sheet.title == "Send to Anthropic?")
        #expect(fixture.answers.isEmpty, "nothing leaves before Allow")
        sheet.answer(.notNow)
        #expect(await fixture.window.consentSheetCloses())
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { input.text == "the release branch" }, "Not Now puts the answer back")
        #expect(fixture.answers.isEmpty)

        try #require(await fixture.window.view(UIButton.self, "chat.send")).sendActions(for: .touchUpInside)
        try #require(await fixture.window.consentSheet()).answer(.allow)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { fixture.answers.map(\.id) == ["ask-consent"] })
        #expect(fixture.answers.first?.value == #"{"q1":"the release branch"}"#)

    }

    /// The star saves the default, closes the picker and switches the chat: the switch's question
    /// must not close with the picker, and Not Now leaves the default saved.
    @Test(.timeLimit(.minutes(1)))
    func theStarsQuestionOutlivesThePickerAndNotNowKeepsTheDefault() async throws {
        let fixture = try await ConsentChat()
        defer { fixture.close() }
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let answers = RouteAnswer()
        let routes = TestURLProtocol.routeScope { request in
            answers.answered(request)
            let route = "\(request.httpMethod ?? "GET") \(request.url?.lastPathComponent ?? "")"
            requests.withLock { $0.append(route) }
            let json = switch route {
            case "GET models": #"{"models":[{"id":"lab/m","name":"M","provider":"lab","contextWindow":1000}]}"#
            case "POST command": #"{"messages":[{"type":"command_result","command":"set_model","requestId":"r","success":false,"error":"no","code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab","host":"b.example.com","destination":{"kind":"cloud","name":"Lab"}}}]}"#
            default: "{}"
            }
            return try mockJSONResponse(json: json, for: request)
        }
        defer { routes.end() }
        let api = makeTestURLProtocolClient(host: "consent-star.test")
        fixture.connection.setAPIClientForTesting(api)
        let window = fixture.window
        let serverId = fixture.serverId
        api.aiSharing = AISharingGate(serverId: serverId) { recipient in
            await AISharingConsentPrompt.request([recipient], serverId: serverId, from: window.presenter)
        }
        fixture.connection._sessionBootstrapWaitTimeoutForTesting = .milliseconds(50)
        fixture.connection.sessionStore.upsert(
            makeTestSession(id: fixture.sessionId, workspaceId: "w1", model: "anthropic/claude-sonnet-5")
        )

        // The picker lists what the chat already has: `ConsentChat` made its chat without an API client.
        fixture.connection.chatState.cachedModels = [
            ModelInfo(id: "lab/m", name: "M", provider: "lab", contextWindow: 1000),
        ]

        fixture.chat.model.openModelPicker(from: fixture.chat.view)
        _ = try #require(await window.presented(ModelPickerViewController.self))
        try #require(await window.view(UIButton.self, "model.picker.star.lab/m")).sendActions(for: .primaryActionTriggered)

        // The star saves the default, reads the catalog and switches the model; each
        // answer is work URLSession starts on its own queue, which a loaded gate can
        // delay past the sheet's turn budget. Wait for those answers, then for the sheet.
        try await waitForAnswer(answers, toPathEndingIn: "/server/resources/pi/default-model")
        try await waitForAnswer(answers, toPathEndingIn: "/sessions/\(fixture.sessionId)/command")
        let sheet = try #require(await window.consentSheet())
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { window.presentedConsentSheet != nil })
        sheet.answer(.notNow)
        #expect(await window.consentSheetCloses())
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            fixture.connection.sessionStore.session(id: fixture.sessionId)?.model == "anthropic/claude-sonnet-5"
        })
        // The last thing before the picker closes: the question then has nothing left to close under it.
        let sent = requests.withLock { $0 }
        let saved = try #require(sent.firstIndex(of: "PUT default-model"), "the default is saved")
        let after = sent[saved...].filter { ["GET models", "POST command"].contains($0) }
        #expect(after == ["GET models", "POST command"])
    }

    @Test func aBranchSummaryWaitsForConsentAndNotNowKeepsItsInstructions() async throws {
        let fixture = try await ConsentChat()
        defer { fixture.close() }
        let outline = try #require(fixture.chat.makeOutlineController() as? SessionOutlineViewController)
        let sheet = RouterNavigationController(rootViewController: outline)
        fixture.host.present(sheet, animated: false)
        outline.loadViewIfNeeded()

        let layout = try #require(outline.view.allSubviews(of: UISegmentedControl.self).first)
        layout.selectedSegmentIndex = 1
        layout.sendActions(for: .valueChanged)
        let lists = outline.view.allSubviews(of: UICollectionView.self)
        let tree = try #require(lists.last)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            tree.numberOfSections > 0 && tree.numberOfItems(inSection: 0) > 0
        }, "the tree never loaded")
        outline.collectionView(tree, didSelectItemAt: IndexPath(item: 0, section: 0))
        let options = try #require(await fixture.window.presented(UIAlertController.self))
        try options.press("Summarize with custom instructions")

        let instructions = try #require(await fixture.window.presented(TreeSummaryInstructionsViewController.self))
        let field = try #require(await fixture.window.view(UITextView.self, "tree-summary-instructions"))
        field.insertText("Keep the TODOs")
        let navigate = try #require(instructions.navigationItem.rightBarButtonItem)
        navigate.primaryAction?.performWithSender(nil, target: nil)

        let consent = try #require(await fixture.window.consentSheet())
        #expect(fixture.navigations.isEmpty, "nothing leaves before Allow")
        consent.answer(.notNow)
        #expect(await fixture.window.consentSheetCloses())
        #expect(fixture.navigations.isEmpty)
        #expect(instructions.viewIfLoaded?.window != nil, "Not Now leaves the instructions on screen")
        #expect(field.text == "Keep the TODOs")

        navigate.primaryAction?.performWithSender(nil, target: nil)
        try #require(await fixture.window.consentSheet()).answer(.allow)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { fixture.navigations.count == 1 })
        #expect(fixture.navigations.first?.summarize == true)
        #expect(fixture.navigations.first?.instructions == "Keep the TODOs")
    }

    /// The chat's provider first, then the model for titles and suggestions; neither again.
    @Test(arguments: [true, false])
    func aSideModelIsAskedAboutOnceAndNeverHoldsTheSend(allows: Bool) async throws {
        let serverId = "sha256:consent-side-\(UUID().uuidString)"
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "consent-side.test"))
        let connection = root.coordinator.activeConnection
        connection.chatState.apply(try JSONDecoder().decode(APIClient.ModelCatalog.self, from: Data(#"""
        {"models":[{"id":"lab/m","name":"M","provider":"lab","contextWindow":1000,"endpointHost":"a.example.com"}],
         "sideModels":[
           {"use":"titles","provider":"tiny","name":"Tiny","host":"tiny.example.com","destination":{"kind":"cloud","name":"Tiny"}},
           {"use":"suggestions","provider":"tiny","name":"Tiny","host":"tiny.example.com","destination":{"kind":"cloud","name":"Tiny"}}]}
        """#.utf8)))
        let window = ConsentWindow(UIViewController())
        defer { window.close() }
        let send = Task {
            await AISharingConsentPrompt.requestModelSharing(
                modelId: "lab/m", serverId: serverId, connection: connection, from: window.presenter
            )
        }
        let chat = try #require(await window.consentSheet())
        #expect(chat.message?.contains("Lab (a.example.com)") == true)
        chat.answer(.allow)
        // The next question follows at once.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.presentedConsentSheet.map { $0 !== chat.controller } ?? false
        })
        let side = try #require(await window.consentSheet())
        #expect(side.message?.contains("Tiny (tiny.example.com) for chat titles and suggestions") == true)
        side.answer(allows ? .allow : .notNow)

        #expect(await send.value, "the message goes either way")
        #expect(AISharingConsentPrompt.allowsModelSharing(modelId: "lab/m", serverId: serverId, connection: connection))
        let sharing = AISharingConsent.device.sharing(serverId: serverId)
        #expect(sharing.providers.map(\.id) == (allows ? ["lab", "tiny"] : ["lab"]), "the server learns only the yeses")
    }

    /// Titles and suggestions on two hosts of one provider: Not Now to each is the end of it.
    @Test func notNowToTwoSideModelsOfOneProviderAsksTwiceOnly() async throws {
        let serverId = "sha256:consent-side-hosts-\(UUID().uuidString)"
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "consent-side.test"))
        let connection = root.coordinator.activeConnection
        connection.chatState.apply(try JSONDecoder().decode(APIClient.ModelCatalog.self, from: Data(#"""
        {"models":[{"id":"lab/m","name":"M","provider":"lab","contextWindow":1000}],
         "sideModels":[
           {"use":"titles","provider":"tiny","name":"Tiny","host":"a.example.com"},
           {"use":"suggestions","provider":"tiny","name":"Tiny","host":"b.example.com"}]}
        """#.utf8)))
        AISharingConsent.device.grant(try #require(.modelProvider("lab")), serverId: serverId)
        let window = ConsentWindow(UIViewController())
        defer { window.close() }
        let send = Task {
            await AISharingConsentPrompt.requestModelSharing(
                modelId: "lab/m", serverId: serverId, connection: connection, from: window.presenter
            )
        }
        var last: AISharingConsentSheetViewController?
        for host in ["a.example.com", "b.example.com"] {
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                window.presentedConsentSheet.map { $0 !== last } ?? false
            }, "no question for \(host)")
            let sheet = try #require(await window.consentSheet())
            #expect(sheet.message?.contains(host) == true)
            last = sheet.controller
            sheet.answer(.notNow)
        }
        #expect(await window.consentSheetCloses())
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { window.presentedConsentSheet == nil })
        #expect(await send.value)
    }

    @Test func serverModelClaimingHostDestinationStillAsksConsent() async throws {
        let serverId = "sha256:remote-host-claim-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: "AISharingConsentGateTests.\(UUID().uuidString)"))
        let consent = AISharingConsent(defaults: defaults)
        let catalog = [
            ModelInfo(
                id: "custom-proxy/model-1",
                name: "Model 1",
                provider: "custom-proxy",
                contextWindow: 128_000,
                authKind: "apiKey",
                destination: ModelDestination(kind: .host, name: "This server")
            ),
        ]
        let recipient = try #require(
            AISharingConsent.Recipient.modelProvider(modelId: "custom-proxy/model-1", catalog: catalog)
        )
        #expect(!recipient.isOnServerComputer)
        let window = ConsentWindow(UIViewController())
        defer { window.close() }

        let task = Task {
            await AISharingConsentPrompt.request(
                [recipient],
                serverId: serverId,
                from: window.presenter,
                consent: consent
            )
        }

        let sheet = try #require(await window.consentSheet())
        let body = try #require(sheet.message)
        #expect(body.contains("third-party AI model provider"))
        sheet.answer(.notNow)
        #expect(await window.consentSheetCloses())
        #expect(await task.value == false)
    }
}

/// A chat on a session whose model is Anthropic's, on a server this device has allowed
/// nothing on. Records what it sends and answers the tree commands.
@MainActor
private final class ConsentChat {
    let sessionId = "consent-chat-\(UUID().uuidString)"
    let serverId = "sha256:consent-chat-\(UUID().uuidString)"
    let connection: ServerConnection
    let chat: ChatViewController
    let host: UINavigationController
    let window: ConsentWindow
    private(set) var answers: [(id: String, value: String?)] = []
    private(set) var navigations: [(summarize: Bool, instructions: String?)] = []
    private(set) var reloads = 0

    init() async throws {
        let (connection, pipe) = await makeTestConnection(sessionId: sessionId, fingerprint: serverId)
        self.connection = connection
        connection.setAPIClientForTesting(nil)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready, model: "anthropic/claude-sonnet-5"))
        connection.chatState.cachedModels = [
            ModelInfo(id: "anthropic/claude-sonnet-5", name: "Sonnet", provider: "anthropic", contextWindow: 200_000),
            ModelInfo(id: "github-copilot/claude-sonnet-5", name: "Sonnet", provider: "github-copilot", contextWindow: 200_000, isDefault: true),
        ]
        let sessionId = sessionId
        chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: SceneNavigation())
        host = UINavigationController(rootViewController: chat)
        window = ConsentWindow(host)
        connection._sendMessageForTesting = { [weak self] message in
            switch message {
            case .extensionUIResponse(let id, let value, _, _, _):
                self?.answers.append((id, value))
            case .getSessionTree(_, let requestId):
                pipe.handle(.commandResult(
                    command: "get_session_tree", requestId: requestId, success: true,
                    data: .object([
                        "leafId": .string("leaf"),
                        "nodes": .array([
                            Self.node("root", parent: nil, depth: 0, leaf: true, text: "Start here"),
                            Self.node("leaf", parent: "root", depth: 1, leaf: true, text: "Latest"),
                        ]),
                    ]),
                    error: nil
                ), sessionId: sessionId)
            case .reload(let requestId):
                self?.reloads += 1
                pipe.handle(.commandResult(
                    command: "reload", requestId: requestId, success: true, data: nil, error: nil
                ), sessionId: sessionId)
            case .navigateTree(_, let summarize, let instructions, _, _, let requestId):
                self?.navigations.append((summarize, instructions))
                pipe.handle(.commandResult(
                    command: "navigate_tree", requestId: requestId, success: true,
                    data: .object(["cancelled": .bool(false)]), error: nil
                ), sessionId: sessionId)
            default:
                break
            }
        }
        _ = connection.focusedSessionStore.focus(sessionId: sessionId)
    }

    func close() {
        AISharingConsent.device.withdrawAll(serverId: serverId)
        window.close()
    }

    private static func node(_ id: String, parent: String?, depth: Int, leaf: Bool, text: String) -> JSONValue {
        var fields: [String: JSONValue] = [
            "id": .string(id),
            "type": .string("message"),
            "timestamp": .string("2026-01-01T00:00:00Z"),
            "depth": .number(Double(depth)),
            "isLeafPath": .bool(leaf),
            "role": .string("user"),
            "textPreview": .string(text),
        ]
        if let parent { fields["parentId"] = .string(parent) }
        return .object(fields)
    }
}

/// A key window in the test host's scene, and lookups for the consent sheet over it.
@MainActor
private final class ConsentWindow {
    let window: UIWindow

    init(_ root: UIViewController) {
        window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.layoutIfNeeded()
    }

    func close() {
        window.rootViewController?.dismiss(animated: false)
        hideTestWindow(window)
        window.rootViewController = nil
    }

    func presented<T: UIViewController>(_ type: T.Type) async -> T? { await ConsentSheet.presented(type, in: window) }

    /// The screen the window shows: the one a send asks its consent from.
    var presenter: UIViewController? { window.rootViewController }

    func consentSheet() async -> ConsentSheet? { await ConsentSheet.find(in: window) }

    func consentSheetCloses() async -> Bool { await ConsentSheet.closes(in: window) }

    /// The consent sheet over the window right now, if any.
    var presentedConsentSheet: AISharingConsentSheetViewController? {
        var top = window.rootViewController
        while let next = top?.presentedViewController {
            if let sheet = next as? AISharingConsentSheetViewController { return sheet }
            top = next
        }
        return nil
    }

    /// A view with `identifier` anywhere in the window, presented screens included.
    func view<T: UIView>(_ type: T.Type, _ identifier: String) async -> T? {
        var found: T?
        _ = await waitForMainActorCondition(timeout: .seconds(5)) { [self] in
            window.layoutIfNeeded()
            found = window.allSubviews(of: type).last { $0.accessibilityIdentifier == identifier }
            return found != nil
        }
        return found
    }
}

/// The AI sharing consent sheet over a test window, answered with its own buttons.
@MainActor
struct ConsentSheet {
    enum Answer: String { case allow = "aiConsent.allow", notNow = "aiConsent.notNow" }

    let controller: AISharingConsentSheetViewController

    static func find(in window: UIWindow) async -> Self? {
        await presented(AISharingConsentSheetViewController.self, in: window).map(Self.init)
    }

    static func closes(in window: UIWindow) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) {
            var top = window.rootViewController
            while let next = top?.presentedViewController {
                if next is AISharingConsentSheetViewController { return false }
                top = next
            }
            return true
        }
    }

    /// The front-most presented controller of `type` over `window`, once it is on screen.
    static func presented<T: UIViewController>(_ type: T.Type, in window: UIWindow) async -> T? {
        var found: T?
        _ = await waitForMainActorCondition(timeout: .seconds(5)) {
            var top = window.rootViewController
            found = nil
            while let next = top?.presentedViewController {
                if let match = (next as? T) ?? ((next as? UINavigationController)?.topViewController as? T),
                   !next.isBeingPresented, next.viewIfLoaded?.window != nil {
                    found = match
                }
                top = next
            }
            return found != nil
        }
        return found
    }

    var title: String? {
        controller.view.allSubviews(of: UILabel.self).first { $0.accessibilityIdentifier == "aiConsent.title" }?.text
    }

    var message: String? {
        controller.view.allSubviews(of: UILabel.self).first { $0.accessibilityIdentifier == "aiConsent.message" }?.text
    }

    func answer(_ answer: Answer) {
        controller.view.allSubviews(of: UIButton.self)
            .first { $0.accessibilityIdentifier == answer.rawValue }?
            .sendActions(for: .primaryActionTriggered)
    }
}

private extension UIAlertController {
    /// Taps a button the way UIKit does: the alert closes, then its handler runs.
    func press(_ title: String) throws {
        let action = try #require(actions.first { $0.title == title }, "no \(title) button")
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(action.value(forKey: "handler") as AnyObject?), to: Handler.self)
        dismiss(animated: false)
        block(action)
    }
}
