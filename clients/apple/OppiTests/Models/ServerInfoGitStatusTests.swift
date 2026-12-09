import Foundation
import Testing
@testable import Oppi

@Suite("ServerInfo presentation helpers")
struct ServerInfoTests {
    @Test func uptimeLabelFormatsDaysHoursMinutesAndSeconds() {
        let daySample = makeServerInfo(uptime: 2 * 86_400 + 3 * 3_600 + 12 * 60 + 9)
        #expect(daySample.uptimeLabel == "2d 3h")

        let hourSample = makeServerInfo(uptime: 5 * 3_600 + 27 * 60 + 4)
        #expect(hourSample.uptimeLabel == "5h 27m")

        let minuteSample = makeServerInfo(uptime: 8 * 60 + 6)
        #expect(minuteSample.uptimeLabel == "8m 6s")

        let secondSample = makeServerInfo(uptime: 42)
        #expect(secondSample.uptimeLabel == "42s")
    }

    @Test func platformLabelMapsKnownPlatformsAndFallsBack() {
        #expect(makeServerInfo(os: "darwin", arch: "arm64").platformLabel == "macOS arm64")
        #expect(makeServerInfo(os: "linux", arch: "x64").platformLabel == "Linux x64")
        #expect(makeServerInfo(os: "win32", arch: "x64").platformLabel == "Windows x64")
        #expect(makeServerInfo(os: "freebsd", arch: "arm64").platformLabel == "freebsd arm64")
    }

