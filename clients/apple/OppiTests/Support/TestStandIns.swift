import UIKit
@testable import Oppi

/// One question with one answer, and room for the person's own.
func singleSelectAskRequest() -> AskRequest {
    AskRequest(
        id: "ask-1",
        sessionId: "session-1",
        questions: [
            AskQuestion(
                id: "approach",
                question: "What testing approach?",
                options: [
                    AskOption(value: "unit", label: "Unit tests", description: "Fast, isolated"),
                    AskOption(value: "integration", label: "Integration", description: "End-to-end"),
                    AskOption(value: "both", label: "Both", description: nil),
                ],
                multiSelect: false
            ),
        ],
        allowCustom: true,
        timeout: nil
    )
}

func makeTestSlashCommand(
    name: String,
    description: String?,
    source: SlashCommand.Source
) -> SlashCommand {
    guard let command = SlashCommand(.object([
        "name": .string(name),
        "description": description.map(JSONValue.string) ?? .null,
        "source": .string(source.rawValue),
    ])) else {
        fatalError("Invalid test slash command")
    }
    return command
}

/// Sets both paired-server indexes; the returned closure restores them.
func replacePairedServerIndex(with ids: [String]) -> () -> Void {
    let key = SharedConstants.pairedServerIdsKey
    let shared = SharedConstants.sharedDefaults.stringArray(forKey: key)
    let standard = UserDefaults.standard.stringArray(forKey: key)
    SharedConstants.sharedDefaults.set(ids, forKey: key)
    UserDefaults.standard.set(ids, forKey: key)
    return {
        SharedConstants.sharedDefaults.set(shared, forKey: key)
        UserDefaults.standard.set(standard, forKey: key)
    }
}

/// The owner of notices a real root is: `AppRootModals`, driven from `updateProperties()`.
@MainActor
final class AppRootModalsHost: UIViewController {
    private let root: AppRootEnvironment
    private lazy var modals = AppRootModals(root: root, anchor: self)

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        modals.anchorDidAppear()
    }

    override func updateProperties() {
        super.updateProperties()
        modals.update()
    }
}

/// A keyboard in `language`, as the system reports the one in use.
final class StubTextInputMode: UITextInputMode {
    private let language: String?

    init(language: String?) {
        self.language = language
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var primaryLanguage: String? { language }
}

/// A rebuild's bootstrap, held open until the test lets it answer.
@MainActor
final class RebuildGate {
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}
