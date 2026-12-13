import Camlock
import Foundation
import Observation
import StagefrightCore

struct ScoringOptions: Codable, Equatable {
    var automaticModel = ""
    var secondOpinionModel = ""
    var source: CredentialSource = .appKey

    func model(for kind: ScoreKind) -> String {
        kind == .automatic ? automaticModel : secondOpinionModel
    }

    static func load(from url: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url)).validated()
    }

    func validated() throws -> Self {
        let automatic = try Self.modelID(automaticModel)
        let opinion = try Self.modelID(secondOpinionModel)
        return Self(automaticModel: automatic, secondOpinionModel: opinion, source: source)
    }

    private static func modelID(_ input: String) throws -> String {
        let model = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.isEmpty { return "" }
        guard model.utf8.count <= 255, model.utf8.allSatisfy({ (33...126).contains($0) }),
              let separator = model.firstIndex(of: "/"), separator != model.startIndex,
              model.index(after: separator) != model.endIndex else {
            throw ScoringConfigurationError.invalidModel
        }
        return model
    }
}

@MainActor
@Observable
final class ScoringController {
    private struct Job {
        let request: RequestSnapshot
        let revision: Int
    }

    private struct Running {
        let job: Job
        let task: Task<Void, Never>
    }

    private static let interrupted = "The assessment was interrupted. Manual review is still available."
    private static let kinds: [ScoreKind] = [.automatic, .secondOpinion]

    private let store: RequestStore
    private let settingsURL: URL
    private let credentials: any ScoringCredentials
    private let environmentKey: String?
    private let invalidEnvironmentKey: Bool
    private let transport: (any HTTPTransport)?
    private var storedKey: String?
    @ObservationIgnored private var didLoadKey = false
    @ObservationIgnored private var keyLoad: Task<Void, Never>?
    @ObservationIgnored private var scorers: [ScoreKind: CamlockScoring] = [:]
    @ObservationIgnored private var waiting: [ScoreKind: [Job]] = [:]
    @ObservationIgnored private var running: [ScoreKind: [UUID: Running]] = [:]
    @ObservationIgnored private var stopped = false

    private var configurationFailures: [ScoreKind: String] = [:]
    private var assessmentFailures: [ScoreKind: String] = [:]
    private(set) var options = ScoringOptions()
    private(set) var settingsLoadError: String?
    private(set) var error: String?
    private(set) var credentialError: String?
    private(set) var isAccessingKeychain = false
    var reviewError: String? { settingsLoadError ?? error ?? configurationFailures[.automatic] ?? configurationFailures[.secondOpinion] }
    var hasStoredKey: Bool { storedKey != nil }
    var environmentKeyStatus: String {
        if invalidEnvironmentKey { return "Invalid key · check OPENROUTER_API_KEY for whitespace or unsupported characters" }
        return environmentKey == nil ? "Missing key · launch with OPENROUTER_API_KEY" : "Environment key available"
    }
    var hasSelectedKey: Bool { options.source == .appKey ? hasStoredKey : environmentKey != nil }
    var offersSecondOpinion: Bool { !options.secondOpinionModel.isEmpty && hasSelectedKey && configurationFailures[.secondOpinion] == nil }

    func readiness(for kind: ScoreKind) -> String {
        if settingsLoadError != nil { return "Unavailable · saved settings could not be read" }
        guard !options.model(for: kind).isEmpty else { return "Off" }
        if options.source == .appKey {
            if isAccessingKeychain { return "Checking Keychain…" }
            if credentialError != nil { return "Unavailable · Keychain access failed" }
        }
        guard hasSelectedKey else {
            return options.source == .appKey ? "Missing key · save an OpenRouter key" : environmentKeyStatus
        }
        if let message = configurationFailures[kind] { return "Unavailable · " + message }
        if let message = assessmentFailures[kind] { return "Last assessment failed · " + ReviewText.narrative(message) }
        return "Configured"
    }

    init(
        store: RequestStore, settingsURL: URL, credentials: any ScoringCredentials,
        environmentKey: String? = nil, transport: (any HTTPTransport)? = nil
    ) {
        self.store = store
        self.settingsURL = settingsURL
        self.credentials = credentials
        self.environmentKey = environmentKey.flatMap { try? OpenRouterKeychain.validate($0) }
        invalidEnvironmentKey = environmentKey != nil && self.environmentKey == nil
        self.transport = transport
    }

