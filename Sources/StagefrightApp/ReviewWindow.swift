import ShortcutKit
import StagefrightCore
import SwiftUI

struct ReviewWindow: View {
    let delegate: StagefrightDelegate
    var showsStartupProgress = true
    var openBindingSettings: (() -> Void)?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var isKey = false

    private var model: ReviewModel { delegate.model }

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 222, idealWidth: 262, maxWidth: 370)
            detail.frame(minWidth: 474, maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            ReviewWindowWitness { delegate.registerReviewWindow($0) }
        }
        .background {
            if isKey, model.ruleDraft == nil, model.denialDraft == nil, model.presentedResult == nil {
                Color.clear
                    .frame(width: 0, height: 0)
                    .activeShortcutContext(delegate.shortcuts.review) { action, _ in delegate.handle(action) }
            }
        }
        .onAppear {
            let open = openWindow
            delegate.openReview = { open(id: StagefrightDelegate.reviewWindowID) }
            isKey = delegate.reviewIsKey
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            isKey = delegate.reviewIsKey
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            isKey = delegate.reviewIsKey
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            isKey = delegate.reviewIsKey
        }
        .onChange(of: model.ruleDraft != nil || model.denialDraft != nil || model.presentedResult != nil) { _, _ in
            Task { @MainActor in isKey = delegate.reviewIsKey }
        }
        .sheet(item: Binding(get: { model.ruleDraft }, set: { if $0 == nil { model.closeRule() } })) { request in
            ApprovalRuleEditor(model: model, request: request)
        }
        .sheet(item: Binding(get: { model.denialDraft }, set: { if $0 == nil { model.cancelDenial() } })) { draft in
            DenialSheet(
                draft: draft,
                model: model,
                submit: { try model.deny(draft, reason: $0) }, cancel: model.cancelDenial
            )
        }
        .sheet(item: Binding(get: { model.presentedResult }, set: { if $0 == nil { model.closeResult() } })) { result in
            ResultSheet(record: result, model: model, viewRule: { id in
                model.revealRule(id)
                openSettings()
            }, close: model.closeResult)
        }
        .alert("Stagefright", isPresented: Binding(
            get: { model.actionError != nil },
            set: { if !$0 { model.actionError = nil } }
        )) {
            Button("OK", role: .cancel) { model.actionError = nil }
        } message: {
            Text(model.actionError ?? "")
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Inbox").font(.title2.weight(.semibold))
                Spacer()
                Text("\(model.queue.count) pending")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 16)

            if model.queue.isEmpty {
                VStack {
                    if model.runtime?.isIsolatedQA == true {
                        Label("Isolated Keychain", systemImage: "testtube.2")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 17)
            } else {
                inboxList
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let activity = model.latestActivity, activity.state.isTerminal {
                    Button(action: model.showLatestResult) {
                        HStack {
                            activityLabel(activity)
                            Spacer()
                            Image(systemName: "chevron.right")
                        }
                    }
                    .buttonStyle(.borderless)
                    .help("View latest result")
                    .accessibilityHint("View latest result")
                }
                if let activity = model.latestActivity, !activity.state.isTerminal {
                    activityLabel(activity)
                }
                HStack {
                    settingsLink { Label("Settings", systemImage: "gearshape") }
                        .buttonStyle(.borderless)
                    Spacer()
                    if model.runtime?.isIsolatedQA == true, !model.queue.isEmpty {
                        Image(systemName: "testtube.2").help("Isolated Keychain")
                    }
                }
                .font(.callout)
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 11)
            .foregroundStyle(.secondary)
        }
        .background(.regularMaterial)
    }

    private func activityLabel(_ activity: RequestRecord) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(activity.request.binding.id).lineLimit(1)
                Text((activity.approvalRuleID == nil ? "" : activity.approvalLabel + " · ") + activity.state.displayName)
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: activity.state.symbol)
        }
    }

    @ViewBuilder
    private func settingsLink(@ViewBuilder label: () -> some View) -> some View {
        if let openBindingSettings {
            Button(action: openBindingSettings, label: label)
        } else {
            SettingsLink(label: label)
        }
    }

    private var inboxList: some View {
        ScrollViewReader { proxy in
            List(selection: Binding(get: { model.selection.id }, set: { if let id = $0 { model.select(id) } })) {
                ForEach(model.queue) { record in
                    RequestRow(record: record)
                        .tag(record.id)
                        .id(record.id)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .onChange(of: model.selection.id) { _, selected in
                if let selected { proxy.scrollTo(selected) }
            }
            .onChange(of: model.queue.map(\.id)) { old, new in
                if let id = model.selection.id, old.firstIndex(of: id) != new.firstIndex(of: id) {
                    proxy.scrollTo(id)
                }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let message = model.startupError ?? model.queueError {
            ContentUnavailableView("Review unavailable", systemImage: "exclamationmark.triangle", description: Text(message))
        } else if let record = model.selected, let presentation = model.selection.presentation {
            RequestDetail(record: record, presentation: presentation, delegate: delegate, viewRule: { id in
                model.revealRule(id)
                openSettings()
            })
            .id(presentation)
            .onAppear { model.setPresented(true, for: presentation) }
            .onDisappear { model.setPresented(false, for: presentation) }
        } else if model.runtime == nil, showsStartupProgress {
            ProgressView("Opening Stagefright…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("No pending requests", systemImage: "checkmark.seal")
            } description: {
                Text(model.bindings.isEmpty
                    ? "Add a credential binding to receive command requests."
                    : "Command requests will appear here when an agent submits them.")
            } actions: {
                if model.bindings.isEmpty {
                    settingsLink { Text("Open Settings") }
                }
            }
        }
    }
}

private struct RequestRow: View {
    let record: RequestRecord

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "terminal")
                .font(.system(size: 13, weight: .medium))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(record.request.binding.id)
                        .font(.system(.body, design: .monospaced, weight: .semibold))
                        .lineLimit(1)
                    if record.request.origin.isAgentChosen {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .help("Runs a program that is not attached to this binding")
                    }
                    if record.request.interactive {
                        Image(systemName: "keyboard")
                            .help("Requires interaction in your terminal")
                            .accessibilityLabel("Interactive command")
                    }
                }
                CommandSummary(request: record.request)
                Text(ReviewText.narrative(record.request.reason))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}

private struct RequestDetail: View {
    let record: RequestRecord
    let presentation: ReviewSelection.Presentation
    let delegate: StagefrightDelegate
    let viewRule: (UUID) -> Void

    private var model: ReviewModel { delegate.model }
    private var request: RequestSnapshot { record.request }
    private var binding: BindingDefinition { request.binding.definition }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Caller’s reason").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(ReviewText.narrative(request.reason))
                            .font(.body)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    scoring
                    exactTarget
                    Color.clear
                        .frame(height: 1)
                        .onScrollVisibilityChange(threshold: 0.5) { model.setEndVisible($0, for: presentation) }
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            actions
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Request review")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                CommandSummary(request: request)
                Text(request.id.uuidString.lowercased())
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Label("Pending", systemImage: "clock")
                .font(.caption.weight(.medium))
                .padding(.vertical, 5)
                .padding(.horizontal, 8)
                .background(.quaternary, in: Capsule())
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private var exactTarget: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Exact command")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 9) {
                ExactValue(label: "Binding", value: "\(binding.id) · revision \(request.binding.revision)")
                ExactValue(label: "Credential variable", value: binding.credential.environmentVariable)
                if request.interactive {
                    Label("Requires interaction in your terminal", systemImage: "keyboard")
                        .font(.callout.weight(.medium))
                }
                if request.origin.isAgentChosen {
                    UnattachedWarning(variable: binding.credential.environmentVariable)
                }
                ExactValue(label: request.origin.executableLabel, value: ReviewText.literal(request.executable.path))
                if let startedAs = request.startedAs {
                    ExactValue(label: "Started as", value: ReviewText.literal(startedAs))
                }
                ExactValue(label: "Working directory", value: request.effectiveDirectory.map(ReviewText.literal) ?? "Not recorded")
                if let path = request.distinctSubmittedDirectory {
                    ExactValue(label: "Submitted directory", value: ReviewText.literal(path))
                }
                Divider()
                arguments
                Divider()
                ExactValue(label: "Executable SHA-256", value: request.executable.sha256)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
            Text("Each row is one argument. Spaces and non-ASCII characters are escaped.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var arguments: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(request.arguments.count == 1 ? "1 argument" : "\(request.arguments.count) arguments")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(request.arguments.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text("\(index + 1)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 23, alignment: .trailing)
                    LiteralText(value: ReviewText.literal(request.arguments[index]))
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder
    private var scoring: some View {
        if record.automaticScore.revision > 0 || record.score.revision > 0 || model.scoring?.reviewError != nil {
            VStack(alignment: .leading, spacing: 9) {
                if record.automaticScore.revision > 0 {
                    assessment("Automatic assessment", state: record.automaticScore)
                }
                if record.score.revision > 0 {
                    assessment("Second opinion", state: record.score)
                }
                if let error = model.scoring?.reviewError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                Text("Advisory only. You decide whether this exact command runs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func assessment(_ title: String, state: ScoreState) -> some View {
        if state.isPending {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("\(title) in progress…")
            }
            .font(.callout)
        } else if case .scored(let score) = state.completion {
            let recommendation = score.recommendation == .review ? "manual review" : score.recommendation.rawValue
            VStack(alignment: .leading, spacing: 4) {
                Label("\(title) · \(score.risk.rawValue) risk · \(recommendation)", systemImage: "sparkles")
                    .font(.callout.weight(.medium))
                if let rationale = score.rationale {
                    Text(ReviewText.narrative(rationale))
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let model = state.model {
                    Text(ReviewText.narrative(model)).font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if case .failed(let message) = state.completion {
            Label("\(title) failed", systemImage: "exclamationmark.circle")
                .font(.callout)
            Text(ReviewText.narrative(message)).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var ruleActions: some View {
        HStack(spacing: 8) {
            if !request.interactive {
                Button("Auto-approve similar requests…") { model.prepareRule(presentation) }
                    .disabled(!model.canApprove(presentation))
            }
            if model.scoring?.offersSecondOpinion == true {
                actionButton("Get Second Opinion", action: .score, disabled: record.score.isPending)
            }
        }
    }

    private var decisions: some View {
        HStack(spacing: 8) {
            actionButton("Deny…", action: .deny)
            actionButton(approvalTitle, action: .approve)
                .buttonStyle(.borderedProminent)
        }
    }

    private var approvalTitle: String {
        if request.interactive { return "Approve & Open Terminal" }
        return request.grantMode == nil ? "Approve & Run" : "Approve once"
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            if request.interactive, model.interactiveCommandActive {
                Text("Finish the active terminal session before approving another interactive command.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let mode = request.grantMode {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Requested grant · " + mode.label).font(.headline)
                    Text(request.approvalSession == nil
                        ? "Anyone with the private grant handle can repeat this exact command in this directory."
                        : "Only this paired session can use the grant handle to repeat this exact command in this directory.")
                        .font(.callout)
                    Button("Grant & Run") { model.approve(presentation, grantRequestedScope: true) }
                        .disabled(!model.canApprove(presentation))
                }
            }
            if let saved = model.savedRulesByRequest[record.id] {
                HStack {
                    Label(saved.session == nil
                        ? "Rule saved for any session. This request is still pending."
                        : "Rule saved for this session. This request is still pending.", systemImage: "checkmark.circle")
                    Spacer()
                    Button("View rule") { viewRule(saved.id) }
                }.font(.callout)
            }
            ViewThatFits(in: .horizontal) {
                HStack { ruleActions.fixedSize(); Spacer(); decisions.fixedSize() }
                VStack(alignment: .leading, spacing: 6) {
                    ruleActions
                    HStack { Spacer(); decisions }
                }
            }
            if let problem = model.bindingProblem(for: request) {
                Label(problem + " Approval is unavailable.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
            }
            if model.isPreview {
                Text("Preview only. Review actions and command execution are disabled.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.bindingProblem(for: request) == nil, !model.selection.isEndVisible {
                Text(request.interactive
                    ? "Scroll through the exact command to approve it."
                    : "Scroll through the exact command to approve it or create a rule.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    private func actionButton(
        _ title: String, action: ReviewAction, disabled: Bool = false
    ) -> some View {
        Button {
            delegate.handle(action, for: presentation)
        } label: {
            HStack(spacing: 5) {
                Text(title)
                Text(delegate.shortcuts.hint(action))
                    .font(.caption)
                    .opacity(0.8)
                    .accessibilityHidden(true)
            }
        }
        .disabled(disabled || !(action == .approve ? model.canApprove(presentation) : model.canAct(on: presentation)))
        .controlSize(.large)
    }
}

private struct UnattachedWarning: View {
    let variable: String

    var body: some View {
        Label {
            Text(
                "Not attached to this binding. The agent chose this program, and it receives \(variable) if you approve. Check what it is before approving."
            )
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout.weight(.medium))
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
    }
}

private extension CommandOrigin {
    var executableLabel: String {
        switch self {
        case .primary: "Executable"
        case .attached: "Executable (attached to binding)"
        case .agentChosen: "Executable (chosen by agent)"
        }
    }
}

private struct ExactValue: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            LiteralText(value: value)
        }
    }
}

private struct LiteralText: View {
    let value: String

    var body: some View {
        Text(verbatim: value)
            .font(.system(.callout, design: .monospaced))
            .environment(\.layoutDirection, .leftToRight)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct DenialSheet: View {
    let draft: DenialDraft
    let model: ReviewModel
    let submit: (String) throws -> Void
    let cancel: () -> Void
    @State private var editor: DenialReasonEditor
    @State private var error: String?
    @FocusState private var editingReason: Bool

    init(draft: DenialDraft, model: ReviewModel, submit: @escaping (String) throws -> Void,
         cancel: @escaping () -> Void) {
        self.draft = draft
        self.model = model
        self.submit = submit
        self.cancel = cancel
        _editor = State(initialValue: DenialReasonEditor(draft.suggestedReason))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Deny \(draft.request.binding.id) request?")
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            CommandSummary(request: draft.request)
            Text(draft.id.uuidString.lowercased())
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            Text("The command won’t run. The caller can read the reason, if you add one.")
                .foregroundStyle(.secondary)
            TextField("Optional reason", text: Binding(get: { editor.reason }, set: { editor.edit($0) }), axis: .vertical)
                .lineLimit(3 ... 7)
                .textFieldStyle(.roundedBorder)
                .focused($editingReason)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if editor.reason.utf8.count > StagefrightLimits.reasonBytes {
                Text("Keep the reason under 4 KiB.").font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Deny Request", role: .destructive) {
                    do { try submit(editor.reason) }
                    catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(editor.reason.utf8.count > StagefrightLimits.reasonBytes || editor.reason.utf8.contains(0))
            }
        }
        .padding(23)
        .frame(width: 470)
        .onAppear {
            editingReason = true
        }
        .onChange(of: model.selected.flatMap(model.denialSuggestion), initial: true) { _, suggestion in
            editor.updateSuggestion(suggestion)
        }
    }
}

private struct CommandSummary: View {
    let request: RequestSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: ReviewText.command(executable: request.startedAs ?? request.executable.path, arguments: request.arguments))
                .font(.callout.monospaced().weight(.medium))
                .lineLimit(2)
            Label {
                Text(verbatim: ReviewText.literal(request.effectiveDirectory ?? request.directory))
                    .truncationMode(.middle)
                    .lineLimit(1)
            } icon: { Image(systemName: "folder") }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

private struct ResultSheet: View {
    let record: RequestRecord
    let model: ReviewModel
    let viewRule: (UUID) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(record.state.displayName, systemImage: record.state.symbol).font(.title2.weight(.semibold))
            CommandSummary(request: record.request)
            Text(record.id.uuidString.lowercased()).font(.caption.monospaced()).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let id = record.approvalRuleID {
                        Label(record.approvalLabel, systemImage: "checkmark.shield").font(.headline)
                        if let rule = model.rules.first(where: { $0.id == id }) {
                            ApprovalRuleSummary(rule: rule)
                            Button("View rule") { viewRule(id) }
                        } else {
                            Text(model.rulesError ?? "The original rule is no longer available.")
                            Text(id.uuidString).font(.caption.monospaced())
                        }
                    }
                    if record.approvalRuleID != nil, let score = record.automaticScore.assessment {
                        Text("Automatic assessment · \(score.risk.rawValue) risk · \(score.recommendation.rawValue)")
                    }
                    switch record.completion {
                    case .execution(let result):
                        Text(result.termination.reviewDescription).font(.headline)
                        if record.request.interactive {
                            Text("Terminal input and output are kept in the terminal session.")
                                .foregroundStyle(.secondary)
                        } else {
                            output("Standard output", value: result.stdout, truncated: result.stdoutTruncated)
                            output("Standard error", value: result.stderr, truncated: result.stderrTruncated)
                        }
                    case .denied(let reason):
                        Text(reason.map(ReviewText.narrative) ?? "No denial reason was provided.")
                    case .outcomeUnknown:
                        Text("Stagefright could not confirm the command’s outcome. Check the target before submitting again.")
                    case nil:
                        Text("No result was recorded.")
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520, height: 380)
    }

    private func output(_ label: String, value: String, truncated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(truncated ? label + " (truncated)" : label).font(.caption.weight(.semibold))
            Text(verbatim: value.isEmpty ? "Empty" : ReviewText.narrative(value))
                .font(.callout.monospaced())
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension ExecutionTermination {
    var reviewDescription: String {
        switch self {
        case .exited(let status): "Exit code \(status)"
        case .signaled(let signal): "Terminated by signal \(signal)"
        case .timedOut: "Execution timed out"
        case .notStarted(let message): "Execution did not start. " + ReviewText.narrative(message)
        }
    }
}

private extension RequestState {
    var displayName: String {
        switch self {
        case .pending: "Pending"
        case .approved: "Approved"
        case .running: "Running"
        case .succeeded: "Completed"
        case .failed: "Failed"
        case .denied: "Denied"
        case .outcomeUnknown: "Outcome unknown"
        }
    }

    var symbol: String {
        switch self {
        case .pending: "clock"
        case .approved: "checkmark.circle"
        case .running: "play.circle"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle"
        case .denied: "xmark.circle"
        case .outcomeUnknown: "questionmark.circle"
        }
    }
}

private extension RequestRecord {
    var approvalLabel: String {
        if let mode = request.grantMode { return "Granted · " + mode.label }
        return request.grantHandleDigest == nil ? "Auto-approved" : "Approved by grant"
    }
}
