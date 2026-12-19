import Foundation
import Observation
import StagefrightBroker
import StagefrightCore

struct DenialDraft: Identifiable {
    let presentation: ReviewSelection.Presentation
    let request: RequestSnapshot
    let suggestedReason: String

    var id: UUID { presentation.requestID }
}

struct DenialReasonEditor {
    private(set) var reason: String
    private var wasEdited = false

    init(_ suggestion: String) { self.reason = suggestion }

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
    private(set) var rules: [ApprovalRule] = []
    private(set) var rulesError: String?
    private(set) var savedRulesByRequest: [UUID: ApprovalRule] = [:]
    var settingsTab = SettingsTab.bindings
    var expandedRuleID: UUID?
    private(set) var ruleRevealGeneration: UInt64 = 0
    private(set) var ruleDraft: RequestSnapshot?
    private(set) var denialDraft: DenialDraft?
    private(set) var presentedResult: RequestRecord?
    private(set) var isPreview = false
    private(set) var interactiveCommandActive = false
    private(set) var scoring: ScoringController?
    private var deciding: Set<UUID> = []
    private var isReviewing = true
    var actionError: String?

    var selected: RequestRecord? { queue.first { $0.id == selection.id } }

    #if STAGEFRIGHT_WORKBENCH
    func loadFixture(queue: [RequestRecord], bindings: [ConfiguredBinding], error: String?, activity: RequestRecord? = nil) {
        isPreview = true
        rules = WorkbenchFixtures.rules
        latestActivity = activity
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
        refreshActivity()
        refreshRules()
    }

    func startupFailed(_ error: Error) {
        startupError = error.localizedDescription
    }

    func receive(_ change: RequestStoreChange) {
        switch change {
        case .bindingsChanged:
            refreshBindings()
            refreshRules()
        case .rulesChanged:
            refreshRules()
        case .stateChanged, .recoveredExecutions:
            refreshActivity()
            refreshQueue()
        case .scoresChanged:
            refreshActivity()
            refreshQueue()
        case .submitted:
            refreshQueue()
        }
        scoring?.receive(change)
    }

    private func refreshActivity() {
        do { latestActivity = try runtime?.store.latestReviewActivity() }
        catch { actionError = error.localizedDescription }
    }

    func select(_ id: UUID) {
        guard ruleDraft == nil, presentedResult == nil, denialDraft == nil, queue.contains(where: { $0.id == id }) else { return }
        selection.select(id)
    }

    func moveSelection(by offset: Int) {
        guard ruleDraft == nil, presentedResult == nil, denialDraft == nil, !queue.isEmpty else { return }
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
        isReviewing && runtime != nil && queueError == nil && ruleDraft == nil && presentedResult == nil && denialDraft == nil && !deciding
            .contains(presentation.requestID)
            && selection.canAct(on: presentation, requiresEnd: requiresEnd)
    }

    func showLatestResult() {
        guard ruleDraft == nil, denialDraft == nil, presentedResult == nil, latestActivity?.state.isTerminal == true else { return }
        presentedResult = latestActivity
    }

    func closeResult() { presentedResult = nil }

    func bindingProblem(for request: RequestSnapshot) -> String? {
        guard settingsError == nil else { return "Stagefright couldn’t verify the active binding." }
        guard let active = bindings.first(where: { $0.id == request.binding.id }) else {
            return "This binding was removed."
        }
        return active.version == request.binding ? nil : "This binding changed after submission."
    }

    func canApprove(_ presentation: ReviewSelection.Presentation) -> Bool {
        guard canAct(on: presentation, requiresEnd: true), let selected else { return false }
        if selected.request.interactive, interactiveCommandActive { return false }
        return bindingProblem(for: selected.request) == nil
    }

    func denialSuggestion(for record: RequestRecord) -> String? {
        if settingsError == nil, let problem = bindingProblem(for: record.request) {
            return problem + " Please resubmit with a current binding."
        }
        return record.score.denialSuggestion
    }

    func stopReviewing() {
        isReviewing = false
        closeResult()
        denialDraft = nil
        ruleDraft = nil
        scoring?.stop()
    }

    @discardableResult
    func approve(_ presentation: ReviewSelection.Presentation, grantRequestedScope: Bool = false) -> Task<Void, Never>? {
        refreshBindings()
        guard let runtime, canApprove(presentation), let reviewed = selected?.request else { return nil }
        let id = presentation.requestID
        deciding.insert(id)
        return Task { [weak self] in
            defer { self?.deciding.remove(id) }
            do {
                if grantRequestedScope { _ = try await runtime.broker.grantAndExecute(reviewed) }
                else { _ = try await runtime.broker.approveAndExecute(reviewed) }
                self?.refreshQueue()
            } catch {
                self?.refreshBindings()
                self?.actionError = error.localizedDescription
                self?.refreshQueue()
            }
        }
    }

    func prepareRule(_ presentation: ReviewSelection.Presentation) {
        guard canApprove(presentation), selected?.request.interactive == false else { return }
        ruleDraft = selected?.request
    }

    func closeRule() { ruleDraft = nil }

    func saveRule(_ request: RequestSnapshot, regex: String?, thisSession: Bool) throws {
        guard let runtime, ruleDraft == request else { throw RequestStoreError.reviewChanged }
        let saved = try runtime.store.saveRule(for: request, regex: regex, thisSession: thisSession)
        savedRulesByRequest[request.id] = saved
        closeRule()
        refreshRules()
    }

    func revokeRule(_ rule: ApprovalRule) throws {
        try runtime?.broker.revokeRule(rule)
        savedRulesByRequest = savedRulesByRequest.filter { $0.value.id != rule.id }
        if expandedRuleID == rule.id { expandedRuleID = nil }
        refreshRules()
    }

    func revealRule(_ id: UUID) {
        settingsTab = .rules
        expandedRuleID = id
        ruleRevealGeneration &+= 1
        closeResult()
    }

    func refreshRules() {
        guard let runtime else { return }
        do {
            try runtime.store.pruneGrants()
            rules = try runtime.store.approvalRules()
            rulesError = nil
        } catch { rulesError = error.localizedDescription }
    }

    func prepareDenial(_ presentation: ReviewSelection.Presentation) {
        guard canAct(on: presentation) else { return }
        refreshBindings()
        refreshQueue()
        guard canAct(on: presentation), let selected else { return }
        denialDraft = DenialDraft(
            presentation: presentation,
            request: selected.request,
            suggestedReason: denialSuggestion(for: selected) ?? ""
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
        interactiveCommandActive = runtime.broker.interactiveCommandActive
        do {
            let previous = selected?.request
            let pending = try runtime.store.queue()
            selection.reconcile(previous: queue.map(\.id), pending: pending.map(\.id))
            if let previous, let current = pending.first(where: { $0.id == previous.id })?.request,
               current != previous {
                selection.invalidatePresentation()
            }
            if let ruleDraft, !pending.contains(where: { $0.request == ruleDraft }) { self.ruleDraft = nil }
            if !savedRulesByRequest.isEmpty {
                let pendingIDs = Set(pending.map(\.id))
                savedRulesByRequest = savedRulesByRequest.filter { pendingIDs.contains($0.key) }
            }
            queue = pending
            queueError = nil
            if denialDraft?.presentation != selection.presentation { denialDraft = nil }
        } catch {
            ruleDraft = nil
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
