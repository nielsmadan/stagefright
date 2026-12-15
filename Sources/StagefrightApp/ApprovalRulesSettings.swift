import StagefrightCore
import SwiftUI
import UniformTypeIdentifiers

enum RuleScope: Hashable {
    case any, session
}

struct RuleEditorDraft {
    var scope: RuleScope?
    var verifiedKey = false
    var regex = false
    var pattern: String
    var example = ""
    let command: String

    init(command: String, hasSession: Bool) {
        self.command = command
        self.pattern = NSRegularExpression.escapedPattern(for: command)
        self.scope = hasSession ? .session : nil
    }

    enum Match: Equatable {
        case matches, misses, invalid(String)
    }

    func test(_ command: String) -> Match {
        do { return try ApprovalRule.regexMatches(pattern, command: command) ? .matches : .misses }
        catch let error as RequestStoreError { return .invalid(error.localizedDescription) }
        catch { return .invalid("Invalid regular expression.") }
    }

    func exampleCommand(executable: String) -> String? {
        guard let arguments = try? JSONDecoder().decode([String].self, from: Data(example.utf8)) else { return nil }
        return ApprovalRule.command(name: executable, arguments: arguments)
    }

    func canSave(_ reviewedMatch: Match) -> Bool {
        scope != nil && (scope != .session || verifiedKey) && (!regex || reviewedMatch == .matches)
    }
}

struct ApprovalRuleEditor: View {
    let model: ReviewModel
    let request: RequestSnapshot
    @State private var draft: RuleEditorDraft
    @State private var choosingKey = false
    @State private var showingSetup = false
    @State private var error: String?

    init(model: ReviewModel, request: RequestSnapshot) {
        self.model = model
        self.request = request
        _draft = State(initialValue: RuleEditorDraft(command: ApprovalRule.command(request), hasSession: request.approvalSession != nil))
    }

