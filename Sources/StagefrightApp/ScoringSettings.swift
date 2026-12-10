import Camlock
import SwiftUI

struct ScoringSettings: View {
    let controller: ScoringController
    @State private var draft = ScoringOptions()
    @State private var key = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review with OpenRouter")
                .font(.title3.weight(.semibold))
            Text("When enabled, assessments send the executable, arguments, working directory and caller’s reason to OpenRouter. Binding tokens are not included.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Automatic decision model", text: $draft.automaticModel, prompt: Text("Decision-capable model ID"))
                TextField("Second opinion model", text: $draft.secondOpinionModel, prompt: Text("Structured-output model ID"))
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
                }
            }
            Text("Leave either model blank to turn that assessment off.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = error ?? (draft.source == .appKey ? controller.credentialError : nil) ?? controller.error {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if draft.source == .environment {
                Text(controller.hasEnvironmentKey ? "The environment key is available." : "Launch Stagefright with OPENROUTER_API_KEY set.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if controller.isAccessingKeychain {
                Text("Accessing the OpenRouter Keychain entry…").font(.caption).foregroundStyle(.secondary)
            } else if controller.hasStoredKey {
                Text("An OpenRouter key is saved in Keychain.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            HStack {
                Spacer()
                Button("Save Settings") {
                    perform {
                        try controller.update(draft)
                        draft = controller.options
                    }
                }
                .disabled(draft == controller.options)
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
