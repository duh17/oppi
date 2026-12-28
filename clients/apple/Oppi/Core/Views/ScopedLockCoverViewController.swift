import UIKit

/// The opaque stand-in for a locked server, workspace, or session: the screen
/// shows this in place of its content while `target` is locked, and tears its
/// content down, so nothing from a locked scope (streams, toolbars, titles)
/// stays mounted behind it. Unlock authorizes `target`; a device that cannot
/// authenticate (App Lock on, no passcode) gets directions instead, because
/// that unlock can never succeed.
///
/// A cover that cannot unlock (a reader with content but no lock origin)
/// closes instead: `init(title:closeTitle:onClose:)` replaces Unlock with that
/// action. `accessory` sits under the button (the server cover's Switch Server).
@MainActor
final class ScopedLockCoverViewController: UIViewController {
    private enum Action {
        case unlock(ScopedLockTarget)
        case close(title: String, handler: @MainActor () -> Void)
    }

    /// The locked item's name.
    var coverTitle: String {
        didSet { if coverTitle != oldValue { setNeedsUpdateProperties() } }
    }

    private let action: Action
    private let accessory: UIView?
    /// Device authentication for the unlock action. Production passes the
    /// shared service; a test can hand in one built on a stub authenticator.
    private let locks: ScopedLockService
    /// Set by an Unlock tap on a device that cannot authenticate. The label
    /// then says how out rather than "Locked", which would read as a button
    /// that does nothing.
    private var needsDevicePasscode = false
    /// Reads the name each pass, so a rename shows while the cover is up.
    private let titleSource: (@MainActor () -> String)?
    private let symbol = UIImageView()
    private let titleLabel = UILabel()
    private let lockedLabel = UILabel()
    private let unlockButton = UIButton(configuration: .borderedProminent())

    init(
        target: ScopedLockTarget,
        title: String,
        accessory: UIView? = nil,
        locks: ScopedLockService = .shared
    ) {
        action = .unlock(target)
        self.accessory = accessory
        self.locks = locks
        titleSource = nil
        coverTitle = title
        super.init(nibName: nil, bundle: nil)
    }

    /// A cover whose name is read from observable state in `updateProperties()`.
    init(
        target: ScopedLockTarget,
        titleSource: @escaping @MainActor () -> String,
        accessory: UIView? = nil,
        locks: ScopedLockService = .shared
    ) {
        action = .unlock(target)
        self.accessory = accessory
        self.locks = locks
        self.titleSource = titleSource
        coverTitle = titleSource()
        super.init(nibName: nil, bundle: nil)
    }