    @Test func decodeServerInfoWithOptionalSections() throws {
        let json = Data("""
        {
          "name": "oppi",
          "version": "1.2.3",
          "uptime": 3661,
          "os": "darwin",
          "arch": "arm64",
          "hostname": "mac-studio",
          "nodeVersion": "v24.1.0",
          "piVersion": "0.7.1",
          "configVersion": 5,
          "identity": {
            "fingerprint": "abc123",
            "keyId": "main",
            "algorithm": "ed25519"
          },
          "stats": {
            "workspaceCount": 3,
            "activeSessionCount": 2,
            "totalSessionCount": 9,
            "skillCount": 12,
            "modelCount": 6
          }
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(ServerInfo.self, from: json)
        #expect(decoded.name == "oppi")
        #expect(decoded.identity?.fingerprint == "abc123")
        #expect(decoded.piVersion == "0.7.1")
        #expect(decoded.capabilities == nil)
        #expect(decoded.stats.workspaceCount == 3)
    }

    @Test func decodeServerInfoStreamCapabilities() throws {
        let json = Data("""
        {
          "name": "oppi",
          "version": "1.2.3",
          "uptime": 3661,
          "os": "darwin",
          "arch": "arm64",
          "hostname": "mac-studio",
          "nodeVersion": "v24.1.0",
          "piVersion": "0.7.1",
          "configVersion": 5,
          "capabilities": {
            "sessionStream": { "version": 1 },
            "dictationStream": { "version": 1 },
            "appEventStream": { "version": 1 },
            "liveVoice": { "version": 1 },
            "extensionNativeUI": {
              "version": 1,
              "capabilities": [
                "extension-native-ui:v1:text-fallback",
                "extension-native-ui:v1:prompt-native",
                "extension-native-ui:v1:surface-native",
                "extension-native-ui:v1:osc8-links"
              ]
            }
          },
          "stats": {
            "workspaceCount": 3,
            "activeSessionCount": 2,
            "totalSessionCount": 9,
            "skillCount": 12,
            "modelCount": 6
          }
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(ServerInfo.self, from: json)
        #expect(decoded.capabilities?.sessionStream?.version == 1)
        #expect(decoded.capabilities?.dictationStream?.version == 1)
        #expect(decoded.capabilities?.appEventStream?.version == 1)
        #expect(decoded.capabilities?.liveVoice?.version == 1)
        #expect(decoded.capabilities?.hasRequiredSplitStreamCapabilities == true)
    }

    @Test func decodeVoiceBackendsIncludingUnknownState() throws {
        func info(_ voiceBackends: String) -> Data {
            Data("""
            {
              "name": "oppi", "version": "0.53.0", "uptime": 1, "os": "darwin", "arch": "arm64",
              "hostname": "h", "nodeVersion": "v24", "piVersion": "1", "configVersion": 2,
              "capabilities": { "sessionStream": { "version": 1 } },
              "stats": { "workspaceCount": 0, "activeSessionCount": 0, "totalSessionCount": 0,
                         "skillCount": 0, "modelCount": 0 }
              \(voiceBackends)
            }
            """.utf8)
        }

        let decoded = try JSONDecoder().decode(ServerInfo.self, from: info("""
        , "voiceBackends": [
          { "feature": "dictation", "label": "Dictation", "state": "ready",
            "target": "http://127.0.0.1:7936", "checkedAt": 1792431234567 },
          { "feature": "speech", "label": "Read aloud", "state": "unreachable",
            "target": "http://127.0.0.1:7938", "detail": "connect ECONNREFUSED 127.0.0.1:7938" },
          { "feature": "liveVoice", "label": "Live Voice", "state": "warming_up" },
          { "feature": "karaoke", "label": "Karaoke", "state": "needs_credentials", "target": "xAI" }
        ]
        """))
        let backends = try #require(decoded.voiceBackends)
        #expect(backends.map(\.label) == ["Dictation", "Read aloud", "Live Voice", "Karaoke"])
        #expect(backends.map(\.health) == [.ready, .unreachable, .unknown, .needsCredentials])
        #expect(backends[0].checkedAt == 1_792_431_234_567)
        #expect(backends[1].detail == "connect ECONNREFUSED 127.0.0.1:7938")
        #expect(backends[2].target == nil && backends[2].detail == nil)

        // An older server sends no list: the About page hides the Voice section.
        #expect(try JSONDecoder().decode(ServerInfo.self, from: info("")).voiceBackends == nil)
    }

    /// About This Server → Voice: only `ready` reads as available, states the owner can fix
    /// read as needing attention, and an unknown state from a newer server reads as not
    /// available. Each state has its own symbol.
    @Test func voiceBackendPresentationMapsEveryState() {
        func presentation(_ state: String) -> VoiceBackendPresentation {
            VoiceBackendPresentation(ServerInfo.VoiceBackend(feature: "f", label: "F", state: state).health)
        }
        let cases: [(state: String, available: Bool, attention: Bool)] = [
            ("ready", true, false),
            ("checking", false, false),
            ("unreachable", false, true),
            ("needs_credentials", false, true),
            ("not_configured", false, false),
            ("degraded", false, false),
        ]
        for (state, available, attention) in cases {
            #expect(presentation(state).isAvailable == available, "\(state)")
            #expect(presentation(state).needsAttention == attention, "\(state)")
        }
        #expect(Set(cases.map { presentation($0.state).symbol }).count == cases.count)
    }

    @Test func requiredSplitStreamCapabilitiesIgnoreOptionalAudio() {
        let capabilities = ServerInfo.Capabilities(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: nil
        )

        #expect(capabilities.hasRequiredSplitStreamCapabilities)
        #expect(capabilities.missingRequiredSplitStreamCapabilities.isEmpty)
    }

    @Test func requiredSplitStreamCapabilitiesReportMissingServerUpdatePieces() {
        let capabilities = ServerInfo.Capabilities(
            sessionStream: nil,
            dictationStream: nil,
            appEventStream: nil
        )

        #expect(capabilities.missingRequiredSplitStreamCapabilities == [
            "sessionStream",
        ])
        #expect(!capabilities.hasRequiredSplitStreamCapabilities)
        #expect(ServerInfo.Capabilities.missingRequiredSplitStreamCapabilities(in: nil) == [
            "sessionStream",
        ])
    }

    @Test func providerQuotaSectionPresentationRequiresAuthUsageOrError() {
        #expect(makeProviderQuota().shouldPresentSection == false)
        #expect(makeProviderQuota(authenticated: true).shouldPresentSection)
        #expect(makeProviderQuota(error: "network timeout").shouldPresentSection)
        #expect(makeProviderQuota(windows: [makeQuotaWindow(remainingPercent: 75)]).shouldPresentSection)
    }

    @Test func providerQuotaBadgesOnlyAppearForAuthenticatedMatchingProvider() {
        let quotas = ProviderQuotasInfo(
            providers: [
                makeProviderQuota(
                    providerId: "openai-codex",
                    displayName: "Codex",
                    authenticated: true,
                    windows: [
                        makeQuotaWindow(key: "five_hour", shortLabel: "5h", remainingPercent: 62),
                        makeQuotaWindow(
                            key: "weekly",
                            shortLabel: "7d",
                            limitWindowSeconds: 7 * 24 * 60 * 60,
                            remainingPercent: 18,
                            includeWeekdayInReset: true
                        ),
                    ]
                ),
                makeProviderQuota(
                    providerId: "xai",
                    displayName: "xAI",
                    authenticated: true,
                    windows: [
                        makeQuotaWindow(
                            key: "weekly",
                            shortLabel: "7d",
                            limitWindowSeconds: 7 * 24 * 60 * 60,
                            remainingPercent: 76,
                            includeWeekdayInReset: true
                        ),
                    ]
                ),
            ],
            fetchedAt: 0
        )

        #expect(quotas.providerBadges(for: "anthropic").isEmpty)
        #expect(makeProviderQuota(authenticated: false).providerBadges().isEmpty)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // Compact (picker default): the tightest window only.
        #expect(quotas.providerBadges(for: "openai-codex", relativeTo: now) == [
            .init(label: "7d 18% left · now", accessibilityLabel: "7d 18% left, resets now", tone: .red),
        ])
        #expect(quotas.providerBadges(for: "xai", relativeTo: now) == [
            .init(label: "7d 76% left · now", accessibilityLabel: "7d 76% left, resets now", tone: .green),
        ])
        // Detail: every window, shortest first.
        #expect(quotas.providerBadges(
            for: "openai-codex",
            presentation: .detail,
            relativeTo: now
        ) == [
            .init(label: "5h 62% left · now", accessibilityLabel: "5h 62% left, resets now", tone: .green),
            .init(label: "7d 18% left · now", accessibilityLabel: "7d 18% left, resets now", tone: .red),
        ])
    }

    @Test func providerQuotaBadgeToneThresholdsMatchUiColors() {
        #expect(ProviderQuota.badgeTone(for: 80) == .green)
        #expect(ProviderQuota.badgeTone(for: 50) == .orange)
        #expect(ProviderQuota.badgeTone(for: 20) == .red)
    }

    @Test func behindPaceShowsAPlainBudgetAndKeepsTheRatioForVoiceOver() {
        let beforeReset = Date(timeIntervalSince1970: 1_699_990_000)
        let short = makeQuotaWindow(remainingPercent: 54, pacing: makePacing("conserve", supplyRatio: 0.54, burn: 0.96))
        #expect(short.paceLabel(at: beforeReset) == "Behind pace · ≈1.0%/hour to last until reset")
        #expect(short.pacing?.accessibilityLabel == "Behind pace, supply ratio 0.54")
        #expect(short.tone(at: beforeReset) == .orange)

        // Windows longer than a day budget per day.
        let weekly = makeQuotaWindow(
            key: "weekly", shortLabel: "7d", limitWindowSeconds: 7 * 24 * 60 * 60,
            remainingPercent: 15, pacing: makePacing("conserve", supplyRatio: 0.4, burn: 0.0667)
        )
        #expect(weekly.paceLabel(at: beforeReset) == "Behind pace · ≈1.6%/day to last until reset")
        #expect(weekly.tone(at: beforeReset) == .red)

        let ahead = makeQuotaWindow(remainingPercent: 80, pacing: makePacing("plenty", supplyRatio: 1.6, burn: 8))
        #expect(ahead.paceLabel(at: beforeReset) == "Ahead of pace")
        #expect(ahead.tone(at: beforeReset) == .green)
        let even = makeQuotaWindow(remainingPercent: 50, pacing: makePacing("on_pace", supplyRatio: 1, burn: 5))
        #expect(even.paceLabel(at: beforeReset) == "On pace")
        #expect(even.tone(at: beforeReset) == .blue)
    }

    @Test @MainActor func untouchedOrResetWindowsShowNoPaceVerdict() {
        let reset = Date(timeIntervalSince1970: 1_700_000_000)
        let untouched = makeQuotaWindow(remainingPercent: 100, pacing: makePacing("on_pace", supplyRatio: 1, burn: 20))
        #expect(untouched.paceLabel(at: reset.addingTimeInterval(-3600)) == nil)
        // No verdict, so the share left colors it: green, not On pace blue.
        #expect(untouched.tone(at: reset.addingTimeInterval(-3600)) == .green)

        // A reading taken before the reset still says Behind pace; once the reset passes it is stale.
        let stale = makeQuotaWindow(remainingPercent: 10, pacing: makePacing("conserve", supplyRatio: 0.2, burn: 2))
        #expect(stale.paceLabel(at: reset.addingTimeInterval(-3600)) != nil)
        #expect(stale.paceLabel(at: reset.addingTimeInterval(60)) == nil)
        #expect(stale.hasReset(at: reset.addingTimeInterval(60)))
        #expect(ProviderQuotaWindowView.resetLabel(for: stale, now: reset.addingTimeInterval(60)) == "Reset — refreshing")
    }

    @Test @MainActor func resetLabelLeadsWithTheCountdown() {
        let reset = Date(timeIntervalSince1970: 1_700_000_000)
        let window = makeQuotaWindow(remainingPercent: 40)
        #expect(ProviderQuotaWindowView.resetLabel(for: window, now: reset.addingTimeInterval(-30 * 60)) == "resets in 30m")
        let later = ProviderQuotaWindowView.resetLabel(for: window, now: reset.addingTimeInterval(-(4 * 3600 + 59 * 60)))
        #expect(later?.hasPrefix("resets in 4h 59m · ") == true)
        #expect(ProviderQuotaWindowView.resetLabel(for: makeQuotaWindow(remainingPercent: 40, resetAt: nil), now: reset) == nil)
    }

    @Test func evenPaceTickSitsAtTheShareOfTheWindowStillAhead() {
        let reset = Date(timeIntervalSince1970: 1_700_000_000)
        let window = makeQuotaWindow(remainingPercent: 86)

        // 5-hour window, 66 minutes to reset: an even spend would leave 22%.
        #expect(window.evenPaceRemainingFraction(at: reset.addingTimeInterval(-66 * 60)) == 0.22)
        // A reset farther out than one window (a provider's grace period) pins to the end.
        #expect(window.evenPaceRemainingFraction(at: reset.addingTimeInterval(-6 * 3600)) == 1)
        // At or past the reset, and without a window length or reset, there is no tick.
        #expect(window.evenPaceRemainingFraction(at: reset) == nil)
        #expect(makeQuotaWindow(limitWindowSeconds: nil, remainingPercent: 86).evenPaceRemainingFraction(at: reset) == nil)
        #expect(makeQuotaWindow(limitWindowSeconds: 0, remainingPercent: 86)
            .evenPaceRemainingFraction(at: reset.addingTimeInterval(-60)) == nil)
        #expect(makeQuotaWindow(remainingPercent: 86, resetAt: nil).evenPaceRemainingFraction(at: reset) == nil)
    }

    @Test func providerQuotaPacingDecodesSnapshotFields() throws {
        let json = Data("""
        {
          "providerId": "example",
          "displayName": "Example",
          "authenticated": true,
          "planType": null,
          "windows": [{
            "key": "hourly",
            "shortLabel": "1h",
            "title": "Hourly",
            "usedPercent": 46,
            "remainingPercent": 54,
            "limitWindowSeconds": 3600,
            "resetAt": 203309,
            "includeWeekdayInReset": false,
            "pacing": {
              "source": "snapshot",
              "status": "conserve",
              "timeRemainingSeconds": 202309,
              "supplyRatio": 0.54,
              "targetBurnPercentPerHour": 0.96,
              "recentBurnPercentPerHour": null,
              "paceRatio": null,
              "projectedExhaustionAt": null,
              "projectedRemainingPercent": null
            }
          }],
          "credits": null,
          "prepaidBalanceCents": null,
          "fetchedAt": 1000000,
          "error": null
        }
        """.utf8)

        let quota = try JSONDecoder().decode(ProviderQuota.self, from: json)
        #expect(quota.windows.first?.pacing?.source == "snapshot")
        #expect(quota.windows.first?.pacing?.supplyRatio == 0.54)
        #expect(quota.windows.first?.pacing?.statusLabel == "Behind pace")
    }

    @Test func providerQuotaPacingMissingOrUnknownUsesUnknownLabel() {
        let missing = makeQuotaWindow(remainingPercent: 54)
        let unknown = makeQuotaWindow(
            remainingPercent: 54,
            pacing: .init(
                source: "unknown",
                status: "unknown",
                timeRemainingSeconds: nil,
                supplyRatio: nil,
                targetBurnPercentPerHour: nil,
                recentBurnPercentPerHour: nil,
                paceRatio: nil,
                projectedExhaustionAt: nil,
                projectedRemainingPercent: nil
            )
        )

        let now = Date(timeIntervalSince1970: 1_699_990_000)
        #expect(missing.paceLabel(at: now) == nil)
        #expect(unknown.paceLabel(at: now) == nil)
        #expect(unknown.tone(at: now) == .green)
    }

    @Test func providerQuotaWindowsSortShortestFirstAndCompactTakesOne() {
        let quota = makeProviderQuota(
            authenticated: true,
            windows: [
                makeQuotaWindow(
                    key: "monthly",
                    shortLabel: "30d",
                    limitWindowSeconds: 30 * 24 * 60 * 60,
                    remainingPercent: 40
                ),
                makeQuotaWindow(
                    key: "weekly",
                    shortLabel: "7d",
                    limitWindowSeconds: 7 * 24 * 60 * 60,
                    remainingPercent: 55
                ),
                makeQuotaWindow(
                    key: "five_hour",
                    shortLabel: "5h",
                    limitWindowSeconds: 5 * 60 * 60,
                    remainingPercent: 70
                ),
                makeQuotaWindow(
                    key: "unknown",
                    shortLabel: "?",
                    limitWindowSeconds: nil,
                    remainingPercent: 90
                ),
            ]
        )

        #expect(quota.detailWindows.map(\.key) == ["five_hour", "weekly", "monthly", "unknown"])
        // Compact shows the least left, not the shortest period.
        #expect(quota.compactWindows.map(\.key) == ["monthly"])
        #expect(quota.windows(for: .compact(limit: 2)).map(\.key) == ["monthly", "weekly"])
    }

    @Test func compactPicksABehindPaceWindowBeforeALowerOne() {
        let quota = makeProviderQuota(
            authenticated: true,
            windows: [
                makeQuotaWindow(remainingPercent: 60, pacing: makePacing("conserve", supplyRatio: 0.6, burn: 12)),
                makeQuotaWindow(
                    key: "weekly", shortLabel: "7d", limitWindowSeconds: 7 * 24 * 60 * 60,
                    remainingPercent: 30, pacing: makePacing("plenty", supplyRatio: 3, burn: 1)
                ),
            ]
        )
        #expect(quota.compactWindows.map(\.key) == ["five_hour"])
    }

    @Test func providerQuotaBadgesIncludeCompactResetCountdowns() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let quota = makeProviderQuota(
            authenticated: true,
            windows: [
                makeQuotaWindow(remainingPercent: 62, resetAt: 1_700_008_100),
                makeQuotaWindow(
                    key: "weekly",
                    shortLabel: "7d",
                    limitWindowSeconds: 7 * 24 * 60 * 60,
                    remainingPercent: 18,
                    resetAt: 1_700_273_600
                ),
            ]
        )

        #expect(quota.providerBadges(relativeTo: now) == [
            .init(label: "7d 18% left · 3d 4h", accessibilityLabel: "7d 18% left, resets in 3 days 4 hours", tone: .red),
        ])
        #expect(quota.providerBadges(presentation: .detail, relativeTo: now) == [
            .init(
                label: "5h 62% left · 2h 15m",
                accessibilityLabel: "5h 62% left, resets in 2 hours 15 minutes",
                tone: .green
            ),
            .init(label: "7d 18% left · 3d 4h", accessibilityLabel: "7d 18% left, resets in 3 days 4 hours", tone: .red),
        ])
    }

    @Test func providerQuotaResetCountdownHandlesBoundariesAndMissingDates() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let quota = makeProviderQuota(
            authenticated: true,
            windows: [
                makeQuotaWindow(
                    key: "elapsed",
                    shortLabel: "1h",
                    limitWindowSeconds: 3600,
                    remainingPercent: 90,
                    resetAt: 1_699_999_999
                ),
                makeQuotaWindow(
                    key: "seconds",
                    shortLabel: "1h",
                    limitWindowSeconds: 3600,
                    remainingPercent: 80,
                    resetAt: 1_700_000_030
                ),
                makeQuotaWindow(
                    key: "hour",
                    shortLabel: "5h",
                    limitWindowSeconds: 5 * 60 * 60,
                    remainingPercent: 70,
                    resetAt: 1_700_003_600
                ),
                makeQuotaWindow(
                    key: "missing",
                    shortLabel: "7d",
                    limitWindowSeconds: 7 * 24 * 60 * 60,
                    remainingPercent: 60,
                    resetAt: nil
                ),
            ]
        )

        #expect(quota.providerBadges(presentation: .detail, relativeTo: now).map(\.label) == [
            "1h 90% left · now",
            "1h 80% left · 1m",
            "5h 70% left · 1h",
            "7d 60% left",
        ])
        #expect(quota.providerBadges(relativeTo: now).map(\.label) == [
            "7d 60% left",
        ])
    }

    private func makePacing(_ status: String, supplyRatio: Double, burn: Double) -> ProviderQuota.Window.Pacing {
        .init(
            source: "snapshot",
            status: status,
            timeRemainingSeconds: 3600,
            supplyRatio: supplyRatio,
            targetBurnPercentPerHour: burn,
            recentBurnPercentPerHour: nil,
            paceRatio: nil,
            projectedExhaustionAt: nil,
            projectedRemainingPercent: nil
        )
    }

    private func makeServerInfo(uptime: Int = 0, os: String = "darwin", arch: String = "arm64") -> ServerInfo {
        ServerInfo(
            name: "oppi",
            version: "1.0.0",
            uptime: uptime,
            os: os,
            arch: arch,
            hostname: "host",
            nodeVersion: "v24",
            piVersion: "0.1.0",
            configVersion: 1,
            identity: nil,
            uploadProtocol: nil,
            images: nil,
            capabilities: nil,
            stats: .init(workspaceCount: 0, activeSessionCount: 0, totalSessionCount: 0, skillCount: 0, modelCount: 0)
        )
    }

    private func makeProviderQuota(
        providerId: String = "openai-codex",
        displayName: String = "Codex",
        authenticated: Bool = false,
        windows: [ProviderQuota.Window] = [],
        error: String? = nil
    ) -> ProviderQuota {
        ProviderQuota(
            providerId: providerId,
            displayName: displayName,
            authenticated: authenticated,
            planType: nil,
            windows: windows,
            credits: nil,
            prepaidBalanceCents: nil,
            fetchedAt: 0,
            error: error
        )
    }

    private func makeQuotaWindow(
        key: String = "five_hour",
        shortLabel: String = "5h",
        title: String? = nil,
        limitWindowSeconds: Int? = 5 * 60 * 60,
        remainingPercent: Double,
        includeWeekdayInReset: Bool = false,
        resetAt: Int? = 1_700_000_000,
        pacing: ProviderQuota.Window.Pacing? = nil
    ) -> ProviderQuota.Window {
        ProviderQuota.Window(
            key: key,
            shortLabel: shortLabel,
            title: title ?? shortLabel,
            usedPercent: 100 - remainingPercent,
            remainingPercent: remainingPercent,
            limitWindowSeconds: limitWindowSeconds,
            resetAt: resetAt,
            includeWeekdayInReset: includeWeekdayInReset,
            pacing: pacing
        )
    }
}

