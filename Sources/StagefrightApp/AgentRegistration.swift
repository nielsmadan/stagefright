import Flyrail
import Foundation
import StagefrightCore

enum AgentHarness: String, CaseIterable, Codable, Identifiable, Sendable {
    case codex, claude

    var id: String { rawValue }
    var agent: Agent { self == .codex ? .codex : .claude }
    var title: String { self == .codex ? "Codex" : "Claude Code" }
    var configVariable: String { self == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR" }
}

enum AgentDestination: Hashable, Sendable {
    case direct
    case loadout(String)
}

struct AgentRegistrationStatus: Sendable {
    let destination: AgentDestination
    let isCurrent: Bool
    let canRecover: Bool
    let problem: String?
}

struct AgentRegistrationOptions: Sendable {
    let status: AgentRegistrationStatus?
    let sources: [LoadoutSource]
    let loadoutProblem: String?
}

struct AgentRegistrationPlan: Sendable, Identifiable {
    let id = UUID()
    let harness: AgentHarness
    let location: AgentRegistrationLocation
    let removing: Bool
    let payload: Payload
    let summary: PlanSummary
    let loadoutHarnesses: Set<Agent>

    enum Payload: Sendable {
        case direct(LifecyclePreview)
        case loadout(LoadoutPreview)

        var lifecycle: LifecyclePreview {
            switch self {
            case .direct(let preview): preview
            case .loadout(let preview): preview.lifecycle
            }
        }
    }

    struct ServerEntry: Equatable {
        let name: String
        let argv: [String]
    }

    var serverEntry: ServerEntry? {
        guard !removing, let bundle = payload.lifecycle.bundle else { return nil }
        for case .mcp(let server) in bundle.artifacts {
            guard case .stdio(let command) = server.transport else { continue }
            let argv = command.argv.compactMap { argument -> String? in
                guard case .text(let value) = argument else { return nil }
                return value
            }
            if argv.count == command.argv.count { return ServerEntry(name: server.name, argv: argv) }
        }
        return nil
    }

    var sharedScope: Bool {
        if case .loadout(let plan) = payload { return plan.diagnostic?.code == "shared-scope" }
        return false
    }

    var scopeNotice: String? {
        guard case .loadout(let plan) = payload else { return nil }
        return removing ? "Other profiles and projects using this source may also lose the registration." : plan.scopeNotice
    }

    var title: String {
        if case .loadout(let source) = location.destination {
            return removing
                ? "Remove Stagefright from Loadout source “\(source)”?"
                : "Register Stagefright in Loadout source “\(source)”?"
        }
        return removing ? "Remove Stagefright from \(harness.title)?" : "Register Stagefright for \(harness.title)?"
    }

    var removalScope: String? {
        guard removing, !loadoutHarnesses.isEmpty else { return nil }
        let names = loadoutHarnesses.map { AgentHarness(rawValue: $0.rawValue)?.title ?? $0.rawValue }.sorted()
        return "This removes the source registration for \(names.joined(separator: ", "))."
    }

    var impact: [LoadoutImpact] {
        if case .loadout(let plan) = payload { return plan.impact }
        return []
    }
}

enum AgentRegistrationLocation: Codable, Hashable, Sendable {
    case direct(home: String, configHome: String?)
    case loadout(root: String, profile: String, source: String, sourcePath: String)

    init(_ location: LoadoutLocation) {
        self = .loadout(
            root: location.root.displayString, profile: location.profile, source: location.sourceName,
            sourcePath: location.sourcePath.displayString
        )
    }

    var destination: AgentDestination {
        switch self {
        case .direct: .direct
        case .loadout(_, _, let source, _): .loadout(source)
        }
    }

    func loadoutLocation() throws -> LoadoutLocation {
        guard case .loadout(let root, let profile, let source, let path) = self else { throw AgentRegistrationError.notInstalled }
        return try LoadoutLocation(
            root: ResourcePath(root), profile: profile, sourceName: source, sourcePath: ResourcePath(path)
        )
    }

    func renderContext(for harness: AgentHarness) throws -> RenderContext {
        guard case .direct(let home, let configHome) = self else { throw AgentRegistrationError.notInstalled }
        let target = try Target.user(
            agent: harness.agent, home: ResourcePath(home),
            environment: configHome.map { [harness.configVariable: $0] } ?? [:]
        )
        let context = try RenderContext(target: target, platform: .macOS)
        guard harness == .claude, let configHome else { return context }
        let directory = if configHome == "~" {
            home
        } else if configHome.hasPrefix("~/") {
            home + String(configHome.dropFirst())
        } else {
            configHome
        }
        return try context.mcpPath(ResourcePath(directory + "/.claude.json"))
    }
}

private struct RegistrationIndex: Codable, Equatable {
    var direct: [AgentHarness: AgentRegistrationLocation] = [:]
    var loadout: [AgentRegistrationLocation: Set<String>] = [:]

