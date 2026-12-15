import AppKit
import StagefrightBroker
import StagefrightCore
import SwiftUI

enum SettingsTab: Hashable { case bindings, rules, notifications, shortcuts, agents, scoring }

struct StagefrightSettings: View {
    let delegate: StagefrightDelegate

    var body: some View {
        @Bindable var model = delegate.model
        TabView(selection: $model.settingsTab) {
            BindingSettings(model: delegate.model)
                .tabItem { Label("Bindings", systemImage: "key") }.tag(SettingsTab.bindings)
            ApprovalRulesSettings(model: delegate.model)
                .tabItem { Label("Rules", systemImage: "checkmark.shield") }.tag(SettingsTab.rules)
            if let notifications = delegate.notifications {
                RequestNotificationSettings(notifications: notifications)
                    .tabItem { Label("Notifications", systemImage: "bell") }.tag(SettingsTab.notifications)
            }
            ShortcutSettings(shortcuts: delegate.shortcuts)
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }.tag(SettingsTab.shortcuts)
            if let runtime = delegate.model.runtime {
                AgentSettings(runtime: runtime)
                    .tabItem { Label("Agents", systemImage: "person.badge.key") }.tag(SettingsTab.agents)
            }
            if let scoring = delegate.model.scoring {
                ScoringSettings(controller: scoring)
                    .tabItem { Label("Scoring", systemImage: "sparkles") }.tag(SettingsTab.scoring)
            }
        }
        .scenePadding()
        .frame(width: 620, height: 395)
    }
}

struct BindingSettings: View {
    let model: ReviewModel
    @State private var selectedID: String?
    @State private var editor: BindingEditor.Mode?
    @State private var removal: ConfiguredBinding?
    @State private var working = false
    @State private var error: String?

