import StagefrightCore
import SwiftUI
import UniformTypeIdentifiers

struct ApprovalRuleEditor: View {
    let model: ReviewModel
    let request: RequestSnapshot
    @State private var choosingKey = false
    @State private var confirmedKey = false
    @State private var regex = false
    @State private var pattern: String
    @State private var thisSession: Bool
    @State private var error: String?

    init(model: ReviewModel, request: RequestSnapshot) {
        self.model = model
        self.request = request
        _thisSession = State(initialValue: request.approvalSession != nil)
        _pattern = State(initialValue: NSRegularExpression.escapedPattern(for: ApprovalRule.command(request)))
    }

    var body: some View {
        let matches = !regex || (try? ApprovalRule.regexMatches(pattern, command: ApprovalRule.command(request))) == true
        VStack(alignment: .leading, spacing: 12) {
            Text("Create Auto-Approval Rule").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Matching future requests will run with this binding’s credential. The current request still needs your decision.")
                    LabeledContent("Binding", value: "\(request.binding.id) · revision \(request.binding.revision)")
                    LabeledContent("Executable", value: ReviewText.literal(request.executable.path))
                    if request.origin.isAgentChosen {
                        Label("The agent chose this executable. Each match gives it the binding’s credential.", systemImage: "exclamationmark.triangle")
                    }
                    LabeledContent("Directory", value: ReviewText.literal(request.effectiveDirectory ?? request.directory))
                    Picker("Allow requests from", selection: $thisSession) {
                        Text("Any session").tag(false)
                        Text("This session").tag(true).disabled(request.approvalSession == nil)
                    }
                    if thisSession, let session = request.approvalSession {
                        Text(session.threadID.uuidString).font(.caption.monospaced())
                        if confirmedKey {
                            Label("Session key verified", systemImage: "checkmark")
                        } else {
                            Button("Verify Session Key File…") { choosingKey = true }
                        }
                    } else if request.approvalSession == nil {
                        Text("For a session-specific rule, start the Codex MCP helper with --session-key-file.").font(.caption)
                    }
                    Picker("Command matching", selection: $regex) {
                        Text("Exact arguments").tag(false)
                        Text("Regular expression").tag(true)
                    }
                    Text("Reviewed command").font(.headline)
                    Text(verbatim: ApprovalRule.command(request)).font(.body.monospaced()).textSelection(.enabled)
                    if regex {
                        TextField("Full-command expression", text: $pattern, axis: .vertical)
                            .textFieldStyle(.roundedBorder).font(.body.monospaced())
                        Text("Spaces separate arguments. A space inside an argument appears as \\x20. A wildcard can span several arguments.").font(.caption)
                        Text(matches ? "Matches the reviewed command." : "Enter an expression that matches the entire command.")
                            .foregroundStyle(.secondary)
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Cancel", action: model.closeRule).keyboardShortcut(.cancelAction)
                Button("Create Rule") {
                    do { try model.saveRule(request, regex: regex ? pattern : nil, thisSession: thisSession) }
                    catch { self.error = error.localizedDescription }
                }.disabled(model.isPreview || !matches || (thisSession && !confirmedKey))
            }
        }
        .padding(22).frame(width: 560, height: 490)
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.data]) { selection in
            do {
                let url = try selection.get()
                confirmedKey = try request.approvalSession?.confirms(keyFile: url) == true
                error = confirmedKey ? nil : "The request used a different session key."
            } catch {
                confirmedKey = false
                self.error = error.localizedDescription
            }
        }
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
                                       description: Text("Create a rule while reviewing a pending request."))
            } else {
                List(model.rules) { rule in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(rule.bindingID + " · revision " + String(rule.revision)).bold()
                            if model.bindings.first(where: { $0.id == rule.bindingID })?.version.revision != rule.revision {
                                Text("Inactive · binding changed").foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Revoke", role: .destructive) {
                                do { try model.revokeRule(rule) }
                                catch { self.error = error.localizedDescription }
                            }.disabled(model.isPreview)
                        }
                        if case .regex = rule.match { Text("Regular expression").font(.caption) }
                        else { Text("Exact arguments").font(.caption) }
                        Text(verbatim: rule.pattern).font(.body.monospaced())
                        Text(verbatim: ReviewText.literal(rule.executable.path))
                        if let alias = rule.startedAs { Text("Starts as " + ReviewText.literal(alias)) }
                        Text(verbatim: ReviewText.literal(rule.directory))
                        Text(rule.session.map { "Session " + $0.threadID.uuidString } ?? "Any session")
                        Text("Rule " + rule.id.uuidString).font(.caption)
                    }.textSelection(.enabled).padding(.vertical, 4)
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }.onAppear { model.refreshRules() }
    }
}