    func location(for harness: AgentHarness) -> AgentRegistrationLocation? {
        direct[harness] ?? loadout.first { $0.value.contains(harness.rawValue) }?.key
    }
}

struct AgentRegistration: Sendable {
    private static let bundleID = "stagefright"
    let helper: URL
    let paths: StagefrightPaths
    let home: String
    let environment: [String: String]

    func options(for harness: AgentHarness) throws -> AgentRegistrationOptions {
        let current = try readIndex().location(for: harness)
        let found = Result { try discovery() }
        let available = try? found.get()
        let status = try current.map { try inspect($0, harness: harness, discovery: available) }
        switch found {
        case .success(.absent):
            return AgentRegistrationOptions(status: status, sources: [], loadoutProblem: nil)
        case .success(.invalid(_, let diagnostic)):
            return AgentRegistrationOptions(status: status, sources: [], loadoutProblem: diagnostic.message)
        case .success(.available(let setup)):
            let bundle = try makeBundle(codex: mcpHarnesses(in: setup).contains(.codex), loadout: true)
            let sources = setup.eligibleSources(bundle: bundle, harnesses: [harness.agent])
            return AgentRegistrationOptions(status: status, sources: sources, loadoutProblem: nil)
        case .failure(let error):
            return AgentRegistrationOptions(status: status, sources: [],
                                            loadoutProblem: (error as? FlyrailValueError)?.message ?? error.localizedDescription)
        }
    }

    func previewInstall(
        _ destination: AgentDestination, harness: AgentHarness, acceptSharedScope: Bool = false
    ) throws -> AgentRegistrationPlan {
        let store = try makeStore()
        let index = try readIndex()
        let existing = index.location(for: harness)
        let target: AgentRegistrationLocation
        let prepared: AgentRegistrationPlan.Payload
        let affected: Set<Agent>
        switch destination {
        case .direct:
            guard existing == nil || existing?.destination == .direct else { throw AgentRegistrationError.differentDestination }
            target = existing ?? .direct(
                home: home, configHome: environment[harness.configVariable].flatMap { $0.isEmpty ? nil : $0 }
            )
            let context = try target.renderContext(for: harness)
            let bundle = try makeBundle(codex: harness == .codex, loadout: false)
            let rendered = try render(bundle, for: context)
            guard !rendered.artifacts.isEmpty else {
                throw AgentRegistrationError.flyrail(
                    rendered.notices.first?.message ?? "Flyrail cannot render this agent configuration."
                )
            }
            prepared = .direct(try preview(
                bundle: bundle, rendered: rendered, target: context.installation(store: store)
            ))
            affected = []
        case .loadout(let source):
            guard case .available(let setup) = try discovery() else { throw AgentRegistrationError.loadoutUnavailable }
            let selected = try setup.select(source: source, harnesses: [harness.agent], acceptSharedScope: acceptSharedScope)
            target = AgentRegistrationLocation(selected.location)
            guard existing == nil || existing == target else { throw AgentRegistrationError.differentDestination }
            let planned = try previewLoadout(
                bundle: makeBundle(codex: mcpHarnesses(in: setup).contains(.codex), loadout: true),
                destination: selected, store: store,
                options: LoadoutOptions(platform: .macOS)
            )
            affected = Set(planned.impact.flatMap(\.harnesses))
            try checkDestinations(affected, target: target, index: index)
            prepared = .loadout(planned)
        }
        return try plan(prepared, harness: harness, location: target, removing: false, loadoutHarnesses: affected)
    }

    func previewRemoval(for harness: AgentHarness) throws -> AgentRegistrationPlan {
        let store = try makeStore()
        let index = try readIndex()
        guard let current = index.location(for: harness) else { throw AgentRegistrationError.notInstalled }
        let prepared: AgentRegistrationPlan.Payload
        var affected = Set(index.loadout[current, default: []].compactMap(Agent.init(rawValue:)))
        switch current {
        case .direct:
            let context = try current.renderContext(for: harness)
            prepared = .direct(try Flyrail.previewRemoval(
                bundleID: Self.bundleID, target: context.installation(store: store)
            ))
        case .loadout:
            let location = try current.loadoutLocation()
            if let setup = matchingSetup(location, in: try? discovery()) {
                affected.formUnion(mcpHarnesses(in: setup))
            }
            prepared = .loadout(try previewLoadoutRemoval(
                bundleID: Self.bundleID, location: location, store: store
            ))
        }
        return try plan(prepared, harness: harness, location: current, removing: true, loadoutHarnesses: affected)
    }

