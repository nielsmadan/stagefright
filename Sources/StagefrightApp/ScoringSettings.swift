import Camlock
import StagefrightCore
import SwiftUI

struct ScoringSettings: View {
    let controller: ScoringController
    @State private var draft = ScoringOptions()
    @State private var key = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Review with OpenRouter")
                        .font(.title3.weight(.semibold))
                    Text(
                        "When enabled, assessments send the executable, arguments, working directory and caller’s reason to OpenRouter. Binding tokens are not included."
                    )
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    Form {
                        TextField("Automatic decision model", text: $draft.automaticModel, prompt: Text("Decision-capable model ID"))
                        readiness(.automatic)
                        TextField("Second opinion model", text: $draft.secondOpinionModel, prompt: Text("Structured-output model ID"))
                        readiness(.secondOpinion)
                        Picker("OpenRouter key", selection: $draft.source) {
                            Text("Stagefright Keychain").tag(CredentialSource.appKey)
                            Text("OPENROUTER_API_KEY").tag(CredentialSource.environment)
                        }
                        if draft.source == .appKey {
                            HStack {
                                SecureField(controller.hasStoredKey ? "Replacement key" : "API key", text: $key)
                                    .accessibilityLabel("OpenRouter API key")
                                Button(controller.hasStoredKey ? "Replace Key" : "Save Key") {
                                    let replacement = key
                                    changeKey { try await controller.saveKey(replacement) }
                                }
                                .disabled(key.isEmpty)
                                if controller.hasStoredKey {
                                    Button("Remove Key", role: .destructive) {
                                        changeKey { try await controller.removeKey() }
                                    }
                                }
                            }
                            .disabled(controller.isAccessingKeychain)
                        } else {
                            Text(controller.environmentKeyStatus)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .formStyle(.columns)
                    Text("Leave either model blank to turn that assessment off.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let error = error ?? (draft.source == .appKey ? controller.credentialError : nil) ?? controller
                        .settingsLoadError ?? controller.error {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Spacer()
                Button("Save Settings") {
                    perform {
                        try controller.update(draft)
                        draft = controller.options
                    }
                }
                .disabled(draft == controller.options && controller.settingsLoadError == nil)
            }
        }
        .padding(12)
        .onAppear {
            draft = controller.options
            if draft.source == .appKey { controller.loadKeyIfNeeded() }
        }
        .onChange(of: draft.source) { _, source in
            if source == .appKey { controller.loadKeyIfNeeded() }
        }
        .onDisappear { key = "" }
    }

    private func readiness(_ kind: ScoreKind) -> some View {
        let saved = controller.options
        let changed = draft.model(for: kind) != saved.model(for: kind) ||
            (draft.source != saved.source && (!draft.model(for: kind).isEmpty || !saved.model(for: kind).isEmpty))
        let status = controller.readiness(for: kind)
        return Text(changed ? "Unsaved changes · Saved setting: " + status : status)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel((kind == .automatic ? "Automatic model: " : "Second opinion model: ") +
                (changed ? "Unsaved changes. " : "") + status)
    }

    private func changeKey(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
                key = ""
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
