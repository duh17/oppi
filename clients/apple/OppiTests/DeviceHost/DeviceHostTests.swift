import Foundation
import PiDeviceKit
import Security
import Testing
import UIKit
@testable import Oppi

@Suite("Device Host")
@MainActor
struct DeviceHostTests {
    private struct NoopCatalogPersonalizer: DeviceModelCatalogPersonalizing {
        func allowedModelIds(for providerId: String) async -> Set<String>? { nil }
        func cachedAllowedModelIds(for providerId: String) async -> Set<String>? { nil }
        func clearCache(for providerId: String) async {}
    }

    @MainActor
    private struct Fixture {
        let rootDir: URL
        let storage: DeviceHostStorage
        let providerCredentialStore: KeychainDeviceProviderCredentialStore
        let runtime: ScriptedDeviceSessionRuntime
        let server: DeviceHostServer
        let transport: DeviceHostTransport
        let apiClient: APIClient

        init(
            rootDir: URL? = nil,
            displayName: String = "This iPhone",
            turnBuilder: (@Sendable (String) -> ScriptedDeviceSessionRuntime.ScriptedTurn)? = nil,
            modelCatalogPersonalizer: (any DeviceModelCatalogPersonalizing)? = nil
        ) throws {
            let rootDir = rootDir ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("oppi-device-host-test-\(UUID().uuidString)", isDirectory: true)
            let docs = rootDir.appendingPathComponent("Documents", isDirectory: true)
            let stores = rootDir.appendingPathComponent("AppSupport/stores", isDirectory: true)
            try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: true)

            let storage = DeviceHostStorage(workspacesRootURL: docs, storesRootURL: stores)
            let runtime = ScriptedDeviceSessionRuntime(turnBuilder: turnBuilder)
            let providerCredentialStore = KeychainDeviceProviderCredentialStore(
                service: "dev.chenda.Oppi.tests.device-host.\(rootDir.lastPathComponent)"
            )
            let server = DeviceHostServer(
                displayName: displayName,
                storage: storage,
                runtime: runtime,
                providerCredentialStore: providerCredentialStore,
                credentials: PiCredentialStore(backing: providerCredentialStore),
                modelCatalogPersonalizer: modelCatalogPersonalizer ?? NoopCatalogPersonalizer()
            )
            let transport = DeviceHostTransport(server: server)
            let baseURL = try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)"))
            let env = OppiClientEnvironment(baseURL: baseURL, bearerToken: DeviceHostIdentity.token)
            let apiClient = transport.makeAPIClient(environment: env)