    func apply(_ plan: AgentRegistrationPlan) throws -> String {
        guard plan.summary.applicable else { throw AgentRegistrationError.inapplicable }
        let previousIndex = try readIndex()
        var index = previousIndex
        let prior = index.location(for: plan.harness)
        if plan.removing {
            guard prior == plan.location else { throw AgentRegistrationError.differentDestination }
        } else {
            guard prior == nil || prior == plan.location else { throw AgentRegistrationError.differentDestination }
            try checkDestinations(plan.loadoutHarnesses, target: plan.location, index: index)
            var pending = index
            switch plan.payload {
            case .direct:
                pending.direct[plan.harness] = plan.location
            case .loadout:
                pending.loadout[plan.location, default: []].formUnion(plan.loadoutHarnesses.map(\.rawValue))
            }
            if pending != index { try writeIndex(pending) }
            index = pending
        }

        let result: InstallationResult
        let syncRequired: Bool
        switch plan.payload {
        case .direct(let prepared):
            result = applyPreview(prepared, lockTimeout: .seconds(2))
            syncRequired = false
        case .loadout(let prepared):
            let applied = applyLoadout(prepared, lockTimeout: .seconds(2))
            result = applied.lifecycle
            syncRequired = applied.syncRequired
        }
        let hasRecordedLocator = prior == plan.location || previousIndex.loadout[plan.location] != nil
        if index != previousIndex,
           isConfirmedNoOp(result, previous: plan.payload.lifecycle.index?.current, hasRecordedLocator: hasRecordedLocator),
           try readIndex() == index {
            try writeIndex(previousIndex)
        }
        try check(result)
        if plan.removing {
            switch plan.payload {
            case .direct: index.direct.removeValue(forKey: plan.harness)
            case .loadout: index.loadout.removeValue(forKey: plan.location)
            }
            try writeIndex(index)
        } else if case .loadout = plan.payload {
            let current = Set(plan.loadoutHarnesses.map(\.rawValue))
            if index.loadout[plan.location] != current {
                index.loadout[plan.location] = current
                try writeIndex(index)
            }
        }
        if syncRequired {
            return "Loadout source updated. Run loadout sync, then restart the agent."
        }
        return plan.removing ? "Registration removed. Restart the agent." : "Registration saved. Restart the agent."
    }

    func recover(_ harness: AgentHarness) throws -> String {
        guard let current = try readIndex().location(for: harness) else { throw AgentRegistrationError.notInstalled }
        let store = try makeStore()
        let result: InstallationResult
        switch current {
        case .direct:
            let context = try current.renderContext(for: harness)
            result = recoverInstallation(
                bundleID: Self.bundleID, target: try context.installation(store: store), lockTimeout: .seconds(2)
            )
        case .loadout:
            result = try recoverLoadout(
                bundleID: Self.bundleID, location: current.loadoutLocation(), store: store, lockTimeout: .seconds(2)
            ).lifecycle
        }
        try check(result)
        return "Recovery complete. Review the current registration before making more changes."
    }

    private func check(_ result: InstallationResult) throws {
        guard result.status == .applied || result.status == .unchanged else {
            throw AgentRegistrationError.flyrail(
                result.error?.message ?? result.resources.compactMap(\.error).first?.message ?? result.status.rawValue
            )
        }
    }

    private func isConfirmedNoOp(
        _ result: InstallationResult, previous: Generation?, hasRecordedLocator: Bool
    ) -> Bool {
        let observation = result.observation
        guard result.status == .failed, result.resources.isEmpty, !observation.pending,
              observation.error == nil else { return false }
        if let previous {
            return hasRecordedLocator && observation.isCurrent && observation.version == previous.version
                && observation.bundleDigest == previous.bundleDigest && observation.renderDigest == previous.renderDigest
        }
        return observation.version == nil && observation.resources.isEmpty
    }

    private func inspect(
        _ location: AgentRegistrationLocation, harness: AgentHarness, discovery: LoadoutDiscovery?
    ) throws -> AgentRegistrationStatus {
        let store = try makeStore()
        let observation: InstallationObservation
        let isCurrent: Bool
        var updateNotice: String?
        switch location {
        case .direct:
            let context = try location.renderContext(for: harness)
            observation = try inspectInstallation(bundleID: Self.bundleID, target: context.installation(store: store))
            let bundle = try makeBundle(codex: harness == .codex, loadout: false)
            isCurrent = try observation.matches(bundle, render(bundle, for: context))
        case .loadout:
            let recorded = try location.loadoutLocation()
            observation = try inspectLoadout(bundleID: Self.bundleID, location: recorded, store: store)
            if observation.isCurrent, let setup = matchingSetup(recorded, in: discovery) {
                let bundle = try makeBundle(codex: mcpHarnesses(in: setup).contains(.codex), loadout: true)
                isCurrent = observation.bundleDigest == bundle.contentDigest && observation.version == bundle.identity.version
                if !isCurrent {
                    updateNotice = "Preview Update to register this app’s helper and profile in the source."
                }
            } else {
                isCurrent = observation.isCurrent
            }
        }
        return AgentRegistrationStatus(
            destination: location.destination, isCurrent: isCurrent, canRecover: observation.pending ||
                observation.resources.contains { !$0.recoveryPaths.isEmpty },
            problem: observation.error?.message ?? observation.resources.compactMap(\.error).first?.message ?? updateNotice
        )
    }

