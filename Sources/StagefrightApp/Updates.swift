import Foundation
import Sparkle
import SwiftUI

@MainActor
final class AppUpdates: ObservableObject {
    @Published private(set) var canCheckForUpdates = false
    private let controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
    )

    func start(bundle: Bundle = .main) {
        guard Self.isConfigured(bundleURL: bundle.bundleURL, info: bundle.infoDictionary ?? [:]) else { return }
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        controller.startUpdater()
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    nonisolated static func isConfigured(bundleURL: URL, info: [String: Any]) -> Bool {
        let configured = { (key: String) in
            (info[key] as? String).map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
        }
        return bundleURL.pathExtension == "app" && configured("SUFeedURL") && configured("SUPublicEDKey")
    }
}

struct CheckForUpdatesButton: View {
    @ObservedObject var updates: AppUpdates

    var body: some View {
        Button("Check for Updates…") { updates.checkForUpdates() }
            .disabled(!updates.canCheckForUpdates)
    }
}
