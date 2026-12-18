import Foundation
import os
import Testing
import UIKit
@testable import Oppi

@Suite("ModelPickerHeaderView layout and typography", .serialized)
@MainActor
struct ModelPickerHeaderViewTests {
    private let palette = ThemeID.dark.palette

    @Test func providerHeaderTypographyIconDynamicTypeAndTapTarget() throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 600))
        window.traitOverrides.preferredContentSizeCategory = .large
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let header = ModelPickerHeaderView(frame: .zero)
        header.layoutMargins = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        host.view.addSubview(header)

        header.configure(
            provider: "anthropic",
            badges: [],
            modelCount: 4,
            hasVisibleModels: true,
            isCollapsed: false,
            isSearching: false,
            isEnabled: true,
            palette: palette,
            onToggle: {}
        )

        let fittedLarge = sizeAndLayout(header, width: 335)
        #expect(fittedLarge.height >= 44, "Collapsible provider header must meet 44pt HIG minimum: \(fittedLarge.height)")

        let nameLabel = try #require(label(withText: "Anthropic", in: header))
        #expect(nameLabel.adjustsFontForContentSizeCategory)
        #expect(abs(nameLabel.font.pointSize - 15) < 0.5, "Expected 15pt .subheadline at .large, got \(nameLabel.font.pointSize)")
        let weight = fontWeight(of: nameLabel.font)
        #expect(weight == UIFont.Weight.semibold.rawValue, "Expected semibold weight (\(UIFont.Weight.semibold.rawValue)), got \(String(describing: weight))")
        #expect(nameLabel.textColor == palette.ui.fg)

        let iconView = try #require(providerIconView(in: header))
        #expect(abs(iconView.bounds.width - 16) < 0.5)
        #expect(abs(iconView.bounds.height - 16) < 0.5)
        let iconImage = try #require(iconView.image)
        #expect(abs(iconImage.size.width - 16) < 0.5)
        #expect(abs(iconImage.size.height - 16) < 0.5)

        let nameFrame = nameLabel.convert(nameLabel.bounds, to: header)
        let iconFrame = iconView.convert(iconView.bounds, to: header)
        let topGap = nameFrame.minY
        let bottomGap = header.bounds.height - nameFrame.maxY
        #expect(topGap >= 16 - 0.5, "Top gap must be at least 16pt, got \(topGap)")
        #expect(abs(bottomGap - 8) < 0.5, "Bottom gap should hug rows at 8pt, got \(bottomGap)")
        #expect(topGap > bottomGap, "Asymmetric spacing must put more room above than below")
        #expect(abs(iconFrame.midY - nameFrame.midY) < 1.0, "16pt icon and 15pt title must align vertically")
        #expect(abs((nameFrame.minX - iconFrame.maxX) - 8) < 0.5, "Expected 8pt gap between icon and title")

        // Smaller Dynamic Type still keeps ≥ 44pt tap target and exact bottom grouping.
        window.traitOverrides.preferredContentSizeCategory = .extraSmall
        header.traitOverrides.preferredContentSizeCategory = .extraSmall
        window.layoutIfNeeded()
        let fittedSmall = sizeAndLayout(header, width: 335)
        #expect(fittedSmall.height >= 44, "Header must stay >= 44pt at .extraSmall, got \(fittedSmall.height)")
        let smallIconBottomGap = header.bounds.height - iconView.convert(iconView.bounds, to: header).maxY
        #expect(abs(smallIconBottomGap - 8) < 0.5, "Bottom gap stays 8pt at .extraSmall, got \(smallIconBottomGap)")

        // Larger Dynamic Type scales the title font and grows the header above 44pt with 16pt top / 8pt bottom.
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        header.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        window.layoutIfNeeded()
        let fittedAX = sizeAndLayout(header, width: 335)
        #expect(nameLabel.font.pointSize > 15, "Dynamic Type must scale .subheadline above 15pt, got \(nameLabel.font.pointSize)")
        #expect(fittedAX.height > 44, "AX size should grow header past 44pt, got \(fittedAX.height)")
        let axNameFrame = nameLabel.convert(nameLabel.bounds, to: header)
        #expect(abs(axNameFrame.minY - 16) < 0.5, "AX top gap should be 16pt, got \(axNameFrame.minY)")
        #expect(abs((header.bounds.height - axNameFrame.maxY) - 8) < 0.5, "AX bottom gap should be 8pt, got \(header.bounds.height - axNameFrame.maxY)")
    }

    @Test func recentHeaderMatchesTypographyAndClearsReusedWrappedPills() throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 600))
        window.traitOverrides.preferredContentSizeCategory = .large
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let header = ModelPickerHeaderView(frame: .zero)
        header.layoutMargins = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        host.view.addSubview(header)

        // First configure with wide badges that wrap onto a second row.
        header.configure(
            provider: "openai-codex",
            badges: [
                .init(label: "5h 98% · 2h", accessibilityLabel: "5 hour 98 percent", tone: .green),
                .init(label: "7d 85% · 3d", accessibilityLabel: "7 day 85 percent", tone: .orange),
            ],
            modelCount: 12,
            hasVisibleModels: true,
            isCollapsed: false,
            isSearching: false,
            isEnabled: true,
            palette: palette,
            onToggle: {}
        )
        let wrappedHeight = sizeAndLayout(header, width: 320).height
        #expect(wrappedHeight > 55, "Wrapped pills should produce a two-row header: \(wrappedHeight)")

        // Reuse the same view for the non-collapsible Recent header.
        header.configure(recentWith: palette)
        let recentHeight = sizeAndLayout(header, width: 320).height
        #expect(recentHeight < wrappedHeight, "Reused Recent header must drop wrapped pillsRow: \(recentHeight) vs \(wrappedHeight)")
        #expect(recentHeight >= 44 && recentHeight <= 46, "Recent header should return to single-row height: \(recentHeight)")

        let recentLabel = try #require(label(withText: "Recent", in: header))
        #expect(abs(recentLabel.font.pointSize - 15) < 0.5)
        #expect(fontWeight(of: recentLabel.font) == UIFont.Weight.semibold.rawValue)
        #expect(recentLabel.textColor == palette.ui.fg)
        #expect(providerIconView(in: header) == nil)
    }

    @Test func narrowPhoneInlineWrappedAndVerticalQuotaPillsDoNotClip() throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 600))
        window.traitOverrides.preferredContentSizeCategory = .large
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let header = ModelPickerHeaderView(frame: .zero)
        header.layoutMargins = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        host.view.addSubview(header)

        // 1. Compact badge fits inline on narrow iPhone (335pt header, 303pt content width).
        header.configure(
            provider: "anthropic",
            badges: [
                .init(label: "5h 98%", accessibilityLabel: "5 hour 98 percent", tone: .green),
            ],
            modelCount: 4,
            hasVisibleModels: true,
            isCollapsed: false,
            isSearching: false,
            isEnabled: true,
            palette: palette,
            onToggle: {}
        )
        let inlineSize = sizeAndLayout(header, width: 335)
        #expect(inlineSize.height >= 44 && inlineSize.height <= 46, "Inline pill stays single-row: \(inlineSize.height)")

        let inlineName = try #require(label(withText: "Anthropic", in: header))
        let inlinePill = try #require(label(withText: "5h 98%", in: header))
        #expect(inlinePill.adjustsFontForContentSizeCategory)
        let inlineCount = try #require(label(withText: "4", in: header))
        let inlineIcon = try #require(providerIconView(in: header))
        let inlineChevron = try #require(chevronView(in: header))
        let contentBox = header.layoutMarginsGuide.layoutFrame

        let iconRect = inlineIcon.convert(inlineIcon.bounds, to: header)
        let nameRect = inlineName.convert(inlineName.bounds, to: header)
        let pillRect = inlinePill.convert(inlinePill.bounds, to: header)
        let countRect = inlineCount.convert(inlineCount.bounds, to: header)
        let chevronRect = inlineChevron.convert(inlineChevron.bounds, to: header)

        #expect(abs(pillRect.midY - nameRect.midY) < 2.0, "Single compact pill must sit inline with provider name")
        #expect(inlineName.bounds.width >= ceil(inlineName.intrinsicContentSize.width) - 1, "Provider name must not clip when pills fit inline")
        #expect(iconRect.maxX <= nameRect.minX + 0.5)
        #expect(nameRect.maxX <= pillRect.minX + 0.5)
        #expect(pillRect.maxX <= countRect.minX + 0.5)
        #expect(countRect.maxX <= chevronRect.minX + 0.5)
        #expect(chevronRect.maxX <= contentBox.maxX + 0.5, "Chevron must stay inside margins: \(chevronRect.maxX) vs \(contentBox.maxX)")

        // 2. Longer provider + two detailed pills wrap cleanly below topRow on narrow iPhone.
        header.configure(
            provider: "openai-codex",
            badges: [
                .init(label: "5h 98% · 2h", accessibilityLabel: "5 hour 98 percent", tone: .green),
                .init(label: "7d 85% · 3d", accessibilityLabel: "7 day 85 percent", tone: .orange),
            ],
            modelCount: 12,
            hasVisibleModels: true,
            isCollapsed: false,
            isSearching: false,
            isEnabled: true,
            palette: palette,
            onToggle: {}
        )
        let wrappedSize = sizeAndLayout(header, width: 320)
        #expect(wrappedSize.height >= 60, "Wrapped pills must expand header height: \(wrappedSize.height)")

        let wrappedName = try #require(label(withText: providerDisplayLabel("openai-codex"), in: header))
        let firstPill = try #require(label(withText: "5h 98% · 2h", in: header))
        let secondPill = try #require(label(withText: "7d 85% · 3d", in: header))
        let wrappedChevron = try #require(chevronView(in: header))
        let wrappedBox = header.layoutMarginsGuide.layoutFrame

        let wrappedNameRect = wrappedName.convert(wrappedName.bounds, to: header)
        let firstPillRect = firstPill.convert(firstPill.bounds, to: header)
        let secondPillRect = secondPill.convert(secondPill.bounds, to: header)
        let wrappedChevronRect = wrappedChevron.convert(wrappedChevron.bounds, to: header)

        #expect(firstPillRect.minY >= wrappedNameRect.maxY, "Wrapped pills must sit below the title row")
        #expect(abs(firstPillRect.midY - secondPillRect.midY) < 2.0, "Two wrapped pills sit side by side when they fit")
        #expect(wrappedName.bounds.width >= ceil(wrappedName.intrinsicContentSize.width) - 1, "Wrapped layout must leave title unclipped")
        #expect(secondPillRect.maxX <= wrappedBox.maxX + 0.5, "Wrapped pills must not clip trailing margin")
        #expect(wrappedChevronRect.maxX <= wrappedBox.maxX + 0.5)

        // 3. Very narrow width stacks pills vertically instead of overflowing.
        let verticalSize = sizeAndLayout(header, width: 170)
        #expect(verticalSize.height > wrappedSize.height, "Vertically stacked pills must grow header further")
        let stackedFirst = firstPill.convert(firstPill.bounds, to: header)
        let stackedSecond = secondPill.convert(secondPill.bounds, to: header)
        #expect(stackedSecond.minY >= stackedFirst.maxY, "Overflowing pills must stack vertically")
    }

    @Test func modelPickerCollectionViewHeadersRenderAtNarrowIPhoneWidth() throws {
        let recentKey = "RecentModelIDs"
        let savedRecents = UserDefaults.standard.array(forKey: recentKey)
        defer {
            if let savedRecents {
                UserDefaults.standard.set(savedRecents, forKey: recentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: recentKey)
            }
        }
        AppPreferences.RecentModels.record("anthropic/claude-sonnet-4")

        let chatState = ChatSessionState()
        chatState.cachedModels = [
            ModelInfo(id: "claude-sonnet-4", name: "Claude Sonnet 4", provider: "anthropic", contextWindow: 200_000),
            ModelInfo(id: "claude-opus-4", name: "Claude Opus 4", provider: "anthropic", contextWindow: 200_000),
            ModelInfo(id: "gpt-5.4", name: "GPT-5.4", provider: "openai-codex", contextWindow: 272_000),
        ]
        chatState.modelsCacheReady = true

        let picker = ModelPickerViewController(
            currentModel: "anthropic/claude-sonnet-4",
            chatState: chatState,
            apiClient: nil,
            onSelect: { _ in }
        )

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        window.traitOverrides.preferredContentSizeCategory = .large
        window.rootViewController = RouterNavigationController(rootViewController: picker)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        window.layoutIfNeeded()
        picker.view.layoutIfNeeded()

        let headers = allSubviews(of: ModelPickerHeaderView.self, in: picker.view)
        #expect(headers.count >= 2, "Expected Recent and provider section headers, got \(headers.count)")

        for header in headers {
            #expect(header.bounds.height >= 44, "Section header \(header.accessibilityLabel ?? "") height \(header.bounds.height) < 44pt")
        }

        let providerHeaders = headers.filter { ($0.accessibilityLabel ?? "") != "Recent" }
        #expect(!providerHeaders.isEmpty)
        for header in providerHeaders {
            let icon = try #require(providerIconView(in: header))
            #expect(abs(icon.bounds.width - 16) < 0.5)
            #expect(abs(icon.bounds.height - 16) < 0.5)
        }
    }

    @Test func lateArrivingWrappedQuotaPillsExpandCollectionViewHeadersAboveModelRows() async throws {
        let recentKey = "RecentModelIDs"
        let savedRecents = UserDefaults.standard.array(forKey: recentKey)
        defer {
            if let savedRecents {
                UserDefaults.standard.set(savedRecents, forKey: recentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: recentKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: recentKey)

        let models = [
            ModelInfo(id: "claude-sonnet-4", name: "Claude Sonnet 4", provider: "anthropic", contextWindow: 200_000),
            ModelInfo(id: "gpt-5.4", name: "GPT-5.4", provider: "openai-codex", contextWindow: 272_000),
        ]

        let now = Int(Date().timeIntervalSince1970)
        let quotas = ProviderQuotasInfo(
            providers: [
                ProviderQuota(
                    providerId: "anthropic",
                    displayName: "Anthropic",
                    authenticated: true,
                    planType: "max",
                    windows: [
                        ProviderQuota.Window(
                            key: "5h",
                            shortLabel: "5-hour session limit",
                            title: "5-hour session limit",
                            usedPercent: 8,
                            remainingPercent: 92,
                            limitWindowSeconds: 18_000,
                            resetAt: now + 3 * 3_600 + 20 * 60 + 30,
                            includeWeekdayInReset: false
                        ),
                    ],
                    credits: nil,
                    prepaidBalanceCents: nil,
                    fetchedAt: now,
                    error: nil
                ),
                ProviderQuota(
                    providerId: "openai-codex",
                    displayName: "OpenAI Codex",
                    authenticated: true,
                    planType: "pro",
                    windows: [
                        ProviderQuota.Window(
                            key: "5h",
                            shortLabel: "5-hour rolling window",
                            title: "5-hour rolling window",
                            usedPercent: 16,
                            remainingPercent: 84,
                            limitWindowSeconds: 18_000,
                            resetAt: now + 4 * 3_600 + 35 * 60 + 30,
                            includeWeekdayInReset: false
                        ),
                    ],
                    credits: nil,
                    prepaidBalanceCents: nil,
                    fetchedAt: now,
                    error: nil
                ),
            ],
            fetchedAt: now
        )

        struct ModelsEnvelope: Encodable { let models: [ModelInfo] }

        final class QuotaGate: Sendable {
            private let state = OSAllocatedUnfairLock(initialState: (isOpen: false, waiting: [@Sendable () -> Void]()))
            var isOpen: Bool { state.withLock { $0.isOpen } }

            func whenOpen(_ resume: @escaping @Sendable () -> Void) {
                let openNow = state.withLock { state in
                    if !state.isOpen { state.waiting.append(resume) }
                    return state.isOpen
                }
                if openNow { resume() }
            }

            func open() {
                let waiting = state.withLock { state in
                    state.isOpen = true
                    defer { state.waiting = [] }
                    return state.waiting
                }
                for resume in waiting { resume() }
            }
        }

        let quotaGate = QuotaGate()
        let answers = RouteAnswer()
        let routes = TestURLProtocol.routeScope { request in
            switch request.url?.path {
            case let path? where path.hasSuffix("/models"):
                answers.answered(request)
                return try mockJSONResponse(encoding: ModelsEnvelope(models: models), for: request)
            case let path? where path.hasSuffix("/server/provider-quotas"):
                if !quotaGate.isOpen {
                    throw TestURLProtocol.Held { resume in quotaGate.whenOpen(resume) }
                }
                answers.answered(request)
                return try mockJSONResponse(encoding: quotas, for: request)
            case let path? where path.hasSuffix("/provider-auth/status"):
                answers.answered(request)
                return try mockJSONResponse(json: #"{"providers":[]}"#, for: request)
            default:
                throw TestURLProtocol.UnplannedRoute(route: request.url?.path ?? "")
            }
        }
        defer { routes.end() }
        defer { quotaGate.open() }

        let chatState = ChatSessionState()
        chatState.cachedModels = models
        chatState.modelsCacheReady = true

        let picker = ModelPickerViewController(
            currentModel: "anthropic/claude-sonnet-4",
            chatState: chatState,
            apiClient: makeTestURLProtocolClient(),
            onSelect: { _ in }
        )

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        window.traitOverrides.preferredContentSizeCategory = .large
        window.rootViewController = RouterNavigationController(rootViewController: picker)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        window.layoutIfNeeded()
        picker.view.layoutIfNeeded()
        let collectionView = try #require(allSubviews(of: UICollectionView.self, in: picker.view).first)
        collectionView.layoutIfNeeded()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            answers.hasAnswered(pathEndingIn: "/models")
        }, "Initial /models refresh should complete before releasing quotas")

        window.layoutIfNeeded()
        picker.view.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        #expect(collectionView.numberOfSections == 2)
        var initialHeights: [Int: CGFloat] = [:]
        for section in 0..<collectionView.numberOfSections {
            let header = try #require(
                collectionView.supplementaryView(
                    forElementKind: UICollectionView.elementKindSectionHeader,
                    at: IndexPath(item: 0, section: section)
                ) as? ModelPickerHeaderView
            )
            #expect(allSubviews(of: InsetLabel.self, in: header).filter { !$0.isHidden }.isEmpty, "No quota pills should appear before quotas arrive")
            #expect(header.bounds.height >= 44 && header.bounds.height <= 46, "Initial header should be single-row height: \(header.bounds.height)")
            initialHeights[section] = header.bounds.height
        }

        // Release quotas after initial layout so refreshHeaders() updates visible headers in place.
        quotaGate.open()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let headers = (0..<collectionView.numberOfSections).compactMap { section in
                collectionView.supplementaryView(
                    forElementKind: UICollectionView.elementKindSectionHeader,
                    at: IndexPath(item: 0, section: section)
                ) as? ModelPickerHeaderView
            }
            guard headers.count == 2 else { return false }
            return headers.allSatisfy { header in
                !allSubviews(of: InsetLabel.self, in: header).filter { !$0.isHidden }.isEmpty
            }
        }, "Late-arriving quota pills should populate every visible provider header")

        collectionView.layoutIfNeeded()
        picker.view.layoutIfNeeded()
        window.layoutIfNeeded()

        for section in 0..<collectionView.numberOfSections {
            let headerIndexPath = IndexPath(item: 0, section: section)
            let header = try #require(
                collectionView.supplementaryView(
                    forElementKind: UICollectionView.elementKindSectionHeader,
                    at: headerIndexPath
                ) as? ModelPickerHeaderView
            )
            let firstCell = try #require(collectionView.cellForItem(at: IndexPath(item: 0, section: section)))
            let pills = allSubviews(of: InsetLabel.self, in: header).filter { !$0.isHidden }
            let pill = try #require(pills.first)
            #expect(pill.adjustsFontForContentSizeCategory)

            let providerNameLabel = try #require(
                allSubviews(of: UILabel.self, in: header).first { !$0.isHidden && !($0 is InsetLabel) && ($0.text?.count ?? 0) > 2 }
            )
            let nameFrameInHeader = providerNameLabel.convert(providerNameLabel.bounds, to: header)
            let pillFrameInHeader = pill.convert(pill.bounds, to: header)
            #expect(nameFrameInHeader.minY >= 16 - 0.5, "Title row (\(nameFrameInHeader.minY)) must keep 16pt top padding inside header")
            #expect(pillFrameInHeader.minY >= nameFrameInHeader.maxY - 0.5, "Long quota badge must wrap onto a second row at 375pt width")

            let fittedContentHeight = header.systemLayoutSizeFitting(
                CGSize(width: header.bounds.width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
            let initialHeight = try #require(initialHeights[section])
            #expect(header.bounds.height > initialHeight + 10, "Header frame must expand beyond initial single-row height \(initialHeight), got \(header.bounds.height)")
            #expect(header.bounds.height >= fittedContentHeight - 0.5, "Header frame \(header.bounds.height) must be at least as tall as its contents \(fittedContentHeight)")
            #expect(pillFrameInHeader.maxY <= header.bounds.height - 7.5, "Wrapped pill row (\(pillFrameInHeader.maxY)) must stay inside header bounds (\(header.bounds.height))")

            let pillFrameInList = pill.convert(pill.bounds, to: collectionView)
            #expect(header.frame.maxY <= firstCell.frame.minY + 0.5, "Header (\(header.frame.maxY)) must end at or above first model row (\(firstCell.frame.minY))")
            #expect(pillFrameInList.maxY <= firstCell.frame.minY - 7.5, "Wrapped pill row (\(pillFrameInList.maxY)) must end cleanly above first model row (\(firstCell.frame.minY))")
        }
    }

    @Test func providerHeadersDisplayDestinationLabelsWithoutOverlapAndClearOnReuse() throws {
        let recentKey = "RecentModelIDs"
        let savedRecents = UserDefaults.standard.array(forKey: recentKey)
        defer {
            if let savedRecents {
                UserDefaults.standard.set(savedRecents, forKey: recentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: recentKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: recentKey)

        // 1. Standalone header shows destination subtitle, includes it in accessibilityLabel, and clears on reuse.
        let standaloneWindow = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        standaloneWindow.traitOverrides.preferredContentSizeCategory = .large
        let host = UIViewController()
        standaloneWindow.rootViewController = host
        standaloneWindow.makeKeyAndVisible()
        defer { hideTestWindow(standaloneWindow) }

        let standaloneHeader = ModelPickerHeaderView(frame: .zero)
        standaloneHeader.layoutMargins = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        host.view.addSubview(standaloneHeader)

        let openRouterDest = ModelDestination(
            kind: .cloud,
            name: "OpenRouter",
            forwardsTo: .modelHost
        )
        let openRouterLabel = try #require(openRouterDest.displayLabel(providerTitle: "OpenRouter"))
        #expect(openRouterLabel == "Cloud service · forwards to the model's provider")
        standaloneHeader.configure(
            provider: "openrouter",
            destination: openRouterDest,
            badges: [],
            modelCount: 12,
            hasVisibleModels: true,
            isCollapsed: false,
            isSearching: false,
            isEnabled: true,
            palette: palette,
            onToggle: {}
        )
        let withDestSize = sizeAndLayout(standaloneHeader, width: 361)
        let destLabel = try #require(label(withText: openRouterLabel, in: standaloneHeader))
        #expect(destLabel.textColor == palette.ui.comment)
        #expect(standaloneHeader.accessibilityLabel?.contains(openRouterLabel) == true)
        #expect(withDestSize.height > 50, "Destination subtitle should expand header cleanly: \(withDestSize.height)")

        standaloneHeader.configure(recentWith: palette)
        let reusedRecentSize = sizeAndLayout(standaloneHeader, width: 361)
        #expect(label(withText: openRouterLabel, in: standaloneHeader) == nil)
        #expect(reusedRecentSize.height >= 44 && reusedRecentSize.height <= 46)

        // 2. Full ModelPickerViewController shows destination subtitles in provider section headers.
        let anthropicDest = ModelDestination(kind: .cloud, name: "Anthropic")
        let anthropicLabel = try #require(anthropicDest.displayLabel(providerTitle: "Anthropic"))
        #expect(anthropicLabel == "Cloud service")
        let chatState = ChatSessionState()
        chatState.cachedModels = [
            ModelInfo(
                id: "anthropic/claude-sonnet-5-5",
                name: "Claude Sonnet 5.5",
                provider: "anthropic",
                contextWindow: 200_000,
                isDefault: true,
                authKind: "apiKey",
                destination: anthropicDest
            ),
            ModelInfo(
                id: "anthropic/claude-opus-5-5",
                name: "Claude Opus 5.5",
                provider: "anthropic",
                contextWindow: 1_000_000,
                authKind: "apiKey",
                destination: anthropicDest
            ),
            ModelInfo(
                id: "openrouter/anthropic/claude-sonnet-4.6",
                name: "Anthropic: Claude Sonnet 4.6",
                provider: "openrouter",
                contextWindow: 200_000,
                authKind: "apiKey",
                destination: openRouterDest
            ),
            ModelInfo(
                id: "openrouter/~deepseek/deepseek-flash-latest",
                name: "DeepSeek: DeepSeek Flash Latest",
                provider: "openrouter",
                contextWindow: 1_048_576,
                authKind: "apiKey",
                destination: openRouterDest
            ),
        ]
        chatState.modelsCacheReady = true

        let picker = ModelPickerViewController(
            currentModel: "openrouter/anthropic/claude-sonnet-4.6",
            chatState: chatState,
            apiClient: nil,
            onSelect: { _ in },
            onSetDefault: { _ in }
        )

        let pickerWindow = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        pickerWindow.traitOverrides.preferredContentSizeCategory = .large
        pickerWindow.rootViewController = RouterNavigationController(rootViewController: picker)
        pickerWindow.makeKeyAndVisible()
        defer { hideTestWindow(pickerWindow) }

        pickerWindow.layoutIfNeeded()
        picker.view.layoutIfNeeded()
        let collectionView = try #require(allSubviews(of: UICollectionView.self, in: picker.view).first)
        collectionView.layoutIfNeeded()

        #expect(collectionView.numberOfSections == 2)
        let headers = allSubviews(of: ModelPickerHeaderView.self, in: collectionView)
        #expect(headers.count == 2)
        #expect(label(withText: anthropicLabel, in: collectionView) != nil)
        #expect(label(withText: openRouterLabel, in: collectionView) != nil)

        for section in 0..<collectionView.numberOfSections {
            let header = try #require(
                collectionView.supplementaryView(
                    forElementKind: UICollectionView.elementKindSectionHeader,
                    at: IndexPath(item: 0, section: section)
                ) as? ModelPickerHeaderView
            )
            let firstCell = try #require(collectionView.cellForItem(at: IndexPath(item: 0, section: section)))
            #expect(header.frame.maxY <= firstCell.frame.minY + 0.5)
        }

        if let shotDir = ProcessInfo.processInfo.environment["OPPI_REVIEW_SHOT_DIR"], !shotDir.isEmpty {
            pickerWindow.overrideUserInterfaceStyle = .dark
            pickerWindow.backgroundColor = palette.ui.bg
            pickerWindow.setNeedsLayout()
            pickerWindow.layoutIfNeeded()
            picker.view.layoutIfNeeded()
            collectionView.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(bounds: pickerWindow.bounds, format: format)
            let image = renderer.image { ctx in
                palette.ui.bg.setFill()
                ctx.fill(pickerWindow.bounds)
                pickerWindow.layer.render(in: ctx.cgContext)
            }
            let dirURL = URL(fileURLWithPath: shotDir, isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            if let png = image.pngData() {
                try png.write(to: dirURL.appendingPathComponent("model-picker-destinations.png"))
            }
        }
    }

    @Test func providerHeaderShowsDestinationOnlyWhenEveryModelInGroupMatches() throws {
        let hostDest = ModelDestination(kind: .host, name: "This server")
        let cloudDest = ModelDestination(kind: .cloud, name: "Custom")

        let uniform = [
            ModelInfo(id: "p/a", name: "A", provider: "p", contextWindow: 128_000, destination: hostDest),
            ModelInfo(id: "p/b", name: "B", provider: "p", contextWindow: 128_000, destination: hostDest),
        ]
        let mixedEndpoints = [
            ModelInfo(id: "p/local", name: "Local", provider: "p", contextWindow: 128_000, destination: hostDest),
            ModelInfo(id: "p/cloud", name: "Cloud", provider: "p", contextWindow: 128_000, destination: cloudDest),
        ]
        let partialNil = [
            ModelInfo(id: "p/local", name: "Local", provider: "p", contextWindow: 128_000, destination: hostDest),
            ModelInfo(id: "p/unknown", name: "Unknown", provider: "p", contextWindow: 128_000, destination: nil),
        ]

        #expect(ModelPickerViewController.uniformDestination(for: uniform) == hostDest)
        #expect(ModelPickerViewController.uniformDestination(for: mixedEndpoints) == nil)
        #expect(ModelPickerViewController.uniformDestination(for: partialNil) == nil)
        #expect(ModelPickerViewController.uniformDestination(for: []) == nil)

        // End-to-end check: a provider group mixing loopback and cloud endpoints omits the header destination.
        let chatState = ChatSessionState()
        chatState.cachedModels = mixedEndpoints
        chatState.modelsCacheReady = true
        let picker = ModelPickerViewController(
            currentModel: nil,
            chatState: chatState,
            apiClient: nil,
            onSelect: { _ in },
            onSetDefault: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        window.rootViewController = RouterNavigationController(rootViewController: picker)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        window.layoutIfNeeded()
        picker.view.layoutIfNeeded()
        let collectionView = try #require(allSubviews(of: UICollectionView.self, in: picker.view).first)
        collectionView.layoutIfNeeded()
        #expect(label(withText: try #require(hostDest.displayLabel(hostLabel: "This server")), in: collectionView) == nil)
        #expect(label(withText: try #require(cloudDest.displayLabel(providerTitle: "P")), in: collectionView) == nil)
    }

    @Test func providerHeaderUsesDisplayNameFromProviderAuthStatus() async throws {
        let recentKey = "RecentModelIDs"
        let savedRecents = UserDefaults.standard.array(forKey: recentKey)
        defer {
            if let savedRecents {
                UserDefaults.standard.set(savedRecents, forKey: recentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: recentKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: recentKey)

        let destination = ModelDestination(kind: .network, name: "mac-studio.example.ts.net")
        let models = [
            ModelInfo(
                id: "mac-studio-omlx/qwen4-35b-a3b",
                name: "Qwen4 35B A3B",
                provider: "mac-studio-omlx",
                contextWindow: 131_072,
                destination: destination
            ),
        ]
        struct ModelsEnvelope: Encodable { let models: [ModelInfo] }
        struct ProvidersEnvelope: Encodable { let providers: [ProviderAuthProviderStatus] }

        let statuses = [
            ProviderAuthProviderStatus(
                id: "mac-studio-omlx",
                name: "Mac Studio oMLX",
                supportsApiKey: true,
                oauth: nil,
                authenticated: true,
                credentialType: nil,
                expiresAt: nil,
                maskedKey: nil,
                destination: destination
            ),
        ]
        let routes = TestURLProtocol.routeScope { request in
            switch request.url?.path {
            case let path? where path.hasSuffix("/models"):
                return try mockJSONResponse(encoding: ModelsEnvelope(models: models), for: request)
            case let path? where path.hasSuffix("/provider-auth/status"):
                return try mockJSONResponse(encoding: ProvidersEnvelope(providers: statuses), for: request)
            case let path? where path.hasSuffix("/server/provider-quotas"):
                return try mockJSONResponse(encoding: ProviderQuotasInfo(providers: [], fetchedAt: 0), for: request)
            default:
                throw TestURLProtocol.UnplannedRoute(route: request.url?.path ?? "")
            }
        }
        defer { routes.end() }

        let chatState = ChatSessionState()
        chatState.cachedModels = models
        chatState.modelsCacheReady = true
        let picker = ModelPickerViewController(
            currentModel: nil,
            chatState: chatState,
            apiClient: makeTestURLProtocolClient(),
            onSelect: { _ in }
        )

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        window.rootViewController = RouterNavigationController(rootViewController: picker)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            picker.view.layoutIfNeeded()
            return self.label(withText: "Mac Studio oMLX", in: picker.view) != nil
        })
        #expect(label(withText: "Mac Studio Omlx", in: picker.view) == nil)
    }

    @Test func providerHeaderUsesHostDisplayNameFromServerInfoForHostDestination() throws {
        let hostDest = ModelDestination(kind: .host, name: "Fallback")
        let chatState = ChatSessionState()
        chatState.cachedModels = [
            ModelInfo(
                id: "local/model-a",
                name: "Model A",
                provider: "local",
                contextWindow: 128_000,
                destination: hostDest
            ),
        ]
        chatState.modelsCacheReady = true

        let picker = ModelPickerViewController(
            currentModel: nil,
            chatState: chatState,
            apiClient: nil,
            hostDisplayName: "My Studio",
            onSelect: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        window.rootViewController = RouterNavigationController(rootViewController: picker)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        window.layoutIfNeeded()
        picker.view.layoutIfNeeded()
        let collectionView = try #require(allSubviews(of: UICollectionView.self, in: picker.view).first)
        collectionView.layoutIfNeeded()
        #expect(label(withText: "My Studio", in: collectionView) != nil)
    }

    // MARK: - Helpers

    @discardableResult
    private func sizeAndLayout(_ header: ModelPickerHeaderView, width: CGFloat) -> CGSize {
        let attributes = UICollectionViewLayoutAttributes(
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
            with: IndexPath(item: 0, section: 0)
        )
        attributes.size = CGSize(width: width, height: 44)
        let fitted = header.preferredLayoutAttributesFitting(attributes)
        header.frame = CGRect(origin: .zero, size: CGSize(width: width, height: fitted.size.height))
        header.setNeedsLayout()
        header.layoutIfNeeded()
        return header.bounds.size
    }

    private func label(withText text: String, in root: UIView) -> UILabel? {
        allSubviews(of: UILabel.self, in: root).first { !$0.isHidden && $0.text == text }
    }

    private func providerIconView(in root: UIView) -> UIImageView? {
        allSubviews(of: UIImageView.self, in: root).first { !$0.isHidden && $0.contentMode == .scaleAspectFit }
    }

    private func chevronView(in root: UIView) -> UIImageView? {
        allSubviews(of: UIImageView.self, in: root).first { !$0.isHidden && $0.contentMode == .center }
    }

    private func allSubviews<T: UIView>(of type: T.Type, in view: UIView) -> [T] {
        var result: [T] = []
        for subview in view.subviews {
            if let match = subview as? T { result.append(match) }
            result.append(contentsOf: allSubviews(of: type, in: subview))
        }
        return result
    }

    private func fontWeight(of font: UIFont) -> CGFloat? {
        let traits = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        return (traits?[.weight] as? NSNumber).map { CGFloat($0.doubleValue) }
    }
}