    func start() {
        do {
            options = try ScoringOptions.load(from: settingsURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        } catch {
            settingsLoadError = "Stagefright couldn’t read the saved scoring settings."
        }
        rebuildScorers(Self.kinds)
        perform {
            let records = try store.queue() + store.unfinishedRuleAssessments()
            try recover(records, kind: .secondOpinion, reportInterruption: true)
            if scorers[.automatic] != nil {
                try startAutomatic(records)
            } else if !waitingForAutomaticKey {
                try recover(records, kind: .automatic, reportInterruption: true)
            }
        }
        loadKeyForScoringIfNeeded()
    }

    func update(_ draft: ScoringOptions) throws {
        let next = try draft.validated()
        try JSONEncoder().encode(next).write(to: settingsURL, options: .atomic)
        let affected = Self.kinds.filter { next.source != options.source || next.model(for: $0) != options.model(for: $0) }
        settingsLoadError = nil
        options = next
        updateScoring(affected)
        loadKeyForScoringIfNeeded()
    }

    func loadKeyIfNeeded() {
        guard !didLoadKey, !isAccessingKeychain, !stopped else { return }
        isAccessingKeychain = true
        credentialError = nil
        keyLoad = Task { [weak self, credentials] in
            let result = await Task.detached(priority: .userInitiated) { Result { try credentials.load() } }.value
            guard let self else { return }
            defer {
                self.isAccessingKeychain = false
                self.keyLoad = nil
            }
            guard !self.stopped else { return }
            switch result {
            case .success(let key):
                self.didLoadKey = true
                self.storedKey = key
                if self.options.source == .appKey {
                    self.updateScoring(Self.kinds, retryFailures: false)
                }
            case .failure(let error):
                self.credentialError = error.localizedDescription
                if self.options.source == .appKey {
                    self.updateScoring(Self.kinds, retryFailures: false)
                }
            }
        }
    }

    func saveKey(_ key: String) async throws {
        let key = try OpenRouterKeychain.validate(key)
        try await changeKey(to: key) { try $0.save(key) }
    }

    func removeKey() async throws {
        try await changeKey(to: nil) { try $0.remove() }
    }

    private func changeKey(
        to key: String?, _ change: @escaping @Sendable (any ScoringCredentials) throws -> Void
    ) async throws {
        await keyLoad?.value
        guard !isAccessingKeychain else { throw ScoringConfigurationError.keychainBusy }
        isAccessingKeychain = true
        defer { isAccessingKeychain = false }
        try await Task.detached(priority: .userInitiated) { [credentials] in try change(credentials) }.value
        didLoadKey = true
        storedKey = key
        credentialError = nil
        if options.source == .appKey { updateScoring(Self.kinds) }
    }

    func receive(_ change: RequestStoreChange) {
        guard !stopped else { return }
        switch change {
        case .submitted(let id):
            guard scorers[.automatic] != nil else { return }
            perform {
                if let record = try store.request(id), record.state == .pending {
                    try startAutomatic([record])
                }
            }
        case .stateChanged(let id):
            do {
                if let record = try store.request(id), record.approvalRuleID != nil {
                    if scorers[.automatic] != nil {
                        try startAutomatic([record])
                    } else if !waitingForAutomaticKey {
                        try recover([record], kind: .automatic)
                    }
                    return
                }
            } catch { self.error = "Stagefright couldn’t update the automatic assessment." }
            for kind in Self.kinds {
                waiting[kind]?.removeAll { $0.request.id == id }
                running[kind]?.removeValue(forKey: id)?.task.cancel()
                pump(kind)
            }
        case .recoveredExecutions, .scoresChanged, .bindingsChanged, .rulesChanged:
            break
        }
    }

    func requestSecondOpinion(_ id: UUID) {
        guard !stopped, scorers[.secondOpinion] != nil else { return }
        perform {
            guard let record = try store.request(id), record.state == .pending, !record.score.isPending else { return }
            try begin([record], kind: .secondOpinion)
        }
    }

    func stop() {
        stopped = true
        waiting.removeAll()
        for attempts in running.values {
            for attempt in attempts.values { attempt.task.cancel() }
        }
        running.removeAll()
    }

    private func loadKeyForScoringIfNeeded() {
        guard options.source == .appKey, Self.kinds.contains(where: { !options.model(for: $0).isEmpty }) else { return }
        loadKeyIfNeeded()
    }

    private func updateScoring(_ affected: [ScoreKind], retryFailures: Bool = true) {
        guard !stopped else { return }
        error = nil
        if retryFailures {
            for kind in affected { assessmentFailures[kind] = nil }
        }
        rebuildScorers(affected)
        perform {
            let records = try store.queue() + store.unfinishedRuleAssessments()
            for kind in affected {
                let attempts = running.removeValue(forKey: kind) ?? [:]
                for attempt in attempts.values { attempt.task.cancel() }
                waiting.removeValue(forKey: kind)
                if kind == .automatic && scorers[kind] != nil {
                    try startAutomatic(records, retryFailures: retryFailures)
                } else if kind != .automatic || !waitingForAutomaticKey {
                    try recover(records, kind: kind)
                }
            }
        }
    }

    private var waitingForAutomaticKey: Bool {
        options.source == .appKey && !didLoadKey && credentialError == nil && !options.automaticModel.isEmpty
    }

    private func rebuildScorers(_ affected: [ScoreKind]) {
        let key = options.source == .appKey ? storedKey : environmentKey
        for kind in affected {
            configurationFailures[kind] = nil
            let model = options.model(for: kind)
            if let key, !model.isEmpty {
                do {
                    scorers[kind] = try CamlockScoring(model: model, kind: kind, source: options.source,
                                                       key: key, transport: transport)
                } catch {
                    scorers[kind] = nil
                    configurationFailures[kind] = "Stagefright couldn’t configure \(model)."
                }
            } else {
                scorers[kind] = nil
            }
        }
        store.setRuleAssessmentModel(scorers[.automatic] != nil || waitingForAutomaticKey ? options.automaticModel : nil)
    }

    private func recover(_ records: [RequestRecord], kind: ScoreKind, reportInterruption: Bool = false) throws {
        for record in records {
            let state = kind == .automatic ? record.automaticScore : record.score
            guard state.isPending else { continue }
            let finished = try store.finishScore(record.id, revision: state.revision, kind: kind, with: .failed(message: Self.interrupted))
            if finished && reportInterruption && state.model == options.model(for: kind) {
                assessmentFailures[kind] = Self.interrupted
            }
        }
    }

    private func startAutomatic(_ records: [RequestRecord], retryFailures: Bool = false) throws {
        let eligible = records.filter { record in
            guard running[.automatic]?[record.id] == nil,
                  waiting[.automatic]?.contains(where: { $0.request.id == record.id }) != true else { return false }
            let state = record.automaticScore
            if state.isPending || state.model != options.automaticModel { return true }
            if case .failed(let reason) = state.completion {
                return retryFailures || reason == Self.interrupted
            }
            return false
        }
        try begin(eligible, kind: .automatic)
    }

    private func begin(_ records: [RequestRecord], kind: ScoreKind) throws {
        let snapshots = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.request) })
        let model = options.model(for: kind)
        let pending = records.filter { $0.state == .pending }
        var attempts = try store.beginScores(pending.map(\.id), kind: kind, model: model)
        if kind == .automatic {
            attempts += try records.filter { $0.approvalRuleID != nil }.compactMap { try store.beginRuleAssessment($0.id, model: model) }
        }
        waiting[kind, default: []].append(contentsOf: attempts.compactMap { attempt in
            snapshots[attempt.requestID].map { Job(request: $0, revision: attempt.revision) }
        })
        pump(kind)
    }

    private func pump(_ kind: ScoreKind) {
        guard let scorer = scorers[kind], !stopped else { return }
        while (running[kind]?.count ?? 0) < 4, let job = waiting[kind]?.first {
            waiting[kind]?.removeFirst()
            let id = job.request.id
            let task = Task { [weak self] in
                let result = await scorer.score(job.request, kind: kind)
                guard let self, !Task.isCancelled, self.running[kind]?[id]?.job.revision == job.revision else { return }
                self.running[kind]?.removeValue(forKey: id)
                self.perform {
                    if try self.store.finishScore(id, revision: job.revision, kind: kind, with: result) {
                        switch result {
                        case .scored: self.assessmentFailures[kind] = nil
                        case .failed(let reason): self.assessmentFailures[kind] = reason
                        }
                    }
                }
                self.pump(kind)
            }
            running[kind, default: [:]][id] = Running(job: job, task: task)
        }
    }

    private func perform(_ work: () throws -> Void) {
        do {
            try work()
        } catch {
            self.error = "Stagefright couldn’t update request assessments. Manual review is still available."
        }
    }
}