    init(title: String, closeTitle: String, onClose: @escaping @MainActor () -> Void) {
        action = .close(title: closeTitle, handler: onClose)
        accessory = nil
        locks = .shared
        titleSource = nil
        coverTitle = title
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The cover a screen that gates itself on `target` shows: `current` (or a
    /// new cover) over the whole of `host`'s view while `locked`, and nil once
    /// unlocked, with `current` taken off. The host keeps the result.
    static func sync(
        _ current: ScopedLockCoverViewController?,
        locked: Bool,
        over host: UIViewController,
        target: @autoclosure () -> ScopedLockTarget,
        title: @autoclosure () -> String,
        locks: ScopedLockService = .shared
    ) -> ScopedLockCoverViewController? {
        guard locked else {
            if let current {
                current.willMove(toParent: nil)
                current.view.removeFromSuperview()
                current.removeFromParent()
            }
            return nil
        }
        if let current {
            host.view.bringSubviewToFront(current.view)
            return current
        }
        let cover = ScopedLockCoverViewController(target: target(), title: title(), locks: locks)
        host.addChild(cover)
        cover.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(cover.view)
        NSLayoutConstraint.activate([
            cover.view.topAnchor.constraint(equalTo: host.view.topAnchor),
            cover.view.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
            cover.view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            cover.view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
        ])
        cover.didMove(toParent: host)
        return cover
    }

    /// `sync` for a page pushed over one with a lock, whose own cover lies under it. What it holds stays, hidden with
    /// `content`, for the unlock, and its bar says nothing. True while locked: the page then draws nothing.
    static func covers(
        _ page: UIViewController,
        hiding content: UIView,
        cover: inout ScopedLockCoverViewController?,
        target: ScopedLockTarget?
    ) -> Bool {
        guard let target else { return false }
        let locked = ScopedLockService.shared.isLocked(target)
        cover = sync(cover, locked: locked, over: page, target: target, title: String(localized: "Changes"))
        content.isHidden = locked
        guard locked else { return false }
        page.view.endEditing(true)
        page.navigationItem.title = nil
        page.navigationItem.rightBarButtonItems = nil
        page.navigationItem.additionalOverflowItems = nil
        return true
    }

    /// A chat's tab hides its page's name and buttons behind the cover, and says them again once it goes.
    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if parent == nil, let tab = chatTab { DispatchQueue.main.async { tab.pageMayHaveChanged() } }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        chatTab?.pageMayHaveChanged()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        symbol.image = UIImage(
            systemName: "lock.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 40, weight: .semibold)
        )
        symbol.isAccessibilityElement = false
        titleLabel.font = UIFont.scaled(.title3, .semibold)
        titleLabel.numberOfLines = 2
        titleLabel.textAlignment = .center
        lockedLabel.text = String(localized: "Locked")
        lockedLabel.accessibilityIdentifier = "scopedLock.status"
        lockedLabel.font = .preferredFont(forTextStyle: .subheadline)
        for label in [titleLabel, lockedLabel] {
            label.adjustsFontForContentSizeCategory = true
        }
        unlockButton.accessibilityIdentifier = "scopedLock.unlock"
        unlockButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            switch action {
            case .unlock(let target):
                // A device that cannot authenticate opens no scope, so an
                // Unlock tap would refuse without a word. Say how out instead.
                needsDevicePasscode = !locks.canAuthenticate
                setNeedsUpdateProperties()
                guard !needsDevicePasscode else {
                    UIAccessibility.post(
                        notification: .announcement,
                        argument: AppLockSettings.noPasscodeGuidance
                    )
                    return
                }
                Task { _ = await locks.authorize(target) }
            case .close(_, let handler):
                handler()
            }
        }, for: .primaryActionTriggered)
        // The label's 180 pt minimum plus the large button's 20 pt sides.
        unlockButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true

        let stack = UIStackView(arrangedSubviews: [symbol, titleLabel, lockedLabel, unlockButton])
        if let accessory { stack.addArrangedSubview(accessory) }
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.setCustomSpacing(20, after: lockedLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -32),
        ])
        view.accessibilityIdentifier = "scopedLock.cover"
    }

    override func updateProperties() {
        super.updateProperties()
        let palette = (AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()).palette
        view.backgroundColor = palette.ui.bg
        symbol.tintColor = palette.ui.comment
        titleLabel.text = titleSource?() ?? coverTitle
        titleLabel.textColor = palette.ui.fg
        lockedLabel.textColor = palette.ui.comment
        lockedLabel.text = needsDevicePasscode
            ? AppLockSettings.noPasscodeGuidance
            : String(localized: "Locked")

        let method = locks.authenticationMethod
        var configuration = unlockButton.configuration ?? .borderedProminent()
        switch action {
        case .unlock:
            configuration.title = method == .passcode
                ? String(localized: "Unlock")
                : String(localized: "Unlock with \(method.name)")
            configuration.image = UIImage(systemName: method.systemImage)
        case .close(let title, _):
            configuration.title = title
            configuration.image = UIImage(systemName: "xmark")
        }
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(scale: .medium)
        configuration.imagePadding = 8
        configuration.buttonSize = .large
        configuration.baseBackgroundColor = palette.ui.blue
        unlockButton.configuration = configuration
        // Only Unlock waits for a prompt that is up; Close always leaves.
        switch action {
        case .unlock: unlockButton.isEnabled = !locks.isAuthenticating
        case .close: unlockButton.isEnabled = true
        }
    }
}