    var body: some View {
        let reviewedMatch = draft.regex ? draft.test(draft.command) : .matches
        VStack(alignment: .leading, spacing: 12) {
            Text("Auto-approve similar requests").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: draft.command).font(.body.monospaced()).textSelection(.enabled)
                    Picker("Who can run it?", selection: $draft.scope) {
                        if request.approvalSession == nil { Text("Choose a scope").tag(nil as RuleScope?) }
                        Text("This session").tag(RuleScope.session as RuleScope?).disabled(request.approvalSession == nil)
                        Text("Any session").tag(RuleScope.any as RuleScope?)
                    }
                    if draft.scope == .session, let session = request.approvalSession {
                        Text(session.threadID.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                        if draft.verifiedKey {
                            Label("Session key verified", systemImage: "checkmark")
                        } else {
                            Button("Verify Session Key File…") { choosingKey = true }
                        }
                    } else {
                        if draft.scope == .any {
                            Text("Every local CLI and MCP caller can run matching commands with this credential.")
                        }
                        if request.approvalSession == nil {
                            HStack {
                                Text("This request has no verified session key.").foregroundStyle(.secondary)
                                Button("Set up this session…") { showingSetup = true }
                            }.font(.callout)
                        }
                    }

                    Picker("Command matching", selection: $draft.regex) {
                        Text("Exact arguments").tag(false)
                        Text("Regular expression").tag(true)
                    }
                    if draft.regex {
                        TextField("Full-command expression", text: $draft.pattern, axis: .vertical)
                            .textFieldStyle(.roundedBorder).font(.body.monospaced())
                        switch reviewedMatch {
                        case .matches: Label("Matches the reviewed command.", systemImage: "checkmark")
                        case .misses: Text("Doesn’t match the reviewed command.").foregroundStyle(.secondary)
                        case .invalid(let message): Text(message).foregroundStyle(.red)
                        }
                        Text(
                            "Spaces separate arguments. A space inside an argument appears as \\x20. A wildcard can span several arguments."
                        )
                        .font(.caption)
                        Text("Test other arguments (optional)").font(.callout)
                        Text("Enter a JSON array with one string per argument. Use [] for no arguments.").font(.caption)
                        TextField("Example arguments", text: $draft.example, prompt: Text(#"["--version"]"#))
                            .textFieldStyle(.roundedBorder).font(.body.monospaced())
                        if !draft.example.isEmpty {
                            if let command = draft.exampleCommand(executable: request.startedAs ?? request.executable.name) {
                                Text(verbatim: command).font(.caption.monospaced()).textSelection(.enabled)
                                if case .invalid = reviewedMatch {
                                    Text("Correct the expression to test this example.").font(.caption)
                                } else {
                                    Text(draft.test(command) == .matches ? "Example matches." : "Example doesn’t match.")
                                        .font(.callout)
                                }
                            } else {
                                Text("Enter a valid JSON array of strings to test this example.").font(.callout)
                            }
                        }
                    }
                    Divider()
                    LabeledContent("Binding", value: "\(request.binding.id) · revision \(request.binding.revision)")
                    LabeledContent("Executable", value: ReviewText.literal(request.executable.path))
                    if request.origin.isAgentChosen {
                        Label(
                            "The agent chose this executable. Each match gives it the binding’s credential.",
                            systemImage: "exclamationmark.triangle"
                        )
                    }
                    LabeledContent("Directory", value: ReviewText.literal(request.effectiveDirectory ?? request.directory))
                    if let error { Text(error).foregroundStyle(.red) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("The rule applies to future requests. This request still needs your decision.").font(.callout)
            HStack {
                Spacer()
                Button("Cancel", action: model.closeRule).keyboardShortcut(.cancelAction)
                Button("Create Rule") {
                    do { try model.saveRule(request, regex: draft.regex ? draft.pattern : nil, thisSession: draft.scope == .session) }
                    catch { self.error = error.localizedDescription }
                }.disabled(model.isPreview || !draft.canSave(reviewedMatch))
            }
        }
        .padding(22).frame(width: 560, height: 490)
        .sheet(isPresented: $showingSetup) { SessionSetupHelp() }
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.data]) { selection in
            do {
                let url = try selection.get()
                draft.verifiedKey = try request.approvalSession?.confirms(keyFile: url) == true
                error = draft.verifiedKey ? nil : "The request used a different session key."
            } catch {
                draft.verifiedKey = false
                self.error = error.localizedDescription
            }
        }
    }
}

private struct SessionSetupHelp: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair a Codex session").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(
                        "Choose an existing directory on the MCP host that the agent’s shell and other callers cannot read. Owner-only permissions still allow unrestricted processes running as your login user to read the key. If the host can isolate the directory, substitute its path below and run this in your own terminal."
                    )
                    Text(verbatim: """
                        key_dir='/absolute/path/to/your/private/directory'
                        key_file="$(mktemp "$key_dir/session.XXXXXXXX")" &&
                          /usr/bin/openssl rand -hex 32 > "$key_file"
                        """).font(.callout.monospaced())
                    Text(
                        "With Stagefright registered in Codex, resume the thread using that file. Replace THREAD_ID with the UUID of your thread."
                    )
                    Text(verbatim: #"""
                        mcp_args="mcp_servers.stagefright.args=[\"mcp\",\"--session-key-file\",\"$key_file\"]"
                        codex -c "$mcp_args" resume THREAD_ID
                        """#).font(.callout.monospaced())
                    Text(
                        "Submit a fresh request from the resumed thread. Choose This session, check its UUID, and select the same key file to verify it. Keep the file for future resumes."
                    )
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(22).frame(width: 520, height: 375)
    }
}

private extension ApprovalRule {
    var matchLabel: String {
        if case .regex = match { return "Regular expression" }
        return "Exact arguments"
    }
}

struct ApprovalRuleSummary: View {
    let rule: ApprovalRule
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: rule.pattern).font(.body.monospaced().weight(.semibold)).lineLimit(compact ? 2 : nil)
            if let grant = rule.temporary {
                if let expiry = grant.expiresAt {
                    Text((expiry <= Date() ? "Grant expired " : "Grant holder · expires ") + expiry.formatted(
                        date: .abbreviated,
                        time: .standard
                    ))
                } else {
                    Text("Grant holder · until success")
                }
                if let session = rule.session { Text("Session " + session.threadID.uuidString) }
            } else {
                Text(rule.session.map { "Session " + $0.threadID.uuidString } ?? "Any session")
            }
            Text(rule.matchLabel + " · " + rule.bindingID + " · " + ReviewText.literal(rule.directory))
                .font(.callout).foregroundStyle(.secondary)
        }.textSelection(.enabled)
    }
}

struct ApprovalRulesSettings: View {
    let model: ReviewModel
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Auto-approval rules").font(.title2.bold())
            if let message = model.rulesError {
                Text(message).foregroundStyle(.red)
                Button("Retry", action: model.refreshRules)
            } else if model.rules.isEmpty {
                ContentUnavailableView("No rules", systemImage: "checkmark.shield",
                                       description: Text("Choose Auto-approve similar requests in the footer of a pending request."))
            } else {
                Text("Create a rule from the footer of a pending request.").font(.callout).foregroundStyle(.secondary)
                ScrollViewReader { proxy in
                    List(model.rules) { rule in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                ApprovalRuleSummary(rule: rule, compact: model.expandedRuleID != rule.id)
                                if model.bindings.first(where: { $0.id == rule.bindingID })?.version.revision != rule.revision {
                                    Text("Inactive · binding changed").foregroundStyle(.secondary)
                                }
                                DisclosureGroup("Rule details", isExpanded: Binding(
                                    get: { model.expandedRuleID == rule.id },
                                    set: { model.expandedRuleID = $0 ? rule.id : nil }
                                )) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Binding revision \(rule.revision)")
                                        Text("Executable " + ReviewText.literal(rule.executable.path))
                                        if let alias = rule.startedAs { Text("Starts as " + ReviewText.literal(alias)) }
                                        Text("Rule " + rule.id.uuidString).font(.caption.monospaced())
                                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                }
                                .font(.callout)
                            }
                            Spacer(minLength: 8)
                            Button("Revoke", role: .destructive) {
                                do { try model.revokeRule(rule) }
                                catch { self.error = error.localizedDescription }
                            }.disabled(model.isPreview)
                        }.padding(.vertical, 4).id(rule.id)
                    }
                    .onChange(of: model.ruleRevealGeneration, initial: true) { _, _ in
                        if let id = model.expandedRuleID { proxy.scrollTo(id, anchor: .top) }
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }.onAppear { model.refreshRules() }
            .task(id: model.rules.compactMap { $0.temporary?.expiresAt }) {
                let dates = model.rules.compactMap { $0.temporary?.expiresAt }.sorted()
                for expiry in dates where expiry > Date() {
                    do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) }
                    catch { return }
                    model.refreshRules()
                }
            }
    }
}
