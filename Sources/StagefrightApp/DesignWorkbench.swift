#if STAGEFRIGHT_WORKBENCH
import AppKit
import ShortcutKit
import StagefrightCore
import SwiftUI
import UserNotifications

private enum SceneID: String, CaseIterable, Decodable {
    case selected = "inbox.selected", long = "inbox.long", assessing = "inbox.assessing"
    case grant = "inbox.grant"
    case interactive = "inbox.interactive", interactiveResult = "inbox.interactive-result"
    case retired = "inbox.retired", result = "inbox.result"
    case opening = "inbox.opening", empty = "inbox.empty", firstRun = "inbox.first-run", unavailable = "inbox.unavailable"
    case denial = "denial.draft", configured = "bindings.configured", noBindings = "bindings.empty"
    case ruleEditor = "rules.editor", savedRules = "rules.configured"
    case off = "notifications.off", denied = "notifications.denied", shortcuts = "shortcuts.unregistered"
}

private struct Surface: Decodable, Identifiable {
    struct Scenario: Decodable, Identifiable {
        let id: SceneID
        let title: String
    }

    let id: String
    let title: String
    let source: String
    let states: [Scenario]
}

@main
@MainActor
private enum DesignWorkbench {
    static func main() {
        let arguments = CommandLine.arguments
        do {
            let manifest: URL
            let requested: String
            let checking = arguments.count == 4 && arguments[3] == "--check"
            if arguments.count == 3 || checking {
                manifest = URL(fileURLWithPath: arguments[1])
                requested = arguments[2]
            } else if let bundled = Bundle.main.url(forResource: "catalog", withExtension: "json") {
                manifest = bundled
                requested = SceneID.selected.rawValue
            } else {
                throw CatalogError("Run just workbench or just workbench-list.")
            }
            let surfaces = try JSONDecoder().decode([Surface].self, from: Data(contentsOf: manifest))
            let states = surfaces.flatMap(\.states).map(\.id)
            let root = manifest.deletingLastPathComponent().deletingLastPathComponent()
            guard states.count == SceneID.allCases.count, Set(states) == Set(SceneID.allCases),
                  Set(surfaces.map(\.id)).count == surfaces.count
            else { throw CatalogError("Catalog IDs or source paths are out of date.") }
            guard let initial = requested == "--check" ? SceneID.selected : SceneID(rawValue: requested) else {
                throw CatalogError("Unknown catalog state: \(requested)")
            }
            if requested == "--check" || checking {
                guard surfaces.allSatisfy({ FileManager.default.fileExists(atPath: root.appendingPathComponent($0.source).path) })
                else { throw CatalogError("Catalog source file missing.") }
                print("Verified \(states.count) native states across \(surfaces.count) inventoried surfaces.")
                exit(0)
            }
            let app = NSApplication.shared
            let host = CatalogHost(surfaces: surfaces, initial: initial)
            app.delegate = host
            app.setActivationPolicy(.regular)
            withExtendedLifetime(host) { app.run() }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(2)
        }
    }
}

@MainActor
private final class CatalogHost: NSObject, NSApplicationDelegate {
    private let window: NSWindow

    init(surfaces: [Surface], initial: SceneID) {
        self.window = NSWindow(contentViewController: NSHostingController(rootView: CatalogBrowser(surfaces: surfaces, initial: initial)))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = "Stagefright Design Workbench"
        window.setContentSize(NSSize(width: 940, height: 666))
        window.center()
    }

    func applicationDidFinishLaunching(_: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Design Workbench", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        menu.addItem(appItem)
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                                     ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        edit.submenu = editMenu
        menu.addItem(edit)
        NSApp.mainMenu = menu
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }
}

private struct CatalogBrowser: View {
    let surfaces: [Surface]
    @State private var selected: SceneID
    @State private var appearance = "System"

