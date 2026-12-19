import Foundation
import StagefrightBroker
import StagefrightCore

final class StagefrightRuntime: Sendable {
    let paths: StagefrightPaths
    let store: RequestStore
    let broker: CredentialBroker
    let changes: AsyncStream<RequestStoreChange>
    let isIsolatedQA: Bool
    private let scoringEnvironmentKey: String?
    private let events: AsyncStream<RequestStoreChange>.Continuation
    private let socket: UnixSocketServer
    private let noticeSignals: AsyncStream<Void>.Continuation
    private let noticeDelivery: Task<Void, Never>

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        codexQueue: CodexQueue? = nil,
        terminalLauncher: TerminalLauncher? = nil
    ) throws {
        let paths = try StagefrightPaths.configured(environment: environment)
        let isIsolatedQA = environment["STAGEFRIGHT_QA"] != nil
        if isIsolatedQA {
            let actualPath = paths.directory.standardizedFileURL.resolvingSymlinksInPath().path
            let defaultPath = StagefrightPaths.currentUser.directory.resolvingSymlinksInPath().path
            guard environment["STAGEFRIGHT_QA"] == "1", actualPath != defaultPath else {
                throw RuntimeError.qaRequiresPrivateDirectory
            }
            #if !DEBUG
            throw RuntimeError.qaRequiresDebug
            #endif
        }
        try paths.prepare()

        let (changes, events) = AsyncStream.makeStream(of: RequestStoreChange.self)
        let (notices, noticeSignals) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let store = try RequestStore(databaseURL: paths.database, onChange: { change in
            events.yield(change)
            if CodexNoticeDeliveryWorker.shouldWake(on: change) { noticeSignals.yield(()) }
        })
        let options = try? ScoringOptions.load(from: paths.directory.appendingPathComponent("scoring.json"))
        store.setRuleAssessmentModel(options?.automaticModel)
        let broker: CredentialBroker
        #if DEBUG
        if isIsolatedQA {
            broker = try CredentialBroker(
                store: store, isolatedKeychainAt: paths.directory.appendingPathComponent("qa.keychain-db"),
                terminalLauncher: terminalLauncher
            )
        } else {
            broker = CredentialBroker(store: store, terminalLauncher: terminalLauncher)
        }
        #else
        broker = CredentialBroker(store: store, terminalLauncher: terminalLauncher)
        #endif
        let service = RequestService(
            store: store, onAutoApproval: broker.scheduleApproved, inspectExecutable: CredentialBroker.inspectExecutable,
            inspectDirectory: CredentialBroker.inspectDirectory
        )
        self.socket = try UnixSocketServer(socketURL: paths.socket, beforeServing: {
            try store.recoverInterruptedExecutions()
            try store.recoverInterruptedCodexNotices()
        }) { service.handle($0) }
        let queue = codexQueue ?? CodexQueue(
            environment: environment, accountHome: FileManager.default.homeDirectoryForCurrentUser.path
        )
        let worker = CodexNoticeDeliveryWorker(store: store, send: queue.send)
        self.noticeSignals = noticeSignals
        self.noticeDelivery = Task.detached(priority: .utility) { await worker.run(signals: notices) }
        noticeSignals.yield(())
        self.paths = paths
        self.store = store
        self.broker = broker
        self.changes = changes
        self.events = events
        self.isIsolatedQA = isIsolatedQA
        self.scoringEnvironmentKey = isIsolatedQA ? nil : environment["OPENROUTER_API_KEY"]
    }

    @MainActor
    func makeScoringController() -> ScoringController {
        ScoringController(
            store: store,
            settingsURL: paths.directory.appendingPathComponent("scoring.json"),
            credentials: isIsolatedQA ? EphemeralScoringCredentials() : OpenRouterKeychain(),
            environmentKey: scoringEnvironmentKey,
            transport: isIsolatedQA ? DisabledScoringTransport() : nil
        )
    }

    func beginShutdown() -> Task<Void, Never> {
        broker.stopAcceptingExecutions()
        noticeSignals.finish()
        noticeDelivery.cancel()
        return Task {
            await broker.waitForActiveExecution()
            await noticeDelivery.value
            await socket.stopAndWait()
            events.finish()
        }
    }

    deinit {
        noticeSignals.finish()
        noticeDelivery.cancel()
        events.finish()
    }
}

private enum RuntimeError: LocalizedError {
    case qaRequiresPrivateDirectory
    case qaRequiresDebug

    var errorDescription: String? {
        switch self {
        case .qaRequiresPrivateDirectory:
            "Set STAGEFRIGHT_QA=1 and select a separate private STAGEFRIGHT_STATE_DIR for testing."
        case .qaRequiresDebug:
            "Isolated Keychain testing requires a debug build of Stagefright."
        }
    }
}