    private func plan(
        _ payload: AgentRegistrationPlan.Payload, harness: AgentHarness, location: AgentRegistrationLocation, removing: Bool,
        loadoutHarnesses: Set<Agent>
    ) throws -> AgentRegistrationPlan {
        return AgentRegistrationPlan(
            harness: harness, location: location, removing: removing, payload: payload,
            summary: try summarize(payload.lifecycle),
            loadoutHarnesses: loadoutHarnesses
        )
    }

    private func discovery() throws -> LoadoutDiscovery {
        try discoverLoadout(home: ResourcePath(home), environment: environment)
    }

    private func matchingSetup(_ location: LoadoutLocation, in found: LoadoutDiscovery?) -> LoadoutSetup? {
        guard case .available(let setup)? = found, setup.root == location.root, setup.profile == location.profile,
              setup.sources.contains(where: { $0.name == location.sourceName && $0.path == location.sourcePath }) else {
            return nil
        }
        return setup
    }

    private func mcpHarnesses(in setup: LoadoutSetup) -> Set<Agent> {
        Set(setup.harnesses.filter { $0.slices.contains("mcp") }.map(\.agent))
    }

    private func checkDestinations(
        _ agents: Set<Agent>, target: AgentRegistrationLocation, index: RegistrationIndex
    ) throws {
        for harness in agents.compactMap({ AgentHarness(rawValue: $0.rawValue) }) {
            if let prior = index.location(for: harness), prior != target {
                throw AgentRegistrationError.sharedDestinationConflict(harness)
            }
        }
    }

    private func makeBundle(codex: Bool, loadout: Bool) throws -> FlyrailBundle {
        guard helper.path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw AgentRegistrationError.helperMissing
        }
        var variables: [EnvironmentEntry] = []
        if let stateDirectory = environment["STAGEFRIGHT_STATE_DIR"] {
            variables.append(EnvironmentEntry(name: "STAGEFRIGHT_STATE_DIR", value: .text(stateDirectory)))
        }
        if codex {
            if loadout {
                if let path = environment["CODEX_HOME"], path.hasPrefix("/") {
                    variables.append(EnvironmentEntry(name: "CODEX_HOME", value: .text(path)))
                }
            } else {
                variables.append(try EnvironmentEntry(name: "CODEX_HOME", value: .reference(EnvRef("CODEX_HOME"))))
            }
        }
        let command = try Flyrail.Command(argv: [.text(helper.path), .text("mcp")], env: variables)
        return try FlyrailBundle(
            identity: BundleIdentity(id: Self.bundleID, version: "1"),
            artifacts: [.mcp(MCPArtifact(id: "mcp", name: Self.bundleID, transport: .stdio(command)))],
            assets: [], dependencies: []
        )
    }

    private func makeStore() throws -> DirectoryStore {
        try DirectoryStore(ResourcePath(paths.directory.appendingPathComponent("flyrail").path))
    }

    private var indexURL: URL {
        paths.directory.appendingPathComponent("agent-registrations.json")
    }

    private func readIndex() throws -> RegistrationIndex {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return RegistrationIndex() }
        return try JSONDecoder().decode(RegistrationIndex.self, from: Data(contentsOf: indexURL))
    }

    private func writeIndex(_ index: RegistrationIndex) throws {
        try JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
    }
}

enum AgentRegistrationError: LocalizedError {
    case helperMissing, notInstalled, differentDestination, loadoutUnavailable, inapplicable
    case sharedDestinationConflict(AgentHarness)
    case flyrail(String)

    var errorDescription: String? {
        switch self {
        case .helperMissing: "Open the packaged Stagefright app to register its embedded helper."
        case .notInstalled: "Stagefright has no managed registration for this agent."
        case .differentDestination: "Remove the old registration before switching to a different destination."
        case .sharedDestinationConflict(let harness):
            "This Loadout source also configures \(harness.title). Remove its existing registration at the other destination first."
        case .loadoutUnavailable: "The global Loadout setup is no longer available."
        case .inapplicable: "This registration preview cannot be applied."
        case .flyrail(let message): message
        }
    }
}
