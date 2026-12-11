import AppKit
import OSLog
import StagefrightCore
import SwiftUI
import UserNotifications

#if !STAGEFRIGHT_WORKBENCH
@main
#endif
struct StagefrightApplication: App {
    @NSApplicationDelegateAdaptor(StagefrightDelegate.self) private var delegate

    var body: some Scene {
        Window("Stagefright", id: StagefrightDelegate.reviewWindowID) {
            ReviewWindow(delegate: delegate)
                .frame(minWidth: 760, minHeight: 470)
        }
        .defaultSize(width: 940, height: 610)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Review Requests") { delegate.showReview() }
            }
        }

        Settings {
            StagefrightSettings(delegate: delegate)
        }
    }
}

@MainActor
final class StagefrightDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static let reviewWindowID = "review"
    let model = ReviewModel()
    let notifications = Bundle.main.bundleURL.pathExtension == "app" ? RequestNotifications() : nil
    lazy var shortcuts = ReviewShortcuts { [weak self] in self?.showReview() }
    var requestChanged: ((RequestStoreChange) -> Void)?
    var openReview: (() -> Void)?
    private(set) weak var reviewWindow: NSWindow?
    private var changes: Task<Void, Never>?
    private var didStart = false
    private var isTerminating = false
    private var statusItem: NSStatusItem?
    private let logger = Logger(subsystem: "com.nielsmadan.stagefright", category: "app")

    func applicationWillFinishLaunching(_ notification: Notification) {
        if notifications != nil {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            await showReview()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !didStart else { return }
        didStart = true
        NSApp.setActivationPolicy(.regular)
        do {
            try shortcuts.start()
        } catch {
            logger.error("Could not register the open shortcut: \(error.localizedDescription, privacy: .public)")
        }
        installStatusItem()
        do {
            let runtime = try StagefrightRuntime()
            model.connect(runtime)
            changes = Task { [weak self] in
                for await change in runtime.changes {
                    guard let self else { return }
                    self.model.receive(change)
                    self.refreshStatusItem()
                    self.requestChanged?(change)
                    if let notifications = self.notifications, notifications.enabled {
                        switch change {
                        case .submitted(let id), .stateChanged(let id):
                            Task {
                                await notifications.receive(change) {
                                    self.model.queue.contains { $0.id == id }
                                }
                            }
                        default: break
                        }
                    }
                }
            }
        } catch {
            model.startupFailed(error)
        }
        refreshStatusItem()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let runtime = model.runtime else { return .terminateNow }
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        model.stopReviewing()
        let shutdown = runtime.beginShutdown()
        Task {
            await shutdown.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        changes?.cancel()
        shortcuts.stop()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showReview()
        return false
    }

    func registerReviewWindow(_ window: NSWindow) {
        reviewWindow = window
    }

    @objc func showReview() {
        NSApp.activate()
        if let reviewWindow, reviewWindow.isVisible || reviewWindow.isMiniaturized {
            reviewWindow.deminiaturize(nil)
            reviewWindow.makeKeyAndOrderFront(nil)
        } else {
            openReview?()
        }
    }

    var reviewIsKey: Bool {
        guard let reviewWindow else { return false }
        return NSApp.isActive && NSApp.keyWindow === reviewWindow && reviewWindow.isVisible
            && !reviewWindow.isMiniaturized && reviewWindow.attachedSheet == nil && NSApp.modalWindow == nil
    }

    func handle(_ action: ReviewAction) {
        guard reviewIsKey else { return }
        switch action {
        case .previous: model.moveSelection(by: -1)
        case .next: model.moveSelection(by: 1)
        case .approve, .deny, .score:
            guard let presentation = model.selection.presentation else { return }
            handle(action, for: presentation)
        }
    }

    func handle(_ action: ReviewAction, for presentation: ReviewSelection.Presentation) {
        guard reviewIsKey else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        switch action {
        case .approve: model.approve(presentation)
        case .deny: model.prepareDenial(presentation)
        case .score: model.score(presentation)
        case .previous, .next: break
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        guard let button = item.button else { return }
        let image = AppResources.statusTemplateURL()
            .flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: "theatermasks.fill", accessibilityDescription: nil)
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        button.image = image
        button.imagePosition = .imageLeft
        button.target = self
        button.action = #selector(showReview)
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let count = model.queue.count
        let summary = count == 1 ? "1 pending request" : "\(count) pending requests"
        let label = model.startupError == nil ? "Stagefright, \(summary)" : "Stagefright is unavailable"
        button.title = count > 0 ? "\(count)" : ""
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }
}

enum AppResources {
    static func helperURL(in application: Bundle = .main) -> URL? {
        guard application.bundleURL.pathExtension == "app" else { return nil }
        let helper = application.bundleURL.appendingPathComponent("Contents/Helpers/stagefright")
        return FileManager.default.isExecutableFile(atPath: helper.path) ? helper : nil
    }

    static func statusTemplateURL(in application: Bundle = .main) -> URL? {
        let resources: Bundle?
        if application.bundleURL.pathExtension == "app" {
            resources = application.url(forResource: "Stagefright_StagefrightApp", withExtension: "bundle")
                .flatMap(Bundle.init(url:))
        } else {
            resources = .module
        }
        return resources?.url(forResource: "status-template", withExtension: "png")
    }
}

struct ReviewWindowWitness: NSViewRepresentable {
    let register: (NSWindow) -> Void

    func makeNSView(context: Context) -> Witness {
        let witness = Witness()
        witness.register = register
        return witness
    }

    func updateNSView(_ view: Witness, context: Context) { view.register = register }

    final class Witness: NSView {
        var register: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { register?(window) }
        }
    }
}