@Suite("GitStatus and ExtensionInfo helpers")
struct ServerInfoGitStatusTests {
    @Test func emptyStatusIsCleanAndHasZeroCounts() {
        let status = GitStatus(
            isGitRepo: false,
            branch: nil,
            headSha: nil,
            ahead: nil,
            behind: nil,
            dirtyCount: 0,
            untrackedCount: 0,
            stagedCount: 0,
            files: [],
            totalFiles: 0,
            addedLines: 0,
            removedLines: 0,
            stashCount: 0,
            lastCommitMessage: nil,
            lastCommitDate: nil,
            recentCommits: []
        )

        #expect(status.isGitRepo == false)
        #expect(status.uncommittedCount == 0)
        #expect(status.isClean == true)
    }

    @Test func uncommittedCountTracksTotalFiles() {
        let status = GitStatus(
            isGitRepo: true,
            branch: "main",
            headSha: "abc123",
            ahead: 1,
            behind: 0,
            dirtyCount: 2,
            untrackedCount: 1,
            stagedCount: 1,
            files: [],
            totalFiles: 4,
            addedLines: 10,
            removedLines: 3,
            stashCount: 0,
            lastCommitMessage: "feat: test",
            lastCommitDate: "2026-03-05T00:00:00Z",
            recentCommits: []
        )

        #expect(status.uncommittedCount == 4)
        #expect(status.isClean == false)
    }

