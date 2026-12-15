import ShortcutKit
import ShortcutKitGlobal

enum OpenAction: String, ShortcutAction {
    case openReview

    var definition: ShortcutActionDefinition {
        .init("Open Stagefright", "ctrl+shift+cmd+r", allowsKeyRepeat: false)
    }
}

enum ReviewAction: String, ShortcutAction {
    case previous, next, approve, deny, score

    var definition: ShortcutActionDefinition {
        switch self {
        case .previous: .init("Previous Request", "cmd+up")
        case .next: .init("Next Request", "cmd+down")
        case .approve: .init("Approve & Run", "cmd+return", allowsKeyRepeat: false)
        case .deny: .init("Deny…", "cmd+d", allowsKeyRepeat: false)
        case .score: .init("Get Second Opinion", "cmd+l", allowsKeyRepeat: false)
        }
    }
}

@MainActor
final class ReviewShortcuts {
    let review = ShortcutContext<ReviewAction>("review", displayName: "Review")
    let open: ShortcutContext<OpenAction>
    let registry: ShortcutRegistry
    private let activator = CarbonGlobalActivator()

    init(store: any ShortcutBindingsStore = UserDefaultsStore(), openReview: @escaping @MainActor () -> Void) {
        self.open = ShortcutContext<OpenAction>(global: "open", displayName: "Open Stagefright") { _, _ in
            openReview()
        }
        self.registry = ShortcutRegistry(contexts: [open, review], store: store)
    }

    func start() throws {
        try activator.start(registry)
    }

    func stop() { activator.stop() }

    var isOpenRegistered: Bool {
        activator.status.values.contains(.registered)
    }

    func hint(_ action: ReviewAction) -> String {
        review.displayStrings(for: action).first ?? ""
    }
}