    private var selected: ConfiguredBinding? { model.bindings.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Credential bindings")
                .font(.title3.weight(.semibold))
            Text("A binding identifies one executable and the token it receives when a request is approved.")
                .foregroundStyle(.secondary)
            List(selection: $selectedID) {
                ForEach(model.bindings) { binding in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(binding.id).font(.system(.body, design: .monospaced, weight: .semibold))
                            Text(binding.version.definition.credential.environmentVariable)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if binding.description.isEmpty {
                            Text("No description for agents").foregroundStyle(.secondary)
                        } else {
                            Text(binding.description).lineLimit(2)
                        }
                        Text(ReviewText.literal(binding.version.definition.executable))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !binding.version.definition.attachedExecutables.isEmpty {
                            Text("Also runs " + binding.version.definition.attachedExecutables.map(\.name).joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(binding.id)
                }
            }
            .overlay {
                if model.bindings.isEmpty {
                    Text(model.startupError ?? model.settingsError ?? "No bindings yet")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .border(.quaternary)

            HStack(spacing: 7) {
                Button {
                    editor = .new
                } label: { Label("Add Binding", systemImage: "plus") }
                    .disabled(model.runtime == nil || working)

                Button {
                    removal = selected
                } label: { Label("Remove Binding", systemImage: "minus") }
                    .labelStyle(.iconOnly)
                    .help("Remove selected binding")
                    .disabled(selected == nil || working)

                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Edit…") {
                    if let selected { editor = .edit(selected) }
                }
                .disabled(selected == nil || working)
            }
            if let error = error ?? model.settingsError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .sheet(item: $editor) { mode in
            if let runtime = model.runtime {
                BindingEditor(mode: mode, runtime: runtime, didSave: { result in
                    model.refreshBindings()
                    selectedID = result.id
                    error = nil
                    editor = nil
                }, cancel: {
                    model.refreshBindings()
                    editor = nil
                })
            }
        }
        .alert("Remove binding?", isPresented: Binding(
            get: { removal != nil },
            set: { if !$0 { removal = nil } }
        ), presenting: removal) { binding in
            Button("Remove", role: .destructive) { remove(binding.id) }
            Button("Cancel", role: .cancel) {}
        } message: { binding in
            Text("Pending requests for \(binding.id) can no longer run. The binding’s token will be removed from Keychain.")
        }
    }

    private func remove(_ id: String) {
        guard let broker = model.runtime?.broker else { return }
        working = true
        error = nil
        Task {
            defer {
                working = false
                model.refreshBindings()
            }
            do {
                _ = try await Task.detached(priority: .userInitiated) { try broker.removeBinding(id) }.value
                if selectedID == id { selectedID = nil }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct BindingEditor: View {
    enum Mode: Identifiable {
        case new
        case edit(ConfiguredBinding)

        var id: String {
            switch self {
            case .new: "new"
            case .edit(let binding): "edit-\(binding.id)"
            }
        }
    }

    private enum Template: String, CaseIterable, Identifiable {
        case custom, gh, cf

        var id: Self { self }
        var preset: BindingPreset? { BindingPreset(rawValue: rawValue) }

        var name: String {
            switch self {
            case .custom: "Custom"
            case .gh: "GitHub CLI (gh)"
            case .cf: "Cloudflare CLI (cf)"
            }
        }
    }

    let mode: Mode
    let runtime: StagefrightRuntime
    let didSave: (BindingVersion) -> Void
    let cancel: () -> Void
    @State private var template: Template = .custom
    @State private var name: String
    @State private var executable: String
    @State private var agentDescription: String
    @State private var variable: String
    @State private var attached: [String]
    @State private var token = ""
    @State private var error: String?
    @State private var saving = false

    private var isNew: Bool { if case .new = mode { true } else { false } }

    private var trimmedDescription: String { agentDescription.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var allowsEmptyDescription: Bool {
        if case .edit(let original) = mode { return original.description.isEmpty }
        return false
    }

    private var canSave: Bool {
        !saving && !name.isEmpty && !executable.isEmpty && !variable.isEmpty
            && (!isNew || !token.isEmpty) && (allowsEmptyDescription || !trimmedDescription.isEmpty)
    }

    init(mode: Mode, runtime: StagefrightRuntime, didSave: @escaping (BindingVersion) -> Void, cancel: @escaping () -> Void) {
        self.mode = mode
        self.runtime = runtime
        self.didSave = didSave
        self.cancel = cancel
        let binding: BindingDefinition?
        if case .edit(let configured) = mode {
            binding = configured.version.definition
            _agentDescription = State(initialValue: configured.description)
        } else {
            binding = nil
            _agentDescription = State(initialValue: "")
        }
        _name = State(initialValue: binding?.id ?? "")
        _executable = State(initialValue: binding?.executable ?? "")
        _variable = State(initialValue: binding?.credential.environmentVariable ?? "")
        _attached = State(initialValue: binding?.attachedExecutables.map(\.path) ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Add credential binding" : "Edit \(name)")
                .font(.title3.weight(.semibold))
            Form {
                if isNew {
                    Picker("Preset", selection: $template) {
                        ForEach(Template.allCases) { Text($0.name).tag($0) }
                    }
                    .onChange(of: template) { _, selected in
                        guard let preset = selected.preset else { return }
                        name = preset.rawValue
                        variable = preset.environmentVariable
                        executable = ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/"]
                            .map { $0 + preset.rawValue }
                            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? ""
                    }
                }
                TextField("Binding ID", text: $name, prompt: Text("e.g. gh or deploy"))
                    .disabled(!isNew)
                TextField("Description visible to agents", text: $agentDescription,
                          prompt: Text(isNew ? "Required, e.g. can manage issues in work repositories" : "What can this credential do?"),
                          axis: .vertical)
                    .lineLimit(2 ... 4)
                LabeledContent("Executable") {
                    TextField("Absolute path", text: $executable, prompt: Text("/path/to/executable"))
                        .labelsHidden()
                    Button("Choose…", action: chooseExecutable)
                }
                LabeledContent("Attached commands") {
                    AttachedCommandsField(paths: $attached, executable: executable)
                }
                TextField("Credential variable", text: $variable, prompt: Text("e.g. GH_TOKEN"))
                SecureField(isNew ? "Token" : "Replacement token", text: $token,
                            prompt: Text(isNew ? "Required" : "Leave blank to keep the current token"))
                    .privacySensitive()
            }
            .disabled(saving)

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .interactiveDismissDisabled(saving)
        .padding(22)
        .frame(width: 560)
    }

    private func chooseExecutable() {
        if let path = chooseExecutablePath(near: executable) { executable = path }
    }

    private func save() {
        let (runtime, name, executable, variable, token, isNew) = (runtime, name, executable, variable, token, isNew)
        let attached = attached
        let description = trimmedDescription
        let original: ConfiguredBinding? = if case .edit(let binding) = mode { binding } else { nil }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    if isNew, try runtime.store.binding(name) != nil { throw EditorError.alreadyExists }
                    return try runtime.broker.saveBinding(
                        id: name, executable: executable, environmentVariable: variable, token: token.isEmpty ? nil : token,
                        description: description.isEmpty ? nil : description, attachedExecutables: attached,
                        editing: original
                    )
                }.value
                self.token = ""
                didSave(result)
            } catch CredentialBrokerError.credentialCleanupFailed {
                self.token = ""
                self.error = CredentialBrokerError.credentialCleanupFailed.localizedDescription
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private enum EditorError: LocalizedError {
    case alreadyExists

    var errorDescription: String? { "This binding already exists. Edit it to make changes." }
}

private struct AttachedCommandsField: View {
    @Binding var paths: [String]
    let executable: String
    @State private var newPath = ""
    @State private var message: String?

    private var full: Bool { paths.count >= BindingDefinition.attachedExecutableLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(paths, id: \.self) { path in
                HStack(spacing: 6) {
                    Text(ReviewText.literal(path))
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button {
                        paths.removeAll { $0 == path }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Detach this command")
                }
            }
            HStack {
                TextField("Attached command", text: $newPath, prompt: Text("/path/to/other/executable"))
                    .labelsHidden()
                    .onSubmit { attach(newPath) }
                Button("Add") { attach(newPath) }
                    .disabled(newPath.isEmpty || full)
                Button("Choose…", action: choose)
                    .disabled(full)
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            Text("Other programs that may run with this token, such as tofu when it calls gh.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func choose() {
        if let path = chooseExecutablePath(near: paths.last ?? executable) { attach(path) }
    }

    private func attach(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !full else { return }
        message = attachmentError(trimmed, executable: executable, attached: paths)
        guard message == nil else { return }
        paths.append(trimmed)
        newPath = ""
    }
}

func attachmentError(_ path: String, executable: String, attached: [String]) -> String? {
    guard path.hasPrefix("/") else { return "Attach a command by its absolute path." }
    let name = URL(fileURLWithPath: path).lastPathComponent
    let taken = ([executable] + attached).filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0).lastPathComponent }
    return taken.contains(name) ? "Each command in a binding needs a different file name." : nil
}

private func chooseExecutablePath(near current: String) -> String? {
    let panel = NSOpenPanel()
    panel.title = "Choose an executable"
    panel.prompt = "Choose"
    panel.canChooseDirectories = false
    panel.resolvesAliases = true
    if current.hasPrefix("/") {
        panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
    }
    return panel.runModal() == .OK ? panel.url?.path : nil
}

struct ShortcutSettings: View {
    let shortcuts: ReviewShortcuts

    var body: some View {
        Form {
            Section("System-wide") {
                LabeledContent("Open Stagefright", value: shortcuts.open.displayStrings(for: .openReview).first ?? "Unassigned")
                if !shortcuts.isOpenRegistered {
                    Text("The open shortcut could not be registered. You can still open the inbox from the menu bar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("In the review window") {
                ForEach(ReviewAction.allCases, id: \.self) { action in
                    LabeledContent(String(localized: action.definition.displayName), value: shortcuts.hint(action))
                }
                LabeledContent("Confirm denial", value: "⇧⌘↩")
            }
        }
        .formStyle(.grouped)
    }
}