            self.rootDir = rootDir
            self.storage = storage
            self.providerCredentialStore = providerCredentialStore
            self.runtime = runtime
            self.server = server
            self.transport = transport
            self.apiClient = apiClient
        }

        /// This fixture's host as the app's provision for `server`, on while `isEnabled`.
        func provision(
            _ server: PairedServer,
            isEnabled: @escaping @MainActor () -> Bool = { true }
        ) -> DeviceHostProvision {
            DeviceHostProvision(server: server, makeTransport: { [transport] in transport }, isEnabled: isEnabled)
        }

        func cleanup(removeFiles: Bool = true) async {
            await server.stop()
            await runtime.close()
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: providerCredentialStore.service,
                kSecAttrSynchronizable as String: false,
            ] as CFDictionary)
            if removeFiles {
                try? FileManager.default.removeItem(at: rootDir)
            }
        }
    }

    // MARK: - Route Subset Answered

    @Test("Answers the local session HTTP subset through real APIClient and URLProtocol")
    func answersLocalProtocolSubset() async throws {
        let fixture = try Fixture()
        do {
            let healthy = try await fixture.apiClient.health()
            #expect(healthy)

            let info = try await fixture.apiClient.serverInfo()
            #expect(info.name == "This iPhone")
            #expect(info.os == "ios")
            #expect(info.capabilities?.sessionStream?.version == 1)
            #expect(info.capabilities?.conversationStream?.version == 3)
            #expect(info.capabilities?.sessionEngines?.default == SessionEngine.durable.rawValue)
            #expect(info.capabilities?.sessionEngines?.engines == [SessionEngine.durable.rawValue])
            // Features stays strictly within the shared ServerFeature vocabulary; structural surfaces live in capabilities.surfaces.
            let allowedFeatureKeys = Set(ServerFeature.allCases.map(\.rawValue))
            #expect(Set((info.features ?? [:]).keys).isSubset(of: allowedFeatureKeys))
            #expect(info.capabilities?.surfaces == .init(
                version: 1,
                agents: false,
                extensions: true,
                pairingApprovals: false,
                git: false,
                serverSettings: false,
                piExtensions: false,
                reload: false,
                sessionSearch: false
            ))
            // No uploads: the app offers no attach, image paste, or file drop.
            #expect(info.uploadProtocol == nil)
            #expect(info.appCapabilities?.offersUploads == false)
            #expect(info.capabilities?.customEndpoints == .init(
                version: 1,
                apis: ["openai-completions", "anthropic-messages"]
            ))
            #expect(info.stats.modelCount == 0)

            // Models come from the mounted DeviceModelCatalog: empty until a provider key is stored.
            let models = try await fixture.apiClient.listModels()
            #expect(models.isEmpty)

            // Workspace catalog + skills + worktrees
            let catalog = try await fixture.apiClient.listWorkspaceCatalog(includeGitSummary: true)
            #expect(catalog.workspaces.count == 1)
            let workspace = try #require(catalog.workspaces.first)
            #expect(workspace.id == DeviceHostIdentity.defaultWorkspaceId)
            #expect(workspace.gitStatusEnabled == false)
            #expect(catalog.summaries?.first?.gitSummary?.isGitRepo == false)

            let skills = try await fixture.apiClient.listSkills()
            #expect(skills.isEmpty)

            let worktrees = try await fixture.apiClient.listWorkspaceWorktrees(workspaceId: workspace.id)
            #expect(worktrees.isEmpty)

            // Session store sits strictly outside the workspace folder.
            let workspaceFolder = try #require(await fixture.server.workspaceFolderURL(for: workspace.id))
            let storeURL = try #require(await fixture.server.sessionStoreURL(for: workspace.id))
            #expect(workspaceFolder.path.hasPrefix(fixture.storage.workspacesRootURL.path))
            #expect(!storeURL.path.hasPrefix(workspaceFolder.path))

            // Create, list, read, stop, and delete a durable session
            let created = try await fixture.apiClient.createWorkspaceSession(
                workspaceId: workspace.id,
                name: "Local Game",
                engine: .durable
            )
            #expect(created.session.engine == .durable)
            #expect(created.session.runtime == .oppi)
            #expect(created.session.workspaceId == workspace.id)
            #expect(created.session.name == "Local Game")

            let recent = try await fixture.apiClient.listRecentWorkspaceSessionSummaries()
            #expect(recent.map(\.id) == [created.session.id])
            let recentSummary = try #require(recent.first)
            #expect(abs(recentSummary.createdAt.timeIntervalSince(created.session.createdAt)) < 0.01)
            #expect(abs(recentSummary.lastActivity.timeIntervalSinceNow) < 60)

            let wsList = try await fixture.apiClient.getWorkspaceSessionList(
                workspace: workspace,
                since: Date().addingTimeInterval(-3600),
                until: Date().addingTimeInterval(3600)
            )
            #expect(wsList.sessionSummaries.map(\.id) == [created.session.id])
            #expect(wsList.importableSessions.isEmpty)
            #expect(wsList.attention.asks.isEmpty)
            #expect(wsList.archiveBuckets.isEmpty)

            // sinceMs/untilMs filter excludes sessions outside the window.
            let futureList = try await fixture.apiClient.getWorkspaceSessionList(
                workspace: workspace,
                since: Date().addingTimeInterval(3600),
                until: Date().addingTimeInterval(7200)
            )
            #expect(futureList.sessionSummaries.isEmpty)

            let record = try await fixture.apiClient.getSessionRecord(sessionId: created.session.id)
            #expect(record.id == created.session.id)

            let dialogs = try await fixture.apiClient.getSessionDialogs(sessionId: created.session.id)
            #expect(dialogs.dialogs.isEmpty)

            let tracePage = try await fixture.apiClient.getSessionTracePage(
                scope: .workspace(workspace.id),
                sessionId: created.session.id
            )
            #expect(tracePage.session.id == created.session.id)

            let events = try await fixture.apiClient.getSessionEvents(
                scope: .workspace(workspace.id),
                id: created.session.id,
                since: 0
            )
            #expect(events.catchUpComplete)
            #expect(events.live)

            // Classic engine create is refused with 409.
            do {
                _ = try await fixture.apiClient.createWorkspaceSession(
                    workspaceId: workspace.id,
                    engine: .classic
                )
                Issue.record("Expected 409 when requesting classic engine on durable-only device host")
            } catch let error as APIError {
                guard case .server(let status, _) = error else {
                    Issue.record("Expected APIError.server(409), got \(error)")
                    await fixture.cleanup()
                    return
                }
                #expect(status == 409)
            }

            // Workspace tools match the exact 6 tools registered by PiDeviceKit.
            #expect(workspace.tools == ["read", "write", "edit", "ls", "find", "grep"])

            // Create a second workspace and verify DELETE /workspaces/:wrongWid/sessions/:sid
            // returns 404 without deleting the session from its owning workspace.
            let otherWorkspace = try await fixture.apiClient.createWorkspace(
                CreateWorkspaceRequest(name: "Other Workspace")
            )
            do {
                try await fixture.apiClient.deleteSession(
                    scope: .workspace(otherWorkspace.id),
                    sessionId: created.session.id
                )
                Issue.record("Expected 404 when deleting a session under the wrong workspace ID")
            } catch let error as APIError {
                guard case .server(let status, _) = error else {
                    Issue.record("Expected APIError.server(404), got \(error)")
                    await fixture.cleanup()
                    return
                }
                #expect(status == 404)
            }
            #expect(try await fixture.apiClient.listRecentWorkspaceSessionSummaries().map(\.id) == [created.session.id])

            _ = try await fixture.apiClient.stopSession(scope: .workspace(workspace.id), sessionId: created.session.id)
            try await fixture.apiClient.deleteSession(scope: .workspace(workspace.id), sessionId: created.session.id)
            let afterDelete = try await fixture.apiClient.listRecentWorkspaceSessionSummaries()
            #expect(afterDelete.isEmpty)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Persists created workspaces across reopen and disambiguates colliding folder names")
    func persistsWorkspacesAndDisambiguatesFolders() async throws {
        let fixture = try Fixture()
        do {
            let createURL = try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces"))
            let firstResp = await fixture.server.handleHTTP(DeviceHostHTTPRequest(
                method: "POST",
                url: createURL,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"name":"a/b"}"#.utf8)
            ))
            #expect(firstResp.statusCode == 201)
            let secondResp = await fixture.server.handleHTTP(DeviceHostHTTPRequest(
                method: "POST",
                url: createURL,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"name":"a:b"}"#.utf8)
            ))
            #expect(secondResp.statusCode == 201)

            let catalogBefore = try await fixture.apiClient.listWorkspaceCatalog(includeGitSummary: false)
            #expect(catalogBefore.workspaces.count == 3)
            let mounts = Set(catalogBefore.workspaces.compactMap(\.hostMount))
            #expect(mounts.count == 3, "Expected distinct folder paths for colliding names: \(mounts)")

            await fixture.cleanup(removeFiles: false)

            // Reopen a fresh server over the same rootDir: created workspaces persist.
            let reopened = try Fixture(rootDir: fixture.rootDir)
            do {
                let catalogAfter = try await reopened.apiClient.listWorkspaceCatalog(includeGitSummary: false)
                #expect(catalogAfter.workspaces.map(\.name) == catalogBefore.workspaces.map(\.name))
                await reopened.cleanup()
            } catch {
                await reopened.cleanup()
                throw error
            }
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Serves confined workspace files, refuses symlinked-dir and dangling-symlink escapes, enforces size cap and SHA-256 ETag")
    func servesConfinedWorkspaceFilesAndRefusesEscape() async throws {
        let fixture = try Fixture()
        do {
            let workspaceId = DeviceHostIdentity.defaultWorkspaceId
            let folder = try #require(await fixture.server.workspaceFolderURL(for: workspaceId))
            let fileURL = folder.appendingPathComponent("hello.txt")
            try Data("hello from device".utf8).write(to: fileURL)

            let subDir = folder.appendingPathComponent("src", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            try Data("export const x = 1;\n".utf8).write(to: subDir.appendingPathComponent("main.js"))

            // Outside directory & secret beside the workspace folder
            let outsideDir = fixture.rootDir.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            let secretURL = outsideDir.appendingPathComponent("secret.txt")
            try Data("top-secret".utf8).write(to: secretURL)
            try FileManager.default.createSymbolicLink(
                at: folder.appendingPathComponent("escape.txt"),
                withDestinationURL: secretURL
            )
            try FileManager.default.createSymbolicLink(
                at: folder.appendingPathComponent("symlinkDir"),
                withDestinationURL: outsideDir
            )
            try FileManager.default.createSymbolicLink(
                at: folder.appendingPathComponent("dangling"),
                withDestinationURL: outsideDir.appendingPathComponent("nonexistent.txt")
            )

            // Direct confinement checks: symlinked-dir non-existent target and dangling symlink MUST be refused.
            #expect(throws: DeviceHostStorage.PathError.outsideWorkspace) {
                _ = try DeviceHostStorage.confinedURL(relativePath: "symlinkDir/new.txt", within: folder)
            }
            #expect(throws: DeviceHostStorage.PathError.outsideWorkspace) {
                _ = try DeviceHostStorage.confinedURL(relativePath: "symlinkDir/nested/deep.txt", within: folder)
            }
            #expect(throws: DeviceHostStorage.PathError.outsideWorkspace) {
                _ = try DeviceHostStorage.confinedURL(relativePath: "dangling", within: folder)
            }
            #expect(throws: DeviceHostStorage.PathError.outsideWorkspace) {
                _ = try DeviceHostStorage.confinedURL(relativePath: "../outside/secret.txt", within: folder)
            }
            // Non-existent path inside a real subdirectory stays confined and succeeds.
            let validNew = try DeviceHostStorage.confinedURL(relativePath: "src/new-file.js", within: folder)
            #expect(validNew.lastPathComponent == "new-file.js")

            // Directory listing
            let listing = try await fixture.apiClient.listWorkspaceDirectory(workspaceId: workspaceId)
            #expect(listing.entries.contains { $0.name == "src" && $0.isDirectory })
            #expect(listing.entries.contains { $0.name == "hello.txt" && !$0.isDirectory })

            // File index + conditional 304 + same-length rename changes SHA-256 ETag!
            try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
            let indexRead1 = try await fixture.apiClient.fetchFileIndex(workspaceId: workspaceId)
            guard case .modified(let index1, let version1) = indexRead1 else {
                Issue.record("Expected modified file index on initial read")
                await fixture.cleanup()
                return
            }
            #expect(index1.paths.contains("a.txt"))
            let cachedRead = try await fixture.apiClient.fetchFileIndex(workspaceId: workspaceId, holding: version1)
            if case .notModified = cachedRead {} else {
                Issue.record("Expected 304 Not Modified for unchanged file index")
            }

            try FileManager.default.moveItem(
                at: folder.appendingPathComponent("a.txt"),
                to: folder.appendingPathComponent("b.txt")
            )
            let renamedRead = try await fixture.apiClient.fetchFileIndex(workspaceId: workspaceId, holding: version1)
            if case .modified(let index2, let version2) = renamedRead {
                #expect(index2.paths.contains("b.txt"))
                #expect(!index2.paths.contains("a.txt"))
                #expect(version2 != version1)
            } else {
                Issue.record("Expected 200 with new SHA-256 ETag after same-length rename")
            }

            // Read size cap rejects oversized files before loading into memory.
            #expect(throws: DeviceHostStorage.PathError.fileTooLarge(maxBytes: 4)) {
                _ = try DeviceHostStorage.readFile(relativePath: "hello.txt", within: folder, maxBytes: 4)
            }
            #expect(throws: DeviceHostStorage.PathError.isDirectory) {
                _ = try DeviceHostStorage.readFile(relativePath: "src", within: folder)
            }
            #expect(throws: DeviceHostStorage.PathError.notFound) {
                _ = try DeviceHostStorage.readFile(relativePath: "missing.txt", within: folder)
            }

            // A workspace folder replaced by a symlink (e.g. pointing at storesRootURL) MUST be refused.
            let symlinkWorkspaceURL = fixture.storage.workspaceURL(folderName: "EvilLink")
            try FileManager.default.createSymbolicLink(
                at: symlinkWorkspaceURL,
                withDestinationURL: fixture.storage.storesRootURL
            )
            #expect(throws: DeviceHostStorage.PathError.outsideWorkspace) {
                try fixture.storage.verifyWorkspaceDirectory(symlinkWorkspaceURL)
            }
            #expect(throws: DeviceHostStorage.PathError.outsideWorkspace) {
                _ = try fixture.storage.ensureDirectories(workspaceFolderName: "EvilLink")
            }
            // Also verify a regular file in place of a workspace folder is refused.
            let fileWorkspaceURL = fixture.storage.workspaceURL(folderName: "NotADir")
            try Data("nope".utf8).write(to: fileWorkspaceURL)
            #expect(throws: DeviceHostStorage.PathError.outsideWorkspace) {
                try fixture.storage.verifyWorkspaceDirectory(fileWorkspaceURL)
            }

            // File bytes + HEAD + conditional 304
            let head = try await fixture.apiClient.currentFileHead(
                .workspace(workspaceId: workspaceId, worktreeId: nil),
                path: "hello.txt"
            )
            #expect(head?.byteCount == 17)

            let fileRead = try await fixture.apiClient.currentFileRead(
                .workspace(workspaceId: workspaceId, worktreeId: nil),
                path: "hello.txt"
            )
            guard case .modified(let data, let fileVersion) = fileRead else {
                Issue.record("Expected modified file read")
                await fixture.cleanup()
                return
            }
            #expect(String(data: data, encoding: .utf8) == "hello from device")

            let unchangedFile = try await fixture.apiClient.currentFileRead(
                .workspace(workspaceId: workspaceId, worktreeId: nil),
                path: "hello.txt",
                holding: fileVersion
            )
            if case .notModified = unchangedFile {} else {
                Issue.record("Expected 304 Not Modified for unchanged file")
            }

            // Traversal via .. and symlink escape must be refused with 403 over HTTP too.
            for badPath in ["../outside/secret.txt", "escape.txt", "symlinkDir/secret.txt", "dangling"] {
                do {
                    _ = try await fixture.apiClient.browseWorkspaceFile(workspaceId: workspaceId, path: badPath)
                    Issue.record("Expected 403 for \(badPath)")
                } catch let error as APIError {
                    guard case .server(let status, _) = error else {
                        Issue.record("Expected APIError.server(403) for \(badPath), got \(error)")
                        continue
                    }
                    #expect(status == 403)
                }
            }
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Stopping the host closes the provider host and tears down its runtime")
    func stopClosesProviderHost() async throws {
        let fixture = try Fixture()
        do {
            // Starts the provider-auth JS runtime without binding the shared OAuth loopback port.
            _ = try await fixture.apiClient.listProviderAuthStatus()
            let providerRuntime = try await fixture.server.providerHost.runtime()

            await fixture.server.stop()

            await #expect(throws: CancellationError.self) {
                _ = try await fixture.server.providerHost.runtime()
            }
            var tornDown = false
            do {
                _ = try await providerRuntime.call("hostRequest", #"{"method":"GET","path":"/provider-auth/status"}"#)
            } catch PiRuntime.Failure.tornDown {
                tornDown = true
            }
            #expect(tornDown, "the provider runtime was torn down when the host stopped")
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Provider auth status, API key, bundled pi-ai models, modelCount, and percent-encoded paths")
    func providerAuthAndModelsThroughHandlers() async throws {
        let fixture = try Fixture()
        do {
            let initial = try await fixture.apiClient.listProviderAuthStatus()
            #expect(initial.map(\.id) == ["anthropic", "openai", "openrouter"])
            #expect(initial.allSatisfy { $0.supportsApiKey })
            #expect(initial.allSatisfy { !$0.authenticated })
            // Sign in with ChatGPT is the one sign-in on this device, and the page opens here.
            #expect(initial.filter { $0.oauth != nil }.map(\.id) == ["openai"])
            let chatGPT = try #require(initial.first { $0.id == "openai" }?.oauth)
            #expect(chatGPT.supportsServerBrowserLaunch == false)
            #expect(chatGPT.phoneLoopbackCallback == true)
            #expect(chatGPT.presentation?.actionTitle == "Continue with ChatGPT")
            #expect(chatGPT.presentation?.planLabel == "Using ChatGPT plan")
            #expect(chatGPT.presentation?.manageUsageUrl == "https://chatgpt.com/settings/usage")
            let anthropicInitial = try #require(initial.first { $0.id == "anthropic" })
            let openRouterInitial = try #require(initial.first { $0.id == "openrouter" })
            #expect(anthropicInitial.destination == ModelDestination(kind: .cloud, name: "Anthropic"))
            #expect(openRouterInitial.destination == ModelDestination(
                kind: .cloud,
                name: "OpenRouter",
                forwardsTo: .modelHost
            ))
            #expect(try await fixture.apiClient.listModels().isEmpty)

            try await fixture.apiClient.setProviderAPIKey(providerId: "anthropic", key: "sk-ant-test-0000")

            let authenticated = try await fixture.apiClient.listProviderAuthStatus()
            let anthropicAuth = try #require(authenticated.first { $0.id == "anthropic" })
            #expect(anthropicAuth.authenticated == true)
            #expect(anthropicAuth.credentialType == .apiKey)

            let models = try await fixture.apiClient.listModels()
            let bundled = try PiDeviceCatalog.anthropicModels()
            #expect(models.count == bundled.count)
            #expect(models.count >= 10)
            #expect(models.allSatisfy { $0.provider == "anthropic" })
            #expect(models.allSatisfy { $0.authKind == "apiKey" })
            #expect(models.allSatisfy {
                $0.destination == ModelDestination(kind: .cloud, name: "Anthropic")
            })
            #expect(models.contains {
                $0.id == "anthropic/\(PiDeviceCatalog.defaultAnthropicModelId)" && $0.isDefault
            })

            // /server/info stats.modelCount reflects the live catalog count once a key is stored.
            let info = try await fixture.apiClient.serverInfo()
            #expect(info.stats.modelCount == models.count)

            // /server/provider-quotas answers with an empty provider list (matching a server
            // whose providers report no usage) so the Providers page shows "Usage not reported
            // by this provider" instead of a load failure.
            let quotas = try await fixture.apiClient.fetchProviderQuotas()
            #expect(quotas.providers.isEmpty)
            #expect(quotas.fetchedAt > 0)

            // Percent-encoded provider IDs are decoded exactly once: `%2520` decodes to `%20`
            // (not double-decoded to `" "`), and `%2F` stays in a single segment rather than
            // splitting the path.
            final class RecordingCredentialStore: DeviceProviderCredentialStoring, @unchecked Sendable {
                private let lock = NSLock()
                private var deletedIds: [String] = []

                var recordedDeletes: [String] { lock.withLock { deletedIds } }
                func list() throws -> [DeviceProviderCredentialMetadata] { [] }
                func read(for providerId: String) throws -> DeviceProviderCredential? { nil }
                func save(_ credential: DeviceProviderCredential, for providerId: String) throws {}
                func delete(for providerId: String) throws {
                    lock.withLock { deletedIds.append(providerId) }
                }
            }
            let recordingStore = RecordingCredentialStore()
            let recordingServer = DeviceHostServer(
                storage: fixture.storage,
                runtime: ScriptedDeviceSessionRuntime(),
                providerCredentialStore: recordingStore,
                credentials: PiCredentialStore(backing: recordingStore)
            )
            let doubleEncodedURL = try #require(URL(
                string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/provider-auth/foo%2520bar"
            ))
            let doubleEncodedResp = await recordingServer.handleHTTP(DeviceHostHTTPRequest(
                method: "DELETE",
                url: doubleEncodedURL,
                headers: [:],
                body: nil
            ))
            #expect(doubleEncodedResp.statusCode == 200)
            #expect(recordingStore.recordedDeletes == ["foo%20bar"])
            await recordingServer.stop()

            // Anthropic offers no sign-in on this device, so its flows are refused cleanly (404).
            do {
                _ = try await fixture.apiClient.startProviderAuthFlow(providerId: "anthropic")
                Issue.record("Expected 404 for provider auth flow")
            } catch let error as APIError {
                guard case .server(let status, _) = error else {
                    Issue.record("Expected APIError.server(404), got \(error)")
                    await fixture.cleanup()
                    return
                }
                #expect(status == 404)
            }

            try await fixture.apiClient.removeProviderCredential(providerId: "anthropic")
            #expect(try await fixture.apiClient.listProviderAuthStatus().allSatisfy { !$0.authenticated })
            #expect(try await fixture.apiClient.listModels().isEmpty)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    /// `/models` still comes from Swift (`PiDeviceCatalogModelSource`), `/provider-auth/status` from the JS host:
    /// the built-in providers and where they send text must agree.
    @Test("Built-in model catalog providers match the JS provider host's status rows")
    func builtInCatalogProvidersMatchProviderHost() async throws {
        let fixture = try Fixture()
        do {
            let statuses = try await fixture.apiClient.listProviderAuthStatus()
            let builtIns = try await PiDeviceCatalogModelSource().supportedProviders()
            #expect(builtIns.map(\.id) == PiDeviceCatalog.builtInProviderIds)
            #expect(statuses.map(\.id) == builtIns.map(\.id).sorted())
            for descriptor in builtIns {
                let status = try #require(statuses.first { $0.id == descriptor.id })
                #expect(status.destination == descriptor.destination, "\(descriptor.id)")
            }
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("A keyless custom endpoint is connected in provider status and takes an optional API key")
    func keylessCustomEndpointStatusThroughProviderHost() async throws {
        let fixture = try Fixture()
        do {
            // The host runtime starts before the endpoint exists, so the change reaches it live.
            _ = try await fixture.apiClient.listProviderAuthStatus()
            _ = try await fixture.apiClient.putModelEndpoint(id: "mac-studio-omlx", request: PutModelEndpointRequest(
                name: "Mac Studio oMLX",
                api: .openAICompletions,
                baseUrl: "https://mac-studio.example.ts.net:8444/v1",
                models: [ModelEndpointModel(id: "qwen4-35b-a3b", name: "Qwen4 35B A3B", contextWindow: 131_072, reasoning: true)]
            ))
            let status = try #require(try await fixture.apiClient.listProviderAuthStatus().first { $0.id == "mac-studio-omlx" })
            #expect(status.name == "Mac Studio oMLX")
            #expect(status.authenticated == true)
            #expect(status.supportsApiKey == true)
            #expect(status.credentialType == nil)
            #expect(status.destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))

            try await fixture.apiClient.setProviderAPIKey(providerId: "mac-studio-omlx", key: "sk-optional-key")
            let keyed = try await fixture.apiClient.listProviderAuthStatus().first { $0.id == "mac-studio-omlx" }
            #expect(keyed?.credentialType == .apiKey)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("OpenRouter key personalizes /models through DeviceHostServer and exposes destination")
    func openRouterKeyPersonalizesCatalogThroughDeviceHost() async throws {
        struct StubPersonalizer: DeviceModelCatalogPersonalizing {
            let allowed: Set<String>
            func allowedModelIds(for providerId: String) async -> Set<String>? {
                providerId == "openrouter" ? allowed : nil
            }
            func cachedAllowedModelIds(for providerId: String) async -> Set<String>? {
                providerId == "openrouter" ? allowed : nil
            }
            func clearCache(for providerId: String) async {}
        }

        let targetId = "~deepseek/deepseek-flash-latest"
        let fixture = try Fixture(modelCatalogPersonalizer: StubPersonalizer(allowed: [targetId]))
        do {
            try await fixture.apiClient.setProviderAPIKey(providerId: "openrouter", key: "sk-or-v1-host-test")
            let models = try await fixture.apiClient.listModels()
            #expect(models.map(\.id) == ["openrouter/\(targetId)"])
            #expect(models.first?.provider == "openrouter")
            #expect(models.first?.destination == ModelDestination(
                kind: .cloud,
                name: "OpenRouter",
                forwardsTo: .modelHost
            ))
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Saving OpenRouter API key returns without waiting for /models/user refresh and session creation picks fixed Sonnet default")
    func openRouterKeySaveIsDetachedAndSessionCreationUsesFixedDefault() async throws {
        actor GatedPersonalizer: DeviceModelCatalogPersonalizing {
            private var allowGate: CheckedContinuation<Void, Never>?
            private var released = false
            private var started = false
            private var startedWaiters: [CheckedContinuation<Void, Never>] = []
            private var completed = false
            private var completedWaiters: [CheckedContinuation<Void, Never>] = []
            private var allowedCalls = 0

            func waitUntilFetchStarts() async {
                if started { return }
                await withCheckedContinuation { startedWaiters.append($0) }
            }

            func releaseGate() {
                released = true
                allowGate?.resume()
                allowGate = nil
            }

            func waitUntilFetchCompletes() async {
                if completed { return }
                await withCheckedContinuation { completedWaiters.append($0) }
            }

            func callCount() -> Int { allowedCalls }

            func allowedModelIds(for providerId: String) async -> Set<String>? {
                guard providerId == "openrouter" else { return nil }
                allowedCalls += 1
                started = true
                for waiter in startedWaiters { waiter.resume() }
                startedWaiters.removeAll()
                if !released {
                    await withCheckedContinuation { allowGate = $0 }
                }
                completed = true
                for waiter in completedWaiters { waiter.resume() }
                completedWaiters.removeAll()
                return Set([PiDeviceCatalog.defaultOpenRouterModelId])
            }

            func cachedAllowedModelIds(for providerId: String) async -> Set<String>? {
                guard providerId == "openrouter", completed else { return nil }
                return Set([PiDeviceCatalog.defaultOpenRouterModelId])
            }

            func clearCache(for providerId: String) async {}
        }

        let personalizer = GatedPersonalizer()
        let fixture = try Fixture(modelCatalogPersonalizer: personalizer)
        do {
            // 1. Saving the API key returns immediately while the detached /models/user fetch is still blocked.
            try await fixture.apiClient.setProviderAPIKey(providerId: "openrouter", key: "sk-or-v1-detached-test")
            await personalizer.waitUntilFetchStarts()

            // 2. Creating a session without an explicit model picks the fixed Anthropic Sonnet default
            //    (not a `~...-latest` alias) and never blocks on the stalled /models/user refresh.
            let created = try await fixture.apiClient.createWorkspaceSession(
                workspaceId: DeviceHostIdentity.defaultWorkspaceId,
                name: "OpenRouter Default Test"
            )
            #expect(created.session.model == "openrouter/\(PiDeviceCatalog.defaultOpenRouterModelId)")
            #expect(created.session.model?.contains("~") == false)
            #expect(await personalizer.callCount() == 1)

            // 3. Releasing the gate lets the background refresh finish cleanly.
            await personalizer.releaseGate()
            await personalizer.waitUntilFetchCompletes()
            await fixture.cleanup()
        } catch {
            await personalizer.releaseGate()
            await fixture.cleanup()
            throw error
        }
    }

    // MARK: - Wire Protocol & SessionSummary

    @Test("SessionSummary.encode omits pendingAskCount unless hasPendingAskCount is true")
    func sessionSummaryRoundTripsHasPendingAskCount() throws {
        let baseSession = Session(
            id: "s-1",
            workspaceId: "w-1",
            workspaceName: "Workspace",
            status: .ready,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastActivity: Date(timeIntervalSince1970: 1_700_000_000),
            model: "anthropic/claude-sonnet-5-5",
            messageCount: 1,
            tokens: TokenUsage(input: 10, output: 20),
            cost: 0.01,
            runtime: .oppi,
            engine: .durable
        )

        let withoutAsk = SessionSummary(from: baseSession)
        #expect(!withoutAsk.hasPendingAskCount)
        let encodedWithout = try JSONEncoder().encode(withoutAsk)
        let jsonWithout = try JSONDecoder().decode(JSONValue.self, from: encodedWithout)
        #expect(jsonWithout.objectValue?["pendingAskCount"] == nil)
        let decodedWithout = try JSONDecoder().decode(SessionSummary.self, from: encodedWithout)
        #expect(!decodedWithout.hasPendingAskCount)

        var jsonWithAskObj = try #require(jsonWithout.objectValue)
        jsonWithAskObj["pendingAskCount"] = .number(2)
        let decodedWithInput = try JSONDecoder().decode(
            SessionSummary.self,
            from: try JSONEncoder().encode(JSONValue.object(jsonWithAskObj))
        )
        #expect(decodedWithInput.hasPendingAskCount)
        let encodedWith = try JSONEncoder().encode(decodedWithInput)
        let decodedWith = try JSONDecoder().decode(SessionSummary.self, from: encodedWith)
        #expect(decodedWith.hasPendingAskCount)
        #expect(decodedWith.pendingAskCount == 2)
    }

    // MARK: - Unknown & Server-Only Routes Refused

    @Test("Refuses unknown and server-only routes instead of stubbing them")
    func refusesUnknownAndServerOnlyRoutes() async throws {
        let fixture = try Fixture()
        do {
            let refusedRoutes: [(method: String, path: String)] = [
                ("GET", "/agents"),
                ("GET", "/schedules"),
                ("GET", "/mcp/scopes/global/servers"),
                ("POST", "/server/resources/extensions/reload"),
                ("GET", "/provider-auth/providers"),
                ("GET", "/auth/pairing-approvals"),
                ("GET", "/pins"),
                ("GET", "/media/v1/streams"),
                ("POST", "/speech"),
                ("GET", "/files/current?origin=host&path=/etc/passwd"),
                ("GET", "/files/current?origin=pi&path=SYSTEM.md"),
                ("GET", "/workspaces/local-workspace/git/status"),
                ("GET", "/server/features"),
                ("PUT", "/me/push-registration"),
                ("GET", "/does/not/exist"),
            ]

            for route in refusedRoutes {
                let url = try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)\(route.path)"))
                let response = await fixture.server.handleHTTP(DeviceHostHTTPRequest(
                    method: route.method,
                    url: url,
                    headers: [:],
                    body: nil
                ))
                #expect(response.statusCode == 404, "Expected 404 for \(route.method) \(route.path), got \(response.statusCode)")
            }

            // Unsupported WebSocket paths are refused.
            let dictationURL = try #require(URL(string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/dictation/stream"))
            let accepted = await fixture.server.connectWebSocket(id: UUID(), url: dictationURL) { _ in }
            #expect(!accepted)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    // MARK: - Pi-Durable View Event Mapping

    @Test("Maps pi-durable view run start, empty pi.live completion, folded fast failures, and streaming tool calls")
    func mapsPiDurableViewLifecycleAndProjections() throws {
        var mapper = DeviceHostEventMapper()
        let session = Session(
            id: "local-1",
            workspaceId: DeviceHostIdentity.defaultWorkspaceId,
            workspaceName: "Workspace",
            status: .ready,
            createdAt: Date(),
            lastActivity: Date(),
            model: "anthropic/\(PiDeviceCatalog.defaultAnthropicModelId)",
            messageCount: 0,
            tokens: TokenUsage(input: 0, output: 0),
            cost: 0,
            runtime: .oppi,
            engine: .durable
        )
        mapper.seedSession(sessionId: session.id, conversationId: 1)

        var replica = ConversationReplica()
        try replica.apply(.snapshot(ConversationStreamSnapshot(
            conversationId: 1,
            head: 0,
            hasOlder: false,
            entries: [],
            docs: ["pi.live": .object([:])]
        )))
        var liveProjector = ConversationLiveProjector()

        func decodeServerMessage(_ value: JSONValue) throws -> ServerMessage {
            let data = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(ServerMessage.self, from: data)
        }

        func decodeAppEvent(_ value: JSONValue) throws -> AppEventMessage {
            let data = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(AppEventMessage.self, from: data)
        }

        // 1. Diagnostic events are ignored.
        let diagOut = mapper.map(
            DeviceRuntimeEvent(sessionId: session.id, name: "first-partial", json: #"{"at":42.5}"#),
            session: session,
            conversationId: 1
        )
        #expect(diagOut.sessionFrames.isEmpty)

        // 2. View starting a run with a streaming partialJson toolCall (`grep` + `ls` + `find`)
        let startViewJSON = #"{"docs":{"pi.live":{"run":{"taskId":9,"inputs":[1]},"generation":{"attempt":1,"message":{"role":"assistant","api":"anthropic-messages","provider":"anthropic","content":[{"type":"thinking","thinking":"Searching...","thinkingSignature":"sig-secret"},{"type":"toolCall","id":"c-grep","name":"grep","partialJson":"{\"pattern\":\"TODO\",\"path\":\"src\",\"glob\":\"*.swift\"}"},{"type":"toolCall","id":"c-ls","name":"ls","arguments":{"path":"src"}},{"type":"toolCall","id":"c-find","name":"find","arguments":{"pattern":"*.html","path":"."}}],"timestamp":1700000000100,"stopReason":"pending"}}},"pi.inbox":{"items":[{"id":2,"mode":"steer","content":"hurry"}]}}}"#
        let startOut = mapper.map(
            DeviceRuntimeEvent(sessionId: session.id, name: "view", json: startViewJSON),
            session: session,
            conversationId: 1,
            nowMs: 1_700_000_000_100
        )
        let startMessages = try startOut.sessionFrames.map(decodeServerMessage)
        #expect(startMessages.contains { if case .agentStart = $0 { return true }; return false })
        #expect(startMessages.contains { if case .state(let s) = $0 { return s.status == .busy }; return false })
        for case .conversationStream(let conv) in startMessages {
            try replica.apply(conv)
        }
        let liveDoc = try #require(replica.docs["pi.live"]?.objectValue)
        let genMsg = try #require(liveDoc["generation"]?.objectValue?["message"]?.objectValue)
        // Replay metadata and raw partialJson are stripped; arguments resolved.
        #expect(genMsg["api"] == nil)
        #expect(genMsg["provider"] == nil)
        let genBlocks = try #require(genMsg["content"]?.arrayValue)
        #expect(genBlocks[0].objectValue?["thinkingSignature"] == nil)
        #expect(genBlocks[1].objectValue?["partialJson"] == nil)
        #expect(genBlocks[1].objectValue?["arguments"]?.objectValue?["pattern"]?.stringValue == "TODO")

        let liveToolCalls = try #require(liveDoc["toolCalls"]?.objectValue)
        #expect(Self.segmentsText(liveToolCalls["c-grep"]) == "grep /TODO/ in src (*.swift)")
        #expect(Self.segmentsText(liveToolCalls["c-ls"]) == "ls src")
        #expect(Self.segmentsText(liveToolCalls["c-find"]) == "find *.html in .")

        // Live projector sees running tail and inbox queue projection.
        #expect(liveProjector.tail(from: replica.docs["pi.live"]).isRunning)
        let inbox = try #require(replica.docs["pi.inbox"]?.objectValue)
        #expect(inbox["steering"]?.arrayValue?.first?.objectValue?["message"]?.stringValue == "hurry")

        // 3. View with empty `pi.live: {}` ends the run (Host Blocker #2)!
        let endOut = mapper.map(
            DeviceRuntimeEvent(sessionId: session.id, name: "view", json: #"{"docs":{"pi.live":{}}}"#),
            session: session,
            conversationId: 1,
            nowMs: 1_700_000_000_500
        )
        let endMessages = try endOut.sessionFrames.map(decodeServerMessage)
        #expect(endMessages.contains { if case .agentEnd = $0 { return true }; return false })
        #expect(endMessages.contains { if case .agentSettled = $0 { return true }; return false })
        #expect(endMessages.contains { if case .state(let s) = $0 { return s.status == .ready }; return false })
        let endAppEvents = try endOut.appEvents.map(decodeAppEvent)
        #expect(endAppEvents.contains {
            if case .sessionSummary(_, _, _, let summary) = $0 { return summary.status == .ready }
            return false
        })
        for case .conversationStream(let conv) in endMessages {
            try replica.apply(conv)
        }
        #expect(!liveProjector.tail(from: replica.docs["pi.live"]).isRunning)

        // 4. Folded fast failure (`wasRunning == false && nowRunning == false` with `runFailure`) surfaces error + settlement!
        let foldedFailureJSON = #"{"docs":{"pi.live":{"runFailure":{"taskId":42,"reason":"no_api_key","detail":"No API key configured for anthropic"}}}}"#
        let failOut = mapper.map(
            DeviceRuntimeEvent(sessionId: session.id, name: "view", json: foldedFailureJSON),
            session: session,
            conversationId: 1,
            nowMs: 1_700_000_000_900
        )
        let failMessages = try failOut.sessionFrames.map(decodeServerMessage)
        #expect(failMessages.contains {
            if case .error(let msg, let code, _) = $0 {
                return msg.contains("No API key") && code == "no_api_key"
            }
            return false
        })
        #expect(failMessages.contains { if case .agentEnd = $0 { return true }; return false })
        #expect(failMessages.contains { if case .agentSettled = $0 { return true }; return false })
        #expect(failMessages.contains { if case .state(let s) = $0 { return s.status == .ready }; return false })
    }

    @Test("Maps a recorded PiDeviceKit stub-turn view sequence onto trimmed entries, live tools, usage, and trace")
    func mapsRecordedPiDeviceKitStubTurnEvents() throws {
        var mapper = DeviceHostEventMapper()
        let session = Session(
            id: "local-workspace-1",
            workspaceId: DeviceHostIdentity.defaultWorkspaceId,
            workspaceName: "Workspace",
            status: .ready,
            createdAt: Date(),
            lastActivity: Date(),
            model: "anthropic/\(PiDeviceCatalog.defaultAnthropicModelId)",
            messageCount: 0,
            tokens: TokenUsage(input: 0, output: 0),
            cost: 0,
            runtime: .oppi,
            engine: .durable
        )
        mapper.seedSession(sessionId: session.id, conversationId: 1)

        var replica = ConversationReplica()
        try replica.apply(.snapshot(ConversationStreamSnapshot(
            conversationId: 1,
            head: 0,
            hasOlder: false,
            entries: [],
            docs: ["pi.live": .object([:])]
        )))
        var liveProjector = ConversationLiveProjector()

        func decodeServerMessage(_ value: JSONValue) throws -> ServerMessage {
            let data = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(ServerMessage.self, from: data)
        }

        var statuses: [SessionStatus] = []
        var errors: [String] = []
        var sawAgentStart = false
        var sawAgentSettled = false
        var sawRunningWriteToolTitle = false

        for event in RecordedPiStubTurnEvents.events {
            let output = mapper.map(
                DeviceRuntimeEvent(sessionId: session.id, name: event.name, json: event.json),
                session: session,
                conversationId: 1,
                nowMs: 1_700_000_000_000
            )
            for frame in output.sessionFrames {
                switch try decodeServerMessage(frame) {
                case .conversationStream(let message):
                    try replica.apply(message)
                    let live = replica.docs["pi.live"]?.objectValue
                    if let toolCalls = live?["toolCalls"]?.objectValue,
                       Self.segmentsText(toolCalls["toolu_write_index"]) == "write index.html" {
                        sawRunningWriteToolTitle = true
                    }
                case .state(let updated):
                    statuses.append(updated.status)
                case .agentStart:
                    sawAgentStart = true
                case .agentSettled:
                    sawAgentSettled = true
                case .error(let message, _, _):
                    errors.append(message)
                default:
                    break
                }
            }
        }

        #expect(statuses.first == .busy)
        #expect(statuses.last == .ready)
        #expect(sawAgentStart)
        #expect(sawAgentSettled)
        #expect(sawRunningWriteToolTitle)
        #expect(errors.isEmpty)
        #expect(replica.entries.map(\.kind) == ["pi.user", "pi.system", "pi.assistant", "pi.tool-result", "pi.assistant"])
        #expect(liveProjector.tail(from: replica.docs["pi.live"]).isRunning == false)

        // System entry drops raw `sections` and `toolsAdded` schemas.
        let systemEntry = try #require(replica.entries.first { $0.kind == "pi.system" })
        let systemMsg = try #require(systemEntry.model?.first?.objectValue)
        #expect(systemMsg["sections"] == nil)
        #expect(systemMsg["toolsAdded"] == nil)

        // Assistant entries drop raw provider/replay fields.
        let toolCallEntry = try #require(replica.entries.first { $0.kind == "pi.assistant" && $0.toolCalls != nil })
        let assistantMsg = try #require(toolCallEntry.model?.first?.objectValue)
        #expect(assistantMsg["api"] == nil)
        #expect(assistantMsg["provider"] == nil)
        #expect(assistantMsg["usage"] == nil)
        #expect(assistantMsg["providerThinkingLevel"] == nil)
        #expect(assistantMsg["rawStopReason"] == nil)
        let writeView = try #require(toolCallEntry.toolCalls?["toolu_write_index"])
        #expect(writeView.callSegments?.map(\.text).joined() == "write index.html")

        let toolResult = try #require(replica.entries.first { $0.kind == "pi.tool-result" })
        #expect(toolResult.toolResult?.outputAvailability?.complete == true)
        #expect(toolResult.toolResult?.resultSegments?.first?.text == "✓")

        // Trace projector produces user, toolCall, toolResult, and final assistant trace events.
        let trace = ConversationTraceProjector.traceEvents(from: replica.entries)
        #expect(trace.contains { $0.type == .user })
        #expect(trace.contains { $0.type == .toolCall && $0.tool == "write" })
        #expect(trace.contains { $0.type == .toolResult })
        #expect(trace.contains { $0.type == .assistant && ($0.text ?? "").contains("Wrote index.html.") })

        // Usage extraction reads `pi.usage` tokens and cost accurately.
        let lastEventJSON = try #require(RecordedPiStubTurnEvents.events.last?.json)
        let lastEventObj = try JSONDecoder().decode(JSONValue.self, from: Data(lastEventJSON.utf8)).objectValue
        let usage = try #require(DeviceHostEventMapper.extractUsage(from: lastEventObj?["docs"]?.objectValue))
        #expect(usage.tokens.input == 260)
        #expect(usage.tokens.output == 50)
        #expect(abs(usage.cost - 0.00102) < 0.00001)

        // `<harness>` info diagnostics are stripped from tool results while warn/error stay.
        let diagEntry = DeviceHostEventMapper.projectEntry(ConversationEntryView(
            id: 99,
            kind: "pi.tool-result",
            model: [
                .object([
                    "role": .string("toolResult"),
                    "toolCallId": .string("c-1"),
                    "toolName": .string("read"),
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("line 1")]),
                        .object(["type": .string("text"), "text": .string("<harness>\n[info] 10 lines left\n[warn] truncated\n</harness>")]),
                    ]),
                    "isError": .bool(false),
                    "timestamp": .number(1_700_000_000_000),
                ]),
            ]
        ))
        let diagBlocks = try #require(diagEntry.model?.first?.objectValue?["content"]?.arrayValue)
        let diagText = diagBlocks.compactMap { $0.objectValue?["text"]?.stringValue }.joined()
        #expect(!diagText.contains("<harness>"))
        #expect(!diagText.contains("10 lines left"))
        #expect(diagText.contains("line 1"))
        #expect(diagText.contains("truncated"))
    }

    private static func segmentsText(_ toolCallViewValue: JSONValue?) -> String? {
        guard let segs = toolCallViewValue?.objectValue?["callSegments"],
              let data = try? JSONEncoder().encode(segs),
              let decoded = try? JSONDecoder().decode([StyledSegment].self, from: data) else { return nil }
        return decoded.map(\.text).joined()
    }

    // MARK: - Capabilities & Built-In Server Isolation

    @Test("Session commands: the host answers every command it lists, refuses others before the runtime, and matches protocol/session-commands.json")
    func sessionCommandsMatchTheFixture() async throws {
        let fixture = try Fixture()
        do {
            // The Pi runtime's host lists exactly the shared fixture's commands.
            struct SessionCommandsFixture: Decodable { let deviceHost: ServerInfo.SessionCommandsCapability }
            let shared = try JSONDecoder().decode(
                SessionCommandsFixture.self,
                from: ProtocolFixtures.data("session-commands.json")
            ).deviceHost
            #expect(shared.version == 1)
            #expect(DeviceHostServer.hostSessionCommands.union(PiDeviceSessionCommands.forwarded).sorted() == shared.commands)

            // This host's info lists its own and its runtime's (the scripted runtime runs none).
            let listed = try #require(try await fixture.apiClient.serverInfo().capabilities?.sessionCommands)
            #expect(listed.commands == DeviceHostServer.hostSessionCommands.sorted())

            let workspaceId = DeviceHostIdentity.defaultWorkspaceId
            let sessionId = try await fixture.apiClient.createWorkspaceSession(workspaceId: workspaceId, engine: .durable).session.id
            func errors(_ type: String) async -> [String] {
                let frames = await fixture.server.processSessionCommand(
                    text: #"{"type":"\#(type)","requestId":"r-\#(type)"}"#,
                    workspaceId: workspaceId,
                    sessionId: sessionId,
                    socketId: nil
                )
                return frames.compactMap { $0.objectValue?["error"]?.stringValue }
            }
            // Each listed command reaches its handler, whatever that handler then says of a bare frame.
            for type in DeviceHostServer.hostSessionCommands {
                #expect(!(await errors(type)).contains("Command not supported on this device"), "\(type)")
            }
            // An unlisted command, or a runtime command this runtime does not run, is refused.
            for type in ["compact", "reload", "get_session_stats"] {
                #expect(await errors(type) == ["Command not supported on this device"], "\(type)")
            }
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Capabilities metadata hides server-only features and ServerStore isolates built-in host from remote servers")
    func capabilitiesHideUnsupportedFeatures() async throws {
        let fixture = try Fixture()
        do {
            let deviceServer = DeviceHostIdentity.makePairedServer(name: "This iPhone", badgeIcon: .iphone)
            let remoteCreds = ServerCredentials(
                host: "mac.local",
                port: 7749,
                token: "sk_test",
                name: "My Mac",
                scheme: .https,
                serverFingerprint: "sha256:remote-server-1"
            )
            let remoteServer = try #require(PairedServer(from: remoteCreds, sortOrder: 0))
            let store = ServerStore(
                loadServers: { .init(records: [remoteServer], unreadableIds: []) },
                saveServer: { _, _ in }
            )
            store.load()
            store.setBuiltInServer(deviceServer)
            #expect(store.builtInServer?.id == DeviceHostIdentity.serverId)
            #expect(store.servers.map(\.id) == [remoteServer.id, DeviceHostIdentity.serverId])
            #expect(store.pairedRemoteServers.map(\.id) == [remoteServer.id])
            #expect(store.pairedRemoteServerCount == 1)

            // Removing the last remote server leaves pairedRemoteServerCount == 0 while built-in stays.
            store.remove(id: remoteServer.id)
            #expect(store.pairedRemoteServerCount == 0)
            #expect(store.pairedRemoteServers.isEmpty)
            #expect(store.builtInServer?.id == DeviceHostIdentity.serverId)
            #expect(store.servers.map(\.id) == [DeviceHostIdentity.serverId])

            let coordinator = ConnectionCoordinator(
                serverStore: store,
                deviceHost: fixture.provision(deviceServer)
            )
            let connection = await coordinator.ensureConnectionReady(for: deviceServer)
            #expect(connection.apiClient != nil)

            // All unsupported server features are hidden via capability metadata.
            #expect(!connection.offers(.schedules))
            #expect(!connection.offers(.mcp))
            #expect(!connection.offers(.liveStreams))
            #expect(connection.offers(.providerAuth))
            #expect(!connection.offersAgents)
            // Extensions stays: it holds the switches of the built-in on-device plugins.
            #expect(connection.offersExtensions)
            // ...and only those: no Pi extensions from disk, and switches that need no reload.
            #expect(connection.serverCapabilities?.offersPiExtensions == false)
            #expect(connection.serverCapabilities?.offersExtensionReload == false)
            #expect(!connection.offersPairingApprovals)
            #expect(!connection.offersGit)
            #expect(!connection.offersServerSettings)
            #expect(HostSwitcherDestination.menuItems(
                serverMenu: connection.serverCapabilities?.pluginServerMenu,
                offersServerSettings: connection.offersServerSettings
            ) == [.modelProviders])
            #expect(!connection.dictationStreamAvailable)
            #expect(!connection.speechAvailable)
            #expect(!connection.liveVoiceAvailable)
            #expect(connection.pushRelay == nil)
            #expect(!connection.pinsAvailable)
            #expect(!connection.sandboxAvailable)
            #expect(!connection.hostShellAvailable)
            #expect(connection.durableSessionsAvailable)
            #expect(!connection.classicSessionsAvailable)
            #expect(connection.transportKind == .inProcess)
            #expect(ServerConnectionLanePresentation.title(
                server: deviceServer,
                connection: connection,
                state: .connected,
                isPreparing: false
            ) == "On this device")

            // Sidebar hides Pinned, Agents, Schedules while keeping All Sessions, Extensions, Terminal, Rex.
            let sidebarPlaces = WorkspaceSidebarPlaces.items(
                plugins: connection.serverCapabilities?.pluginSidebar ?? [],
                places: connection.serverCapabilities?.pluginPlaces ?? [],
                layout: .defaultValue,
                offersAgents: connection.offersAgents,
                offersExtensions: connection.offersExtensions,
                offers: connection.offers
            ).map(\.place)
            #expect(sidebarPlaces.contains(.allSessions))
            #expect(!sidebarPlaces.contains(.utility(.pinned)))
            #expect(!sidebarPlaces.contains(.utility(.agents)))
            #expect(!sidebarPlaces.contains(.utility(.schedules)))
            #expect(sidebarPlaces.contains(.utility(.extensions)))
            #expect(sidebarPlaces.contains(.utility(.sshTerminal)))
            #expect(sidebarPlaces.contains(.utility(.rex)))

            // Workspace metadata hides Git and folder Terminal.
            await connection.refreshWorkspaceCatalog(force: true)
            let workspace = try #require(connection.workspaceStore.workspaces.first)
            #expect(!ChatBarItems.mayOfferGit(gitStatusEnabled: workspace.gitStatusEnabled, loadedStatus: nil))
            #expect(!SSHTerminalFolderAvailability.offers(workspace: workspace, connection: connection))

            // Server switch menu lists "This iPhone" (and iPad name on iPad).
            let menu = ServerSwitchMenu(coordinator: coordinator, currentServerId: deviceServer.id, activate: { _ in })
            let group = try #require(menu.elements().first as? UIMenu)
            let actions = group.children.compactMap { $0 as? UIAction }
            #expect(actions.count == 1)
            #expect(actions[0].title.hasPrefix("This iPhone"))
            #expect(DeviceHostIdentity.displayName(deviceModel: "iPad") == "This iPad")
            #expect(DeviceHostIdentity.badgeIcon(deviceModel: "iPad") == .ipad)

            // Built-in device host cannot be removed via ServerStore.remove.
            store.remove(id: DeviceHostIdentity.serverId)
            #expect(store.server(for: DeviceHostIdentity.serverId) != nil)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    // MARK: - End-to-End In-Process WebSocket Streaming & Abort

    @Test("Streams a prompted session end-to-end over in-process WebSocket and writes workspace file")
    func streamsSessionOverInProcessWebSocket() async throws {
        let fixture = try Fixture { _ in
            ScriptedDeviceSessionRuntime.ScriptedTurn(
                thinkingChunks: ["Thinking locally..."],
                toolCall: .init(
                    name: "write",
                    arguments: ["path": .string("game.html")],
                    output: "Wrote game.html",
                    writeFile: (relativePath: "game.html", contents: "<h1>Pong</h1>")
                ),
                textChunks: ["Built ", "your ", "game!"],
                chunkDelay: .milliseconds(5)
            )
        }
        do {
            let deviceServer = DeviceHostIdentity.makePairedServer()
            let store = ServerStore(
                loadServers: { .init(records: [], unreadableIds: []) },
                saveServer: { _, _ in }
            )
            store.load()
            let coordinator = ConnectionCoordinator(serverStore: store, deviceHost: fixture.provision(deviceServer))
            let connection = await coordinator.ensureConnectionReady(for: deviceServer)
            await connection.refreshWorkspaceAndSessionLists(force: true)

            let workspace = try #require(connection.workspaceStore.workspaces.first)
            let created = try await #require(connection.apiClient).createWorkspaceSession(
                workspaceId: workspace.id,
                name: "Stream Demo"
            )
            let session = created.session
            connection.sessionStore.upsert(session)

            let reducer = TimelineReducer()
            let coalescer = DeltaCoalescer()
            let adapter = IOSChatSessionRuntimeAdapter()
            adapter.bind(connection: connection, sessionStore: connection.sessionStore)
            let manager = ChatSessionManager(
                sessionId: session.id,
                workspaceIdHint: workspace.id,
                historyPort: adapter,
                focusedStreamPort: adapter,
                effectsStatePort: adapter,
                reducer: reducer,
                coalescer: coalescer
            )
            manager.ensureConnected()
            defer { manager.cleanup() }

            let connected = await waitForMainActorCondition(timeout: .seconds(5)) {
                manager.entryState == .streaming && manager.conversationStream?.replica.conversationId != nil
            }
            #expect(connected, "Expected focused session stream to connect and attach conversation snapshot")

            try await connection.sendPrompt("Build a Pong game", sessionIdOverride: session.id)

            let finished = await waitForMainActorCondition(timeout: .seconds(5)) {
                let hasAssistant = reducer.items.contains { item in
                    if case .assistantMessage(_, let text, _) = item {
                        return text.contains("Built your game!")
                    }
                    return false
                }
                return hasAssistant && !manager.isBusy
            }
            #expect(finished, "Expected scripted response to stream into TimelineReducer and settle")
            let transcript = try #require(try await fixture.runtime.sessionTranscript(id: session.id))
            #expect(transcript.summary.status == .ready)
            #expect(transcript.entries.count == 4)
            #expect(transcript.summary.lastMessage == "Built your game!")
            // Committed assistant tool call preserves rendered `write game.html` segments on re-attach.
            let toolEntry = try #require(transcript.entries.first { $0.toolCalls != nil })
            #expect(toolEntry.toolCalls?.values.first?.callSegments?.map(\.text).joined() == "write game.html")

            let fileBytes = try await #require(connection.apiClient).browseWorkspaceFile(
                workspaceId: workspace.id,
                path: "game.html"
            )
            #expect(String(data: fileBytes, encoding: .utf8) == "<h1>Pong</h1>")
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Aborts an in-flight turn over the in-process WebSocket and stops further chunk emission")
    func abortsInFlightTurnOverWebSocket() async throws {
        let fixture = try Fixture { _ in
            ScriptedDeviceSessionRuntime.ScriptedTurn(
                textChunks: ["Chunk 1 ", "Chunk 2 ", "Chunk 3 ", "Chunk 4 "],
                chunkDelay: .milliseconds(250)
            )
        }
        do {
            let deviceServer = DeviceHostIdentity.makePairedServer()
            let store = ServerStore(
                loadServers: { .init(records: [], unreadableIds: []) },
                saveServer: { _, _ in }
            )
            store.load()
            let coordinator = ConnectionCoordinator(serverStore: store, deviceHost: fixture.provision(deviceServer))
            let connection = await coordinator.ensureConnectionReady(for: deviceServer)
            await connection.refreshWorkspaceAndSessionLists(force: true)

            let workspace = try #require(connection.workspaceStore.workspaces.first)
            let created = try await #require(connection.apiClient).createWorkspaceSession(workspaceId: workspace.id)
            connection.sessionStore.upsert(created.session)

            let reducer = TimelineReducer()
            let coalescer = DeltaCoalescer()
            let adapter = IOSChatSessionRuntimeAdapter()
            adapter.bind(connection: connection, sessionStore: connection.sessionStore)
            let manager = ChatSessionManager(
                sessionId: created.session.id,
                workspaceIdHint: workspace.id,
                historyPort: adapter,
                focusedStreamPort: adapter,
                effectsStatePort: adapter,
                reducer: reducer,
                coalescer: coalescer
            )
            manager.ensureConnected()
            defer { manager.cleanup() }

            let connected = await waitForMainActorCondition(timeout: .seconds(5)) {
                manager.entryState == .streaming && manager.conversationStream?.replica.conversationId != nil
            }
            #expect(connected)

            try await connection.sendPrompt("Long turn", sessionIdOverride: created.session.id)
            let becameBusy = await waitForMainActorCondition(timeout: .seconds(5)) { manager.isBusy }
            #expect(becameBusy)

            try await connection.sendStop(sessionIdOverride: created.session.id)
            let settled = await waitForMainActorCondition(timeout: .seconds(5)) { !manager.isBusy }
            #expect(settled)

            // Wait past the next chunk delay and confirm chunk emission stopped and session is ready.
            try await Task.sleep(for: .milliseconds(350))
            let transcript = try #require(try await fixture.runtime.sessionTranscript(id: created.session.id))
            #expect(transcript.summary.status == .ready)
            let assistantTexts = transcript.entries
                .filter { $0.kind == "pi.assistant" }
                .compactMap { $0.model?.first?.objectValue?["content"]?.arrayValue?.compactMap { $0.objectValue?["text"]?.stringValue }.joined() }
            #expect(!assistantTexts.joined().contains("Chunk 4"))
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Forwards streamingBehavior on prompt and renders committed tool call args in live snapshot")
    func forwardsStreamingBehaviorAndProjectsCommittedToolCallArgs() async throws {
        let fixture = try Fixture()
        do {
            let workspaceId = DeviceHostIdentity.defaultWorkspaceId
            let created = try await fixture.apiClient.createWorkspaceSession(
                workspaceId: workspaceId,
                name: "Steer Test",
                engine: .durable
            )
            let sessionId = created.session.id
            let socketURL = try #require(URL(
                string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(workspaceId)/sessions/\(sessionId)/stream"
            ))
            let socketId = UUID()
            #expect(await fixture.server.connectWebSocket(id: socketId, url: socketURL) { _ in })
            await fixture.server.receiveWebSocketText(
                id: socketId,
                text: #"{"type":"prompt","requestId":"steer-1","message":"Change course","streamingBehavior":"steer"}"#
            )
            #expect(await fixture.runtime.lastPromptWhenBusy == "steer")

            // snapshotFrame must render "write index.html" from committed tool call arguments even
            // when liveDoc was previously projected with empty args ("write …").
            let assistantEntry = ConversationEntryView(
                id: 2,
                kind: "pi.assistant",
                model: [
                    .object([
                        "role": .string("assistant"),
                        "content": .array([
                            .object([
                                "type": .string("toolCall"),
                                "id": .string("call_write_1"),
                                "name": .string("write"),
                                "arguments": .object([
                                    "path": .string("index.html"),
                                    "content": .string("<h1>Hi</h1>"),
                                ]),
                            ]),
                        ]),
                    ]),
                ]
            )
            let rawLive: JSONValue = .object([
                "run": .object(["taskId": .number(1), "inputs": .array([.number(1)])]),
                "tools": .array([
                    .object(["callId": .string("call_write_1"), "name": .string("write")]),
                ]),
            ])
            let preProjectedLive = DeviceHostEventMapper.projectLiveDoc(rawLive)
            let snapshot = DeviceHostEventMapper.snapshotFrame(
                conversationId: 1,
                head: 2,
                entries: [assistantEntry],
                liveDoc: preProjectedLive
            )
            let toolCallView = snapshot.objectValue?["docs"]?.objectValue?["pi.live"]?
                .objectValue?["toolCalls"]?.objectValue?["call_write_1"]?.objectValue
            let callSegments = toolCallView?["callSegments"]?.arrayValue ?? []
            let renderedTitle = callSegments.compactMap { $0.objectValue?["text"]?.stringValue }.joined()
            #expect(renderedTitle == "write index.html", "Expected committed path in live toolCall title, got: \(renderedTitle)")
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Supports workspace edit/delete and persisted default model through APIClient")
    func supportsWorkspaceEditDeleteAndDefaultModelPersistence() async throws {
        let fixture = try Fixture()
        do {
            // Create a workspace and write a user file inside it.
            let createdWS = try await fixture.apiClient.createWorkspace(
                CreateWorkspaceRequest(name: "Notes", description: "Initial")
            )
            let wsFolder = try #require(await fixture.server.workspaceFolderURL(for: createdWS.id))
            let userFile = wsFolder.appendingPathComponent("keep-me.txt")
            try Data("user data".utf8).write(to: userFile)
            _ = try await fixture.apiClient.createWorkspaceSession(
                workspaceId: createdWS.id,
                name: "Transient",
                engine: .durable
            )

            // PUT /workspaces/:wid updates name, description, and icon.
            let updatedWS = try await fixture.apiClient.updateWorkspace(
                id: createdWS.id,
                UpdateWorkspaceRequest(
                    name: "Field Notes",
                    description: .string("Updated description"),
                    icon: .object(["kind": .string("symbol"), "name": .string("doc.text")])
                )
            )
            #expect(updatedWS.name == "Field Notes")
            #expect(updatedWS.description == "Updated description")
            #expect(updatedWS.icon == .symbol("doc.text"))

            // Workspace Settings › Instructions saves the workspace prompt.
            let instructed = try await fixture.apiClient.updateWorkspace(
                id: createdWS.id,
                UpdateWorkspaceRequest(systemPrompt: .string("Keep answers short."), systemPromptMode: .append)
            )
            #expect(instructed.systemPrompt == "Keep answers short.")

            // Settings the device cannot honor are refused instead of dropped with a success.
            let workspaceURL = try #require(URL(
                string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces/\(createdWS.id)"
            ))
            for refused in [#"{"gitStatusEnabled":true}"#, #"{"systemPromptMode":"replace"}"#, #"{"icon":123}"#] {
                let response = await fixture.server.handleHTTP(DeviceHostHTTPRequest(
                    method: "PUT",
                    url: workspaceURL,
                    headers: ["Content-Type": "application/json"],
                    body: Data(refused.utf8)
                ))
                #expect(response.statusCode == 400, "\(refused)")
            }
            #expect(try await fixture.apiClient.listWorkspaces().first { $0.id == createdWS.id }?.icon == .symbol("doc.text"))

            // PUT /server/resources/pi/default-model persists chosen model and drives GET /models + new sessions.
            try await fixture.apiClient.setProviderAPIKey(providerId: "anthropic", key: "sk-ant-default-model")
            let modelsBefore = try await fixture.apiClient.listModels()
            let alternate = try #require(modelsBefore.first { !$0.isDefault })
            let setDefault = await fixture.server.handleHTTP(DeviceHostHTTPRequest(
                method: "PUT",
                url: try #require(URL(
                    string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/server/resources/pi/default-model"
                )),
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"model":"\#(alternate.id)"}"#.utf8)
            ))
            #expect(setDefault.statusCode == 200)
            // Same shape as the server's route: `{ model: "provider/modelId" }`.
            #expect(try JSONDecoder().decode([String: String].self, from: setDefault.body) == ["model": alternate.id])

            let modelsAfter = try await fixture.apiClient.listModels()
            #expect(modelsAfter.first { $0.id == alternate.id }?.isDefault == true)
            #expect(modelsAfter.filter(\.isDefault).count == 1)

            let newSession = try await fixture.apiClient.createWorkspaceSession(
                workspaceId: DeviceHostIdentity.defaultWorkspaceId,
                engine: .durable
            ).session
            #expect(newSession.model == alternate.id)

            // A workspace's instructions persist across a relaunch.
            let kept = try await fixture.apiClient.createWorkspace(CreateWorkspaceRequest(name: "Kept"))
            _ = try await fixture.apiClient.updateWorkspace(
                id: kept.id,
                UpdateWorkspaceRequest(systemPrompt: .string("Keep for later."), systemPromptMode: .append)
            )

            // DELETE /workspaces/:wid removes workspace + sessions + store dir, while keeping user files intact.
            let storeDir = fixture.storage.workspaceStoreDirectoryURL(workspaceId: createdWS.id)
            try await fixture.apiClient.deleteWorkspace(id: createdWS.id)
            #expect(!FileManager.default.fileExists(atPath: storeDir.path))
            #expect(FileManager.default.fileExists(atPath: userFile.path))

            let remaining = try await fixture.apiClient.listWorkspaces()
            #expect(!remaining.contains { $0.id == createdWS.id })

            // Reopen a fresh server over the same rootDir: deleted workspace stays deleted,
            // default model persists, and GET /models still marks it default.
            await fixture.cleanup(removeFiles: false)
            let reopened = try Fixture(rootDir: fixture.rootDir)
            do {
                try await reopened.apiClient.setProviderAPIKey(providerId: "anthropic", key: "sk-ant-default-model")
                let reopenedWorkspaces = try await reopened.apiClient.listWorkspaces()
                #expect(!reopenedWorkspaces.contains { $0.id == createdWS.id })
                #expect(reopenedWorkspaces.first { $0.id == kept.id }?.systemPrompt == "Keep for later.")
                let reopenedModels = try await reopened.apiClient.listModels()
                #expect(reopenedModels.first { $0.id == alternate.id }?.isDefault == true)
                await reopened.cleanup()
            } catch {
                await reopened.cleanup()
                throw error
            }
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    // MARK: - This iPhone Experiment

    /// The experiment switch and the hosts it builds, in order.
    @MainActor
    private final class DeviceHostSwitch {
        var isOn: Bool
        private var transports: [DeviceHostTransport]
        private(set) var builds = 0

        init(isOn: Bool, transports: [DeviceHostTransport]) {
            self.isOn = isOn
            self.transports = transports
        }

        func provision(_ server: PairedServer) -> DeviceHostProvision {
            DeviceHostProvision(
                server: server,
                makeTransport: { [self] in
                    builds += 1
                    return transports.removeFirst()
                },
                isEnabled: { [self] in isOn }
            )
        }
    }

    private static func remoteServer() throws -> PairedServer {
        try #require(PairedServer(from: ServerCredentials(
            host: "studio.local",
            port: 7749,
            token: "tok",
            name: "Studio Mac",
            scheme: .http,
            serverFingerprint: "sha256:remote-experiment"
        )))
    }

    @Test("This iPhone is off by default: no host is built and no row is listed; on, it is listed and served as before")
    func deviceHostExperimentGatesHostAndRow() async throws {
        #expect(SettingsCatalog.experimentDeviceHost(deviceName: "This iPhone").default == false)
        let fixture = try Fixture()
        do {
            let builtIn = DeviceHostIdentity.makePairedServer()
            let remote = try Self.remoteServer()

            let offStore = ServerStore(loadServers: { .init(records: [remote], unreadableIds: []) }, saveServer: { _, _ in })
            offStore.load()
            let off = DeviceHostSwitch(isOn: false, transports: [fixture.transport])
            let offCoordinator = ConnectionCoordinator(serverStore: offStore, deviceHost: off.provision(builtIn))
            #expect(off.builds == 0)
            #expect(offCoordinator.deviceHostTransport == nil)
            #expect(offStore.builtInServer == nil)
            #expect(offStore.servers.map(\.id) == [remote.id])
            #expect(!offCoordinator.restoreActiveServer(builtIn.id))
            #expect(await offCoordinator.ensureConnectionReady(for: builtIn).apiClient == nil)
            #expect(offCoordinator.connections[builtIn.id] == nil)
            // Nothing asked the host for anything: it never prepared its workspaces.
            #expect(!FileManager.default.fileExists(atPath: fixture.storage.workspacesRegistryURL.path))

            let onStore = ServerStore(loadServers: { .init(records: [remote], unreadableIds: []) }, saveServer: { _, _ in })
            onStore.load()
            let on = DeviceHostSwitch(isOn: true, transports: [fixture.transport])
            let onCoordinator = ConnectionCoordinator(serverStore: onStore, deviceHost: on.provision(builtIn))
            #expect(on.builds == 1)
            #expect(onCoordinator.deviceHostTransport === fixture.transport)
            #expect(onStore.servers.map(\.id) == [remote.id, builtIn.id])
            #expect(onStore.pairedRemoteServers.map(\.id) == [remote.id])
            let connection = await onCoordinator.ensureConnectionReady(for: builtIn)
            #expect(connection.transportKind == .inProcess)
            #expect(try await #require(connection.apiClient).listWorkspaces().map(\.id) == [DeviceHostIdentity.defaultWorkspaceId])
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Turning This iPhone off stops its host and hides it without deleting anything; on again shows it all")
    func deviceHostExperimentFlipKeepsData() async throws {
        let first = try Fixture()
        let second = try Fixture(rootDir: first.rootDir)
        do {
            let builtIn = DeviceHostIdentity.makePairedServer()
            let remote = try Self.remoteServer()
            let store = ServerStore(loadServers: { .init(records: [remote], unreadableIds: []) }, saveServer: { _, _ in })
            store.load()
            let experiment = DeviceHostSwitch(isOn: true, transports: [first.transport, second.transport])
            let coordinator = ConnectionCoordinator(serverStore: store, deviceHost: experiment.provision(builtIn))
            // The paired server the window moves to is unreachable here: fail fast.
            coordinator._serverInfoBootstrapForTesting = { api, deadline in
                guard DeviceHostIdentity.isDeviceHost(await api.baseURL) else { throw URLError(.cannotConnectToHost) }
                return try await api.serverInfo(bootstrapDeadline: deadline)
            }
            var hidden = 0
            coordinator.onDeviceHostHidden = { hidden += 1 }

            #expect(coordinator.restoreActiveServer(builtIn.id))
            let connection = await coordinator.ensureConnectionReady(for: builtIn)
            let api = try #require(connection.apiClient)
            try await api.setProviderAPIKey(providerId: "anthropic", key: "sk-ant-kept-0000")
            let createURL = try #require(URL(string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/workspaces"))
            let created = await first.server.handleHTTP(DeviceHostHTTPRequest(
                method: "POST",
                url: createURL,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"name":"Kept"}"#.utf8)
            ))
            #expect(created.statusCode == 201)
            let folder = try #require(await first.server.workspaceFolderURL())
            let note = folder.appendingPathComponent("note.md")
            try Data("kept".utf8).write(to: note)

            // Off: the row and connection go, the window moves to the paired server, and the
            // stopped host answers nothing, while every file it stored stays.
            experiment.isOn = false
            await coordinator.deviceHostExperimentChanged().value
            #expect(coordinator.deviceHostTransport == nil)
            #expect(store.builtInServer == nil)
            #expect(store.servers.map(\.id) == [remote.id])
            #expect(coordinator.connections[builtIn.id] == nil)
            #expect(coordinator.activeServerId == remote.id)
            #expect(hidden == 1)
            await #expect(throws: (any Error).self) { try await api.listWorkspaces() }
            // A chat still holding the closed connection opens sockets only in process, and
            // the stopped host refuses them: nothing falls back to the network.
            #expect(connection.transportKind == .inProcess)
            #expect(connection.deviceHostWebSocketFactory != nil)
            let streamURL = try #require(URL(string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/app/events/stream"))
            #expect(!(await first.server.connectWebSocket(id: UUID(), url: streamURL) { _ in }))
            #expect(FileManager.default.fileExists(atPath: note.path))
            #expect(FileManager.default.fileExists(atPath: first.storage.workspacesRegistryURL.path))

            // On again: a new host over the same storage shows the workspace, file and key.
            experiment.isOn = true
            await coordinator.deviceHostExperimentChanged().value
            #expect(experiment.builds == 2)
            #expect(coordinator.deviceHostTransport === second.transport)
            #expect(store.servers.map(\.id) == [remote.id, builtIn.id])
            let reopened = try #require(await coordinator.ensureConnectionReady(for: builtIn).apiClient)
            #expect(try await reopened.listWorkspaces().map(\.name).contains("Kept"))
            #expect(try await reopened.listProviderAuthStatus().first { $0.id == "anthropic" }?.authenticated == true)
            #expect(FileManager.default.fileExists(atPath: note.path))
            await second.cleanup()
            await first.cleanup()
        } catch {
            await second.cleanup()
            await first.cleanup()
            throw error
        }
    }

    @Test("Built-in host is skipped by removeServer fallback and inactive remote server preparation")
    func builtInHostSkippedByRemoveServerFallbackAndInactivePreparation() async throws {
        let fixture = try Fixture()
        do {
            let builtIn = DeviceHostIdentity.makePairedServer()
            let remoteCreds = ServerCredentials(
                host: "studio.local",
                port: 7749,
                token: "tok",
                name: "Studio Mac",
                scheme: .http,
                serverFingerprint: "sha256:remote-mac-only"
            )
            let remote = try #require(PairedServer(from: remoteCreds))
            let store = ServerStore(
                loadServers: { .init(records: [remote], unreadableIds: []) },
                saveServer: { _, _ in }
            )
            store.load()
            let coordinator = ConnectionCoordinator(serverStore: store, deviceHost: fixture.provision(builtIn))
            let navigation = SceneNavigation()
            #expect(navigation.chooseServer(remote.id, coordinator: coordinator))

            // Inactive preparation skips the built-in device host when a remote server is selected.
            await coordinator.prepareInactiveConnectionsReady(excluding: remote.id)
            #expect(coordinator.connections[builtIn.id] == nil)
            #expect(!FileManager.default.fileExists(atPath: fixture.storage.workspacesRegistryURL.path))

            // Removing the last paired remote server clears activeServerId rather than activating built-in.
            await coordinator.removeServer(id: remote.id)
            #expect(coordinator.activeServerId == nil)
            #expect(coordinator.connections[builtIn.id] == nil)
            // A window whose chosen server was removed falls back to a paired remote server, never the built-in host.
            #expect(navigation.activeServerId(in: coordinator) == nil)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("Scans Documents candidate folders, excludes existing workspaces and symlinks, and creates from a picked folder")
    func scansCandidateFoldersAndCreatesFromPickedFolder() async throws {
        let fixture = try Fixture()
        do {
            // 1. Empty root (only the default Workspace exists): no candidates returned.
            let initial = try await fixture.apiClient.listDirectories()
            #expect(initial.isEmpty)

            // Also verify direct storage scan handles a truly empty or missing root cleanly.
            let missingRoot = fixture.rootDir.appendingPathComponent("MissingDocs", isDirectory: true)
            let missingStorage = DeviceHostStorage(workspacesRootURL: missingRoot, storesRootURL: fixture.storage.storesRootURL)
            #expect(missingStorage.listCandidateWorkspaceDirectories(excludingFolderNames: []).isEmpty)

            // 2. Add one candidate folder, plus entries that must be excluded:
            //    a symlink to an outside directory, a symlink to a sibling directory,
            //    a regular file, and a hidden directory.
            let docs = fixture.storage.workspacesRootURL
            let candidateURL = docs.appendingPathComponent("FieldNotes", isDirectory: true)
            try FileManager.default.createDirectory(at: candidateURL, withIntermediateDirectories: false)
            let seedFile = candidateURL.appendingPathComponent("plan.md")
            try Data("# Plan\n".utf8).write(to: seedFile)

            let outsideDir = fixture.rootDir.appendingPathComponent("OutsideProject", isDirectory: true)
            try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: docs.appendingPathComponent("OutsideLink"),
                withDestinationURL: outsideDir
            )
            try FileManager.default.createSymbolicLink(
                at: docs.appendingPathComponent("SiblingLink"),
                withDestinationURL: candidateURL
            )
            try Data("not a folder".utf8).write(to: docs.appendingPathComponent("readme.txt"))
            try FileManager.default.createDirectory(
                at: docs.appendingPathComponent(".HiddenFolder", isDirectory: true),
                withIntermediateDirectories: false
            )

            // Raw JSON wire check: optional server-only/unknown fields are omitted.
            let scanURL = try #require(URL(
                string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/host/directories"
            ))
            let rawScan = await fixture.server.handleHTTP(DeviceHostHTTPRequest(
                method: "GET",
                url: scanURL,
                headers: [:],
                body: nil
            ))
            #expect(rawScan.statusCode == 200)
            let json = try JSONDecoder().decode(JSONValue.self, from: rawScan.body)
            let rawDirs = try #require(json.objectValue?["directories"]?.arrayValue)
            #expect(rawDirs.count == 1)
            let rawEntry = try #require(rawDirs.first?.objectValue)
            #expect(rawEntry["name"] == .string("FieldNotes"))
            #expect(rawEntry["path"] == .string("~/Documents/FieldNotes"))
            #expect(rawEntry["isGitRepo"] == .bool(false))
            #expect(rawEntry["hasAgentsMd"] == .bool(false))
            #expect(rawEntry["gitRemote"] == nil)
            #expect(rawEntry["projectType"] == nil)
            #expect(rawEntry["language"] == nil)

            // APIClient decode matches the single real candidate folder; existing Workspace and symlinks excluded.
            let scanned = try await fixture.apiClient.listDirectories()
            #expect(scanned == [
                HostDirectory(
                    path: "~/Documents/FieldNotes",
                    name: "FieldNotes",
                    isGitRepo: false,
                    gitRemote: nil,
                    hasAgentsMd: false,
                    projectType: nil,
                    language: nil
                ),
            ])

            // 3. GET /host/path/status validates the candidate folder and refuses symlinks, files, and outside paths.
            let candidateStatus = try await fixture.apiClient.getHostPathStatus(path: "~/Documents/FieldNotes")
            #expect(candidateStatus.path == "~/Documents/FieldNotes")
            #expect(candidateStatus.isValidWorkspaceDirectory)
            #expect(candidateStatus.exists && candidateStatus.isDirectory && !candidateStatus.isFile)

            let symlinkStatus = try await fixture.apiClient.getHostPathStatus(path: "~/Documents/OutsideLink")
            #expect(!symlinkStatus.isValidWorkspaceDirectory)
            #expect(symlinkStatus.issue == "inaccessible")

            let fileStatus = try await fixture.apiClient.getHostPathStatus(path: "~/Documents/readme.txt")
            #expect(!fileStatus.isValidWorkspaceDirectory)
            #expect(fileStatus.issue == "not_directory")
            #expect(fileStatus.isFile)

            let outsideStatus = try await fixture.apiClient.getHostPathStatus(path: outsideDir.path)
            #expect(!outsideStatus.isValidWorkspaceDirectory)
            #expect(outsideStatus.issue == "inaccessible")

            let traversalStatus = try await fixture.apiClient.getHostPathStatus(path: "~/Documents/../OutsideProject")
            #expect(!traversalStatus.isValidWorkspaceDirectory)
            #expect(traversalStatus.issue == "inaccessible")

            // 4. Creating a workspace from the picked folder attaches to that exact folder and excludes it from future scans.
            let created = try await fixture.apiClient.createWorkspace(CreateWorkspaceRequest(
                name: "Field Notes",
                hostMount: "~/Documents/FieldNotes",
                gitStatusEnabled: false
            ))
            #expect(created.name == "Field Notes")
            #expect(created.hostMount == candidateURL.path)
            let listing = try await fixture.apiClient.listWorkspaceDirectory(workspaceId: created.id)
            #expect(listing.entries.map(\.name) == ["plan.md"])

            // Existing workspace is now excluded from GET /host/directories.
            let afterCreate = try await fixture.apiClient.listDirectories()
            #expect(afterCreate.isEmpty)

            // Symlink and outside hostMount creates are refused (403); duplicate folder is refused (409).
            for (badMount, expectedStatus) in [
                ("~/Documents/OutsideLink", 403),
                (outsideDir.path, 403),
                ("~/Documents/FieldNotes", 409),
            ] {
                do {
                    _ = try await fixture.apiClient.createWorkspace(CreateWorkspaceRequest(
                        name: "Bad",
                        hostMount: badMount
                    ))
                    Issue.record("Expected \(expectedStatus) for hostMount \(badMount)")
                } catch let error as APIError {
                    guard case .server(let status, _) = error else {
                        Issue.record("Expected APIError.server(\(expectedStatus)) for \(badMount), got \(error)")
                        continue
                    }
                    #expect(status == expectedStatus)
                }
            }

            // 5. Deleting the workspace leaves the folder on disk, so it becomes a candidate again.
            try await fixture.apiClient.deleteWorkspace(id: created.id)
            let afterDelete = try await fixture.apiClient.listDirectories()
            #expect(afterDelete.map(\.name) == ["FieldNotes"])

            // Removing the last candidate folder leaves an empty scan again.
            try FileManager.default.removeItem(at: candidateURL)
            try FileManager.default.removeItem(at: docs.appendingPathComponent("SiblingLink"))
            #expect(try await fixture.apiClient.listDirectories().isEmpty)

            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("WorkspaceCreateModel scans, selects, validates, and creates a workspace from a Documents folder on This iPhone")
    func workspaceCreateModelPicksAndCreatesFromDeviceFolder() async throws {
        let fixture = try Fixture()
        do {
            let docs = fixture.storage.workspacesRootURL
            let candidateURL = docs.appendingPathComponent("StudioNotes", isDirectory: true)
            try FileManager.default.createDirectory(at: candidateURL, withIntermediateDirectories: false)
            try Data("hello".utf8).write(to: candidateURL.appendingPathComponent("notes.md"))

            let builtIn = DeviceHostIdentity.makePairedServer()
            let store = ServerStore(
                loadServers: { .init(records: [], unreadableIds: []) },
                saveServer: { _, _ in }
            )
            store.load()
            let coordinator = ConnectionCoordinator(serverStore: store, deviceHost: fixture.provision(builtIn))
            let model = WorkspaceCreateModel(server: builtIn, coordinator: coordinator)
            model.start()
            defer { model.stop() }

            #expect(await waitForMainActorCondition(timeout: .seconds(10)) { !model.isLoadingDirectories })
            #expect(model.directoriesError == nil)
            #expect(model.directories.map(\.name) == ["StudioNotes"])
            #expect(model.directories.map(\.path) == ["~/Documents/StudioNotes"])

            let picked = try #require(model.directories.first)
            model.selectProject(picked)
            #expect(model.step == .configure)
            #expect(model.name == "StudioNotes")
            #expect(model.hostMount == "~/Documents/StudioNotes")
            #expect(model.canCreate)

            // Wait through the 250 ms validation debounce so GET /host/path/status completes.
            #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
                !model.isCheckingHostMount && model.folderCheck == .valid
            })
            #expect(model.canCreate)

            let created = try #require(await model.create())
            #expect(created.name == "StudioNotes")
            #expect(created.hostMount == candidateURL.path)
            #expect(try await fixture.apiClient.listDirectories().isEmpty)

            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("DeviceHostTransport supplies localWorkspaceRoot to FileViewerViewController.Services without registry lookups")
    func transportSuppliesLocalWorkspaceRootToFileViewerServices() async throws {
        let fixture = try Fixture()
        do {
            let connection = ServerConnection()
            let deviceCredentials = DeviceHostIdentity.makePairedServer().credentials
            _ = fixture.transport.configure(connection, for: deviceCredentials)

            let services = FileViewerViewController.Services(connection: connection)
            let expected = try #require(await fixture.server.workspaceFolderURL(for: DeviceHostIdentity.defaultWorkspaceId))
            let resolved = await services.localWorkspaceRoot(DeviceHostIdentity.defaultWorkspaceId)
            #expect(resolved == expected)
            #expect(await services.localWorkspaceRoot("missing-workspace") == nil)

            let remoteCredentials = ServerCredentials(
                host: "remote.example.test",
                port: 7749,
                token: "tok",
                name: "Remote",
                scheme: .https,
                serverFingerprint: "sha256:remote"
            )
            _ = fixture.transport.configure(connection, for: remoteCredentials)
            #expect(await services.localWorkspaceRoot(DeviceHostIdentity.defaultWorkspaceId) == nil)

            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    @Test("DeviceHostTransport folds deviceHostFauxReply launch argument into fauxStepsJSON")
    func transportFoldsFauxReplyIntoFauxStepsJSON() throws {
        let suiteName = "oppi.tests.faux-steps.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(DeviceHostTransport.fauxStepsJSON(from: defaults) == nil)

        defaults.set("hello from faux", forKey: "oppi.deviceHostFauxReply")
        let encoded = try #require(DeviceHostTransport.fauxStepsJSON(from: defaults))
        let decoded = try JSONDecoder().decode([[String: String]].self, from: Data(encoded.utf8))
        #expect(decoded.count == 64)
        #expect(decoded.first == ["type": "text", "text": "hello from faux"])

        let explicitSteps = #"[{"type":"text","text":"explicit"}]"#
        defaults.set(explicitSteps, forKey: "oppi.deviceHostFauxSteps")
        #expect(DeviceHostTransport.fauxStepsJSON(from: defaults) == explicitSteps)
    }
}