    init(surfaces: [Surface], initial: SceneID) {
        self.surfaces = surfaces
        _selected = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                Picker("Preview", selection: $selected) {
                    ForEach(surfaces) { surface in
                        ForEach(surface.states) { state in
                            Text(surface.title + " · " + state.title).tag(state.id)
                        }
                    }
                }
                Picker("Appearance", selection: $appearance) {
                    ForEach(["System", "Light", "Dark"], id: \.self) { Text($0) }
                }
                .fixedSize()
            }
            .padding(12)
            Divider()
            ScenarioView(selected, navigate: { selected = $0 })
                .id(selected)
                .frame(minWidth: 760, maxWidth: .infinity, minHeight: 470, maxHeight: .infinity)
        }
        .preferredColorScheme(appearance == "System" ? nil : appearance == "Dark" ? .dark : .light)
    }
}

private struct CatalogError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
private final class FixtureShortcutStore: ShortcutBindingsStore {
    private var state = RawState()
    func load() throws -> RawState { state }
    func save(_ state: RawState) throws { self.state = state }
}

private final class FixtureDefaults: UserDefaults, @unchecked Sendable {
    private var enabled = false
    override func bool(forKey _: String) -> Bool { enabled }
    override func set(_ value: Bool, forKey _: String) { enabled = value }
}

private struct ScenarioView: View {
    let id: SceneID
    let navigate: (SceneID) -> Void
    @State private var delegate: StagefrightDelegate
    @State private var notices: RequestNotifications

    init(_ id: SceneID, navigate: @escaping (SceneID) -> Void) {
        self.id = id
        self.navigate = navigate
        let delegate = StagefrightDelegate()
        delegate.shortcuts = ReviewShortcuts(store: FixtureShortcutStore()) {}
        let hasQueue = [.selected, .grant, .interactive, .long, .assessing, .denial, .retired, .result, .interactiveResult, .ruleEditor]
            .contains(id)
        let activity = id == .interactiveResult ? WorkbenchFixtures.interactiveResult : (id == .result ? WorkbenchFixtures.result : nil)
        let examples = hasQueue ? WorkbenchFixtures.requests(long: id == .long, assessing: id == .assessing, denial: id == .denial,
                                                             grantMode: id == .grant ? .untilSuccess : nil,
                                                             interactive: id == .interactive || id == .interactiveResult) : []
        let bindings = [.firstRun, .noBindings].contains(id) ? [] : WorkbenchFixtures.bindings
        delegate.model.loadFixture(
            queue: examples.filter { $0.id != activity?.id },
            bindings: bindings.filter { id != .retired || $0.id != "gh-work" },
            error: id == .unavailable ? "The request database could not be opened." : nil,
            activity: activity
        )
        _delegate = State(initialValue: delegate)
        let allowed = id != .denied
        _notices = State(initialValue: RequestNotifications(preferences: FixtureDefaults(),
                                                            authorize: { allowed }, permission: { allowed ? .authorized : .denied },
                                                            deliver: { _ in },
                                                            withdraw: { _ in }, withdrawAll: {}))
    }

    @ViewBuilder var body: some View {
        switch id {
        case .selected, .grant, .interactive, .long, .assessing, .opening, .empty, .firstRun, .unavailable, .retired, .result,
             .interactiveResult:
            ReviewWindow(
                delegate: delegate,
                showsStartupProgress: id == .opening,
                openBindingSettings: { navigate(id == .firstRun ? .noBindings : .configured) }
            )
        case .denial:
            if let presentation = delegate.model.selection.presentation, let record = delegate.model.selected {
                DenialSheet(draft: DenialDraft(presentation: presentation, request: record.request,
                                               suggestedReason: record.score.denialSuggestion ?? ""),
                            model: delegate.model, submit: { _ in navigate(.selected) }, cancel: { navigate(.selected) })
            }
        case .ruleEditor:
            if let record = delegate.model.selected { ApprovalRuleEditor(model: delegate.model, request: record.request) }
        case .savedRules:
            settingsPane { ApprovalRulesSettings(model: delegate.model) }
        case .configured, .noBindings:
            settingsPane { BindingSettings(model: delegate.model) }
        case .off, .denied:
            settingsPane { RequestNotificationSettings(notifications: notices) }
        case .shortcuts:
            settingsPane { ShortcutSettings(shortcuts: delegate.shortcuts) }
        }
    }

    private func settingsPane(@ViewBuilder _ content: () -> some View) -> some View {
        content().frame(width: 588, height: 335).scenePadding()
    }
}
#endif
