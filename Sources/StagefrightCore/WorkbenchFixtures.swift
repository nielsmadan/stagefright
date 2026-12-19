#if STAGEFRIGHT_WORKBENCH
import Foundation

package enum WorkbenchFixtures {
    private static let gh = binding("gh-work", "gh", "GH_TOKEN", "Manage issues and pull requests in the example project.")
    private static let cf = binding("cf-staging", "cf", "CLOUDFLARE_API_TOKEN", "Manage staging DNS records.")
    package static var bindings: [ConfiguredBinding] { [cf, gh] }

    private static func binding(_ id: String, _ command: String, _ variable: String, _ description: String) -> ConfiguredBinding {
        let definition = BindingDefinition(
            id: id, executable: "/opt/tools/" + command, executableSHA256: String(repeating: "a1", count: 32),
            credential: CredentialBinding(keychainAccount: "fixture", environmentVariable: variable)
        )
        return ConfiguredBinding(version: BindingVersion(definition: definition, revision: 1), description: description)
    }

    package static var rules: [ApprovalRule] {
        var request = requests(long: false, assessing: false, denial: false)[1].request
        request.approvalSession = ApprovalSession(threadID: request.id, key: String(repeating: "a", count: 64))
        return [
            try! ApprovalRule(request: request, regex: nil, thisSession: false),
            try! ApprovalRule(request: request, regex: "cf --(version|help)", thisSession: true),
        ]
    }

    package static var result: RequestRecord {
        let example = requests(long: false, assessing: false, denial: false)[0]
        return RequestRecord(request: example.request, state: .failed,
                             completion: .execution(.init(termination: .exited(status: 1), stderr: "Issue 42 is already closed.")),
                             score: example.score, automaticScore: example.automaticScore)
    }

    package static var interactiveResult: RequestRecord {
        let example = requests(long: false, assessing: false, denial: false, interactive: true)[0]
        return RequestRecord(request: example.request, state: .succeeded,
                             completion: .execution(.init(termination: .exited(status: 0), outputCaptured: false)),
                             score: example.score, automaticScore: example.automaticScore)
    }

    package static func requests(long: Bool, assessing: Bool, denial: Bool, grantMode: GrantMode? = nil,
                                 interactive: Bool = false) -> [RequestRecord] {
        let reason = interactive ? "Set the deployment secret. The reviewer will enter its value in the terminal."
            : "The change has been verified on staging. Close the tracking issue with a summary."
        let assessment = RequestScore(risk: .medium, recommendation: .review,
                                      rationale: interactive ? "Confirm the repository and secret name." :
                                          "Confirm the issue number before closing it.")
        let inactive = ScoreState(revision: 0, completion: nil, model: nil, denialSuggestion: nil)
        let score = ScoreState(
            revision: 1,
            completion: assessing ? nil : .scored(assessment),
            model: "fixture-model",
            denialSuggestion: nil
        )
        let suggestion = "Confirm which project owns the issue before closing it."
        let secondOpinion = ScoreState(revision: 1, completion: .scored(.init(
            risk: .high,
            recommendation: .deny,
            rationale: suggestion,
            denialReason: suggestion
        )), model: "fixture-model", denialSuggestion: suggestion)
        let args = interactive ? ["secret", "set", "DEPLOY_TOKEN", "--repo", "example/project"]
            : ["issue", "close", "42", "--comment", "Verified on staging."]
        let examples: [(String, ConfiguredBinding, [String], String)] = [
            (
                "00000000-0000-4000-8000-000000000001",
                gh,
                long ? ["issue", "edit", "42"] + (1 ... 24).flatMap { ["--add-label", "component-\($0)"] } : args,
                reason
            ),
            ("00000000-0000-4000-8000-000000000002", cf, ["--version"], "Check the Cloudflare CLI version on the staging machine."),
        ]
        return examples.map { id, binding, arguments, reason in
            let snapshot = RequestSnapshot(
                id: UUID(uuidString: id)!, binding: binding.version, executable: binding.version.definition.primaryExecutable,
                origin: .primary, startedAs: nil, arguments: arguments,
                directory: "/workspace/example", effectiveDirectory: "/workspace/example", reason: reason,
                codexThreadID: nil, workingDirectoryIdentity: .init(device: 1, inode: 42),
                submittedAt: Date(timeIntervalSince1970: 1_700_000_000),
                grantMode: grantMode, interactive: interactive && binding.id == gh.id
            )
            return RequestRecord(
                request: snapshot,
                state: .pending,
                completion: nil,
                score: denial ? secondOpinion : inactive,
                automaticScore: binding.id == gh.id ? score : inactive
            )
        }
    }
}
#endif
