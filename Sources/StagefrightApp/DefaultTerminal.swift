import AppKit
import OSLog
import StagefrightBroker
import UniformTypeIdentifiers

enum DefaultTerminal {
    private static let logger = Logger(subsystem: "com.nielsmadan.stagefright", category: "terminal")

    static func launcher(helperURL: URL) throws -> TerminalLauncher {
        try TerminalLauncher(helperURL: helperURL) { script, completion in
            Task { @MainActor in
                let workspace = NSWorkspace.shared
                let handlers = workspace.urlsForApplications(toOpen: script)
                let preferred = workspace.urlForApplication(toOpen: .unixExecutable).flatMap { application in
                    handlers.contains(application) ? application : nil
                }
                let fallback = workspace.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
                let applications = [preferred, fallback == preferred ? nil : fallback].compactMap(\.self)
                for application in applications {
                    guard FileManager.default.fileExists(atPath: script.path) else { break }
                    do {
                        _ = try await workspace.open([script], withApplicationAt: application, configuration: .init())
                        completion(true)
                        return
                    } catch {
                        let failure = error as NSError
                        logger
                            .error(
                                "Could not open terminal \(application.lastPathComponent, privacy: .public): \(failure.domain, privacy: .public) \(failure.code, privacy: .public)."
                            )
                    }
                }
                completion(false)
            }
        }
    }
}