    @Test(arguments: [
        (" M", "Modified"),
        ("A ", "Added"),
        ("D ", "Deleted"),
        ("R ", "Renamed"),
        ("C ", "Copied"),
        ("??", "Untracked"),
        ("!!", "Ignored"),
        ("UU", "Conflict"),
        ("AA", "Conflict"),
        ("DD", "Conflict"),
        ("XY", "Changed"),
    ])
    func fileStatusLabelMapping(status: String, expected: String) {
        let file = GitFileStatus(status: status, path: "README.md", addedLines: nil, removedLines: nil)
        #expect(file.label == expected)
        #expect(file.id == "README.md")
    }

    @Test func extensionInfoIdUsesName() {
        let ext = ExtensionInfo(name: "search", path: "~/.pi/agent/extensions/search", kind: "directory", source: "pi")
        #expect(ext.id == "search")
    }

    @Test func extensionInfoSubtitleShowsLocation() {
        let global = ExtensionInfo(name: "search", path: "/Users/me/.pi/agent/extensions/search", kind: "directory", source: "pi")
        let project = ExtensionInfo(name: "local", path: "/Users/me/workspace/oppi/.pi/extensions/local.ts", kind: "file", source: "pi")

        #expect(global.locationLabel == "~/.pi/agent/extensions")
        #expect(project.locationLabel == ".pi/extensions")
        #expect(project.subtitle == ".pi/extensions · file")
    }

    @Test func extensionInfoOppiSource() {
        let oppi = ExtensionInfo(name: "ask", path: "oppi-server", kind: "built-in", source: "oppi")
        #expect(oppi.isOppi)
        #expect(oppi.locationLabel == "oppi")
        #expect(oppi.subtitle == "built-in")

        let pi = ExtensionInfo(name: "memory", path: "~/.pi/agent/extensions/memory.ts", kind: "file", source: "pi")
        #expect(!pi.isOppi)
    }

    @Test func extensionInfoRequiresSourceWhenDecoding() {
        let json = #"{"name":"legacy","path":"~/.pi/agent/extensions/legacy.ts","kind":"file"}"#
        #expect((try? JSONDecoder().decode(ExtensionInfo.self, from: Data(json.utf8))) == nil)
    }
}
