#if DEBUG
import UIKit

/// Hosts `ModelProvidersViewController` inside a navigation stack, waits for its fixture load
/// to populate providers, then runs `present` once to open a sheet or alert over it
/// (Add Provider).
@MainActor
final class ModelProvidersModalPreviewHost: UIViewController {
    private let base: ModelProvidersViewController
    private let root: AppRootEnvironment
    private let presentAction: @MainActor (ModelProvidersViewController) async -> Void
    private var didSchedulePresentation = false
    private var presentationTask: Task<Void, Never>?

    init(
        base: ModelProvidersViewController,
        root: AppRootEnvironment,
        present: @escaping @MainActor (ModelProvidersViewController) async -> Void
    ) {
        self.base = base
        self.root = root
        self.presentAction = present
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        presentationTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let stack = PreviewHost.screenStack(root: root) { [base] in base }
        PreviewHost.fill(self, with: stack)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didSchedulePresentation else { return }
        didSchedulePresentation = true
        let base = base
        let presentAction = presentAction
        presentationTask = Task { @MainActor [weak self] in
            for _ in 0..<80 {
                if base.hasLoadedProvidersForPreview { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, self != nil else { return }
            await presentAction(base)
        }
    }
}
#endif
