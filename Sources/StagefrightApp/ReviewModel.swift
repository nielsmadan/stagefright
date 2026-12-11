import Foundation
import Observation
import StagefrightBroker
import StagefrightCore

struct DenialDraft: Identifiable {
    let presentation: ReviewSelection.Presentation
    let bindingID: String
    let suggestedReason: String

    var id: UUID { presentation.requestID }
}

struct DenialReasonEditor {
    private(set) var reason: String
    private var wasEdited = false

    init(_ suggestion: String) { reason = suggestion }

    mutating func edit(_ text: String) {
        reason = text
        wasEdited = true
    }

    mutating func updateSuggestion(_ suggestion: String?) {
        if !wasEdited { reason = suggestion ?? "" }
    }
}

@MainActor
@Observable
final class ReviewModel {
    private(set) var runtime: StagefrightRuntime?
    private(set) var queue: [RequestRecord] = []
    private(set) var bindings: [ConfiguredBinding] = []
    private(set) var selection = ReviewSelection()
    private(set) var latestActivity: RequestRecord?
    private(set) var startupError: String?
    private(set) var queueError: String?
    private(set) var settingsError: String?
    private(set) var denialDraft: DenialDraft?
    private(set) var scoring: ScoringController?
    private var deciding: Set<UUID> = []
    private var isReviewing = true
    var actionError: String?

    var selected: RequestRecord? { queue.first { $0.id == selection.id } }

    #if STAGEFRIGHT_WORKBENCH
    func loadFixture(queue: [RequestRecord], bindings: [ConfiguredBinding], error: String?) {
        self.queue = queue
        self.bindings = bindings
        startupError = error
        selection.select(queue.first?.id)
    }
    #endif

    func connect(_ runtime: StagefrightRuntime, scoring: ScoringController? = nil) {
        self.runtime = runtime
        self.scoring = scoring ?? runtime.makeScoringController()
        self.scoring?.start()
        refreshQueue()
        refreshBindings()
    }

    func startupFailed(_ error: Error) {
        startupError = error.localizedDescription
    }

    func receive(_ change: RequestStoreChange) {
        switch change {
        case .bindingsChanged:
            refreshBindings()
        case .stateChanged(let id):
            do {
                latestActivity = try runtime?.store.request(id)
            } catch {
                actionError = error.localizedDescription
            }
            refreshQueue()
        case .submitted, .scoresChanged, .recoveredExecutions:
            refreshQueue()
        }
        scoring?.receive(change)
    }

    func select(_ id: UUID) {
        guard denialDraft == nil, queue.contains(where: { $0.id == id }) else { return }
        selection.select(id)
    }

    func moveSelection(by offset: Int) {
        guard denialDraft == nil, !queue.isEmpty else { return }
        let current = queue.firstIndex { $0.id == selection.id } ?? 0
        select(queue[max(0, min(current + offset, queue.count - 1))].id)
    }

    func setPresented(_ isPresented: Bool, for presentation: ReviewSelection.Presentation) {
        selection.setPresented(isPresented, for: presentation)
    }

    func setEndVisible(_ isVisible: Bool, for presentation: ReviewSelection.Presentation) {
        selection.setEndVisible(isVisible, for: presentation)
    }

    func canAct(on presentation: ReviewSelection.Presentation, requiresEnd: Bool = false) -> Bool {
        isReviewing && runtime != nil && queueError == nil && denialDraft == nil && !deciding.contains(presentation.requestID)
            && selection.canAct(on: presentation, requiresEnd: requiresEnd)
    }

    func stopReviewing() {
        isReviewing = false
        denialDraft = nil
        scoring?.stop()
    }

    @discardableResult
    func approve(_ presentation: ReviewSelection.Presentation) -> Task<Void, Never>? {
        guard let runtime, canAct(on: presentation, requiresEnd: true), let reviewed = selected?.request else { return nil }
        let id = presentation.requestID
        deciding.insert(id)
        return Task { [weak self] in
            defer { self?.deciding.remove(id) }
            do {
                _ = try await runtime.broker.approveAndExecute(reviewed)
                self?.refreshQueue()
            } catch {
                self?.actionError = error.localizedDescription
                self?.refreshQueue()
            }
        }
    }

    func prepareDenial(_ presentation: ReviewSelection.Presentation) {
        guard canAct(on: presentation) else { return }
        refreshQueue()
        guard canAct(on: presentation), let selected else { return }
        denialDraft = DenialDraft(
            presentation: presentation,
            bindingID: selected.request.binding.id,
            suggestedReason: selected.score.denialSuggestion ?? ""
        )
    }

    func cancelDenial() {
        denialDraft = nil
    }

    func deny(_ draft: DenialDraft, reason: String) throws {
        guard isReviewing, let runtime, denialDraft?.presentation == draft.presentation,
              selection.canAct(on: draft.presentation, requiresEnd: false) else { return }
        guard try runtime.store.deny(draft.id, reason: reason) else {
            cancelDenial()
            refreshQueue()
            return
        }
        cancelDenial()
        refreshQueue()
    }

    func score(_ presentation: ReviewSelection.Presentation) {
        guard canAct(on: presentation), selected?.score.isPending != true else { return }
        scoring?.requestSecondOpinion(presentation.requestID)
    }

    private func refreshQueue() {
        guard let runtime else { return }
        do {
            let previous = selected?.request
            let pending = try runtime.store.queue()
            selection.reconcile(previous: queue.map(\.id), pending: pending.map(\.id))
            if let previous, let current = pending.first(where: { $0.id == previous.id })?.request,
               current != previous {
                selection.invalidatePresentation()
            }
            queue = pending
            queueError = nil
            if denialDraft?.presentation != selection.presentation { denialDraft = nil }
        } catch {
            queue = []
            selection.select(nil)
            denialDraft = nil
            queueError = error.localizedDescription
        }
    }

    func refreshBindings() {
        guard let runtime else { return }
        do {
            bindings = try runtime.store.configuredBindings()
            settingsError = nil
        } catch {
            settingsError = error.localizedDescription
        }
    }
}
