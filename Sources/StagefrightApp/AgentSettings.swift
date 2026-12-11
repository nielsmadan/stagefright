import Flyrail
import Foundation
import SwiftUI

struct AgentSettings: View {
    let runtime: StagefrightRuntime

    @State private var harness: AgentHarness = .codex
    @State private var destination: AgentDestination = .direct
    @State private var options: AgentRegistrationOptions?
    @State private var plan: AgentRegistrationPlan?
    @State private var message: String?
    @State private var error: String?
    @State private var inProgress = false

    private var registration: AgentRegistration? {
        guard let helper = AppResources.helperURL() else { return nil }
        let environment = ProcessInfo.processInfo.environment
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path
        return AgentRegistration(helper: helper, paths: runtime.paths, home: home, environment: environment)
    }

    var body: some View {
        Form {
            Section("Agent registration") {
                Picker("Agent", selection: $harness) {
                    ForEach(AgentHarness.allCases) { Text($0.title).tag($0) }
                }
                .disabled(inProgress)

                Picker("Destination", selection: $destination) {
                    Text("Direct user configuration").tag(AgentDestination.direct)
                    ForEach(options?.sources ?? [], id: \.name) { source in
                        Text("Loadout · \(source.name)").tag(AgentDestination.loadout(source.name))
                    }
                    if case .loadout(let name) = options?.status?.destination,
                       !(options?.sources.contains { $0.name == name } ?? false) {
                        Text("Loadout · \(name) (recorded)").tag(AgentDestination.loadout(name))
                    }
                }
                .disabled(inProgress || options?.status != nil)
                LabeledContent("Status", value: statusText)
                if let problem = options?.status?.problem ?? options?.loadoutProblem {
                    Text(problem).font(.caption).foregroundStyle(.secondary)
                }
                if options?.status?.destination.isLoadout == true {
                    Text("After a source change, run loadout sync and restart the agent.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section {
                HStack {
                    Button("Refresh", action: refresh)
                    Spacer()
                    if inProgress { ProgressView().controlSize(.small) }
                    if options?.status?.canRecover == true {
                        Button("Recover", action: recover)
                    }
                    if options?.status != nil {
                        Button("Preview Removal…", action: previewRemoval)
                    }
                    Button(options?.status == nil ? "Preview Install…" : "Preview Update…") { previewInstall() }
                        .disabled(!canInstall)
                }
                .disabled(inProgress || registration == nil)
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                } else if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onChange(of: harness) { _, _ in
            destination = .direct
            options = nil
            message = nil
            refresh()
        }
        .sheet(item: $plan) { preview in
            RegistrationPreview(
                plan: preview,
                cancel: { plan = nil },
                reviewShared: {
                    plan = nil
                    previewInstall(acceptSharedScope: true)
                },
                apply: {
                    plan = nil
                    apply(preview)
                }
            )
        }
    }

    private var canInstall: Bool {
        guard let options, options.status?.canRecover != true else { return false }
        if case .loadout(let source) = destination {
            return options.sources.contains { $0.name == source }
        }
        return true
    }

    private var statusText: String {
        guard registration != nil else { return "Open the packaged app to configure an agent" }
        guard let options else { return "Not yet inspected" }
        guard let status = options.status else { return "Not registered by Stagefright" }
        if status.canRecover { return "Recovery needed" }
        if status.isCurrent { return status.destination.isLoadout ? "Installed in Loadout source" : "Managed registration is current" }
        return "Registration needs attention"
    }

    private func refresh() {
        guard let registration else { return }
        let selected = harness
        perform({ try registration.options(for: selected) }) { fresh in
            options = fresh
            if let installed = fresh.status?.destination {
                destination = installed
            } else if case .loadout(let source) = destination,
                      !fresh.sources.contains(where: { $0.name == source }) {
                destination = .direct
            }
        }
    }

    private func previewInstall(acceptSharedScope: Bool = false) {
        guard let registration else { return }
        let (selected, target) = (harness, destination)
        perform({
            try registration.previewInstall(target, harness: selected, acceptSharedScope: acceptSharedScope)
        }) { plan = $0 }
    }

    private func previewRemoval() {
        guard let registration else { return }
        let selected = harness
        perform({ try registration.previewRemoval(for: selected) }) { plan = $0 }
    }

    private func apply(_ plan: AgentRegistrationPlan) {
        guard let registration else { return }
        perform({ try registration.apply(plan) }, finish: { message = $0 }, refreshAfter: true)
    }

    private func recover() {
        guard let registration else { return }
        let selected = harness
        perform({ try registration.recover(selected) }, finish: { message = $0 }, refreshAfter: true)
    }

    private func perform<Value: Sendable>(
        _ operation: @escaping @Sendable () throws -> Value,
        finish: @escaping (Value) -> Void,
        refreshAfter: Bool = false
    ) {
        inProgress = true
        error = nil
        Task {
            do {
                finish(try await Task.detached(priority: .userInitiated, operation: operation).value)
            } catch {
                self.error = error.localizedDescription
            }
            inProgress = false
            if refreshAfter {
                let lastError = error
                refresh()
                error = lastError
            }
        }
    }
}

private extension AgentDestination {
    var isLoadout: Bool {
        if case .loadout = self { return true }
        return false
    }
}

private struct RegistrationPreview: View {
    let plan: AgentRegistrationPlan
    let cancel: () -> Void
    let reviewShared: () -> Void
    let apply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.title)
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let entry = plan.serverEntry {
                        LabeledContent("MCP server", value: entry.name)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Helper and arguments").font(.caption.weight(.semibold))
                            ForEach(entry.argv.indices, id: \.self) { index in
                                Text(verbatim: ReviewText.literal(entry.argv[index]))
                                    .font(.callout.monospaced()).textSelection(.enabled)
                            }
                        }
                        Divider()
                    }
                    if let removalScope = plan.removalScope { Text(removalScope) }
                    if let scope = plan.scopeNotice { Text(scope) }
                    if let error = plan.summary.error {
                        Text(error.message).foregroundStyle(.red)
                        if let path = error.path { Text(path.displayString).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                    ForEach(plan.summary.changes, id: \.destination) { change in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(change.action.rawValue.capitalized).fontWeight(.medium)
                            Text(change.destination.displayString).font(.caption.monospaced()).textSelection(.enabled)
                            if let error = change.error { Text(error.message).foregroundStyle(.red) }
                        }
                    }
                    ForEach(plan.impact, id: \.self) { impact in
                        let agents = impact.harnesses.map(\.rawValue).joined(separator: ", ")
                        Text("\(impact.category) applies to \(agents).")
                    }
                    ForEach(plan.summary.notices, id: \.self) { notice in
                        Text(notice.message).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 230)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                if plan.sharedScope {
                    Button("Review Shared Source…", action: reviewShared)
                } else {
                    Button(plan.removing ? "Remove" : "Apply", action: apply)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!plan.summary.applicable)
                }
            }
        }
        .padding(22)
        .frame(width: 540)
    }
}
