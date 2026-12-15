import Foundation
@testable import StagefrightApp
import StagefrightCore
import Testing

@Test
func flyrailDirectRegistrationPreservesForeignCodexConfiguration() throws {
    let fixture = try RegistrationFixture()
    defer { fixture.remove() }
    let profile = fixture.root.appendingPathComponent("codex-profile")
    let baseline = """
        # Preserve these settings exactly
        model = 'fixture'

        [mcp_servers.unrelated]
        command = "/bin/true"

        """
    let config = try fixture.write(baseline, to: "codex-profile/config.toml")
    let registration = fixture.service(environment: ["CODEX_HOME": profile.path])
    #expect(try registration.options(for: .codex).status == nil)

    let plan = try registration.previewInstall(.direct, harness: .codex)
    #expect(plan.serverEntry == .init(name: "stagefright", argv: [fixture.helper.path, "mcp"]))
    #expect(plan.summary.applicable)
    #expect(plan.summary.changes.map(\.destination.displayString) == [config.path])
    #expect(try String(contentsOf: config, encoding: .utf8) == baseline)
    #expect(try registration.apply(plan) == "Registration saved. Restart the agent.")
    let installed = try String(contentsOf: config, encoding: .utf8)
    #expect(installed.contains(baseline))
    #expect(installed.contains("[mcp_servers.stagefright]"))
    #expect(installed.contains("command = \"\(fixture.helper.path)\""))
    #expect(installed.contains("args = [\"mcp\"]"))
    #expect(installed.contains("env_vars = [\"CODEX_HOME\"]"))

    let afterRestart = fixture.service(environment: [:])
    #expect(try afterRestart.options(for: .codex).status?.isCurrent == true)
    let removal = try afterRestart.previewRemoval(for: .codex)
    #expect(removal.summary.applicable)
    #expect(try afterRestart.apply(removal) == "Registration removed. Restart the agent.")
    #expect(try String(contentsOf: config, encoding: .utf8) == baseline)
    #expect(try afterRestart.options(for: .codex).status == nil)
}

@Test
func flyrailDirectRegistrationDoesNotTakeOverAnExistingServer() throws {
    let fixture = try RegistrationFixture()
    defer { fixture.remove() }
    let baseline = "[mcp_servers.stagefright]\ncommand='/unrelated/bin'\n"
    let config = try fixture.write(baseline, to: "home/.codex/config.toml")
    let registration = fixture.service()
    let plan = try registration.previewInstall(.direct, harness: .codex)
    #expect(plan.summary.changes.map(\.action.rawValue) == ["conflict"])
    #expect(throws: AgentRegistrationError.self) { try registration.apply(plan) }
    #expect(try String(contentsOf: config, encoding: .utf8) == baseline)
}

@Test
func flyrailDirectClaudeRegistrationLeavesOtherUserSettingsIntact() throws {
    let fixture = try RegistrationFixture()
    defer { fixture.remove() }
    let baseline = """
        {"preferences":{"color":"purple"},"mcpServers":{"unrelated":{"type":"stdio","command":"/bin/true"}}}

        """
    let config = try fixture.write(baseline, to: "home/.claude.json")
    let registration = fixture.service()
    let plan = try registration.previewInstall(.direct, harness: .claude)
    #expect(plan.summary.applicable)
    _ = try registration.apply(plan)
    let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
    let servers = try #require(object["mcpServers"] as? [String: [String: Any]])
    #expect(object["preferences"] as? [String: String] == ["color": "purple"])
    #expect(servers["unrelated"]?["command"] as? String == "/bin/true")
    #expect(servers["stagefright"]?["command"] as? String == fixture.helper.path)
    #expect(servers["stagefright"]?["args"] as? [String] == ["mcp"])
    #expect(try registration.options(for: .claude).status?.isCurrent == true)
    _ = try registration.apply(registration.previewRemoval(for: .claude))
    let remaining = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
    #expect(remaining["preferences"] as? [String: String] == ["color": "purple"])
    #expect(remaining["mcpServers"] as? [String: [String: String]]
        == ["unrelated": ["type": "stdio", "command": "/bin/true"]])
}

@Test(arguments: [false, true])
func flyrailDirectClaudeUsesTheRecordedRelocatedProfileWithoutChangingCodexOrDefaultClaude(homeRelative: Bool) throws {
    let fixture = try RegistrationFixture()
    defer { fixture.remove() }
    let defaultClaude = "{\"mcpServers\":{\"other\":{\"command\":\"/bin/true\"}}}\n"
    let original = try fixture.write(defaultClaude, to: "home/.claude.json")
    let located = homeRelative ? "home/claude profile" : "claude profile"
    let relocated = try fixture.write("{\"preferences\":{\"color\":\"purple\"}}\n", to: "\(located)/.claude.json")
    let profile = homeRelative ? "~/claude profile" : relocated.deletingLastPathComponent().path
    let registration = fixture.service(environment: ["CLAUDE_CONFIG_DIR": profile])
    let claude = try registration.previewInstall(.direct, harness: .claude)
    #expect(claude.summary.changes.map(\.destination.displayString) == [relocated.path])
    _ = try registration.apply(claude)
    _ = try registration.apply(registration.previewInstall(.direct, harness: .codex))

    let afterRestart = fixture.service()
    #expect(try afterRestart.options(for: .claude).status?.isCurrent == true)
    let refresh = try afterRestart.previewInstall(.direct, harness: .claude)
    #expect(refresh.summary.changes.map(\.destination.displayString) == [relocated.path])
    _ = try afterRestart.apply(refresh)
    let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: relocated)) as? [String: Any])
    let servers = try #require(object["mcpServers"] as? [String: [String: Any]])
    #expect(servers["stagefright"]?["command"] as? String == fixture.helper.path)

    _ = try afterRestart.apply(afterRestart.previewRemoval(for: .claude))
    let remaining = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: relocated)) as? [String: Any])
    #expect(remaining["preferences"] as? [String: String] == ["color": "purple"])
    #expect(try String(contentsOf: original, encoding: .utf8) == defaultClaude)
    #expect(try afterRestart.options(for: .claude).status == nil)
    #expect(try afterRestart.options(for: .codex).status?.isCurrent == true)
    _ = try afterRestart.apply(afterRestart.previewRemoval(for: .codex))
}

@Test(arguments: [
    (AgentHarness.codex, AgentHarness.claude), (.claude, .codex),
])
func flyrailLoadoutRegistrationIsSharedByBothHarnesses(installing: AgentHarness, removing: AgentHarness) throws {
    let fixture = try RegistrationFixture()
    defer { fixture.remove() }
    let config = try fixture.write("source = '\(fixture.root.path)/setup'\n", to: "home/.config/loadout/config.toml")
    let manifest = "# Preserved\n[[source]]\nname='local'\npath='.'\n[codex]\n[claude]\n"
    let sourceManifest = try fixture.write(manifest, to: "setup/loadout.toml")
    let unrelated = "[unrelated]\ntransport='stdio'\ncommand='/bin/true'\n"
    let mcp = try fixture.write(unrelated, to: "setup/mcp.toml")
    let profile = fixture.root.appendingPathComponent("codex-profile")
    let registration = fixture.service(environment: ["CODEX_HOME": profile.path])
    #expect(try registration.options(for: installing).sources.map(\.name) == ["local"])

    let needsApproval = try registration.previewInstall(.loadout("local"), harness: installing)
    #expect(needsApproval.sharedScope)
    #expect(throws: AgentRegistrationError.self) { try registration.apply(needsApproval) }
    #expect(try String(contentsOf: mcp, encoding: .utf8) == unrelated)
    let plan = try registration.previewInstall(.loadout("local"), harness: installing, acceptSharedScope: true)
    #expect(plan.serverEntry == .init(name: "stagefright", argv: [fixture.helper.path, "mcp"]))
    #expect(plan.summary.applicable)
    #expect(plan.impact.first?.harnesses.map(\.rawValue).sorted() == ["claude", "codex"])
    #expect(try registration.apply(plan) == "Loadout source updated. Run loadout sync, then restart the agent.")
    let installed = try String(contentsOf: mcp, encoding: .utf8)
    #expect(installed.contains(unrelated))
    #expect(installed.contains("[stagefright]"))
    #expect(installed.contains("transport = \"stdio\""))
    #expect(installed.contains(fixture.helper.path))
    #expect(installed.contains("CODEX_HOME = \"\(profile.path)\""))
    #expect(try String(contentsOf: sourceManifest, encoding: .utf8) == manifest)

    #expect(try registration.options(for: removing).status?.destination == .loadout("local"))
    let fromOtherHarness = try registration.previewInstall(.loadout("local"), harness: removing, acceptSharedScope: true)
    _ = try registration.apply(fromOtherHarness)
    #expect(try String(contentsOf: mcp, encoding: .utf8) == installed)

    try FileManager.default.removeItem(at: config)
    let afterRestart = fixture.service()
    #expect(try afterRestart.options(for: removing).status?.destination == .loadout("local"))
    #expect(try afterRestart.options(for: removing).status?.isCurrent == true)
    let unavailableDiscovery = fixture.service(environment: ["XDG_CONFIG_HOME": "invalid-relative-home"])
    let recorded = try unavailableDiscovery.options(for: removing)
    #expect(recorded.status?.isCurrent == true)
    #expect(recorded.loadoutProblem != nil)
    let removal = try unavailableDiscovery.previewRemoval(for: removing)
    #expect(removal.title == "Remove Stagefright from Loadout source “local”?")
    #expect(removal.removalScope == "This removes the source registration for Claude Code, Codex.")
    #expect(try unavailableDiscovery.apply(removal)
        == "Loadout source updated. Run loadout sync, then restart the agent.")
    #expect(try String(contentsOf: mcp, encoding: .utf8) == unrelated)
    #expect(try String(contentsOf: sourceManifest, encoding: .utf8) == manifest)
    #expect(try afterRestart.options(for: .codex).status == nil)
    #expect(try afterRestart.options(for: .claude).status == nil)
}

@Test(arguments: [false, true])
func loadoutStatusDetectsAChangedHelperOrProfile(moveApp: Bool) throws {
    let fixture = try RegistrationFixture()
    defer { fixture.remove() }
    _ = try fixture.write("source = '\(fixture.root.path)/setup'\n", to: "home/.config/loadout/config.toml")
    _ = try fixture.write("[[source]]\nname='local'\npath='.'\n[codex]\n[claude]\n", to: "setup/loadout.toml")
    let profile = fixture.root.appendingPathComponent("codex-profile")
    let original = fixture.service(environment: ["CODEX_HOME": profile.path])
    let destination = AgentDestination.loadout("local")
    _ = try original.apply(original.previewInstall(destination, harness: .codex, acceptSharedScope: true))
    #expect(try original.options(for: .claude).status?.isCurrent == true)

    let helper: URL
    let chosenProfile: URL
    if moveApp {
        let bundle = fixture.root.appendingPathComponent("Stagefright Test.app")
        let moved = fixture.root.appendingPathComponent("Moved Stagefright.app")
        try FileManager.default.moveItem(at: bundle, to: moved)
        helper = moved.appendingPathComponent("Contents/Helpers/stagefright")
        chosenProfile = profile
    } else {
        helper = fixture.helper
        chosenProfile = fixture.root.appendingPathComponent("new-profile")
    }
    let updated = fixture.service(helper: helper, environment: ["CODEX_HOME": chosenProfile.path])
    for harness in AgentHarness.allCases {
        let status = try #require(try updated.options(for: harness).status)
        #expect(status.destination == destination)
        #expect(!status.isCurrent)
        #expect(status.problem?.contains("Preview Update") == true)
    }
    let preview = try updated.previewInstall(destination, harness: .claude, acceptSharedScope: true)
    #expect(preview.serverEntry == .init(name: "stagefright", argv: [helper.path, "mcp"]))
    #expect(preview.summary.changes.map(\.action.rawValue) == ["update"])
    _ = try updated.apply(preview)
    let refreshed = try String(contentsOf: fixture.root.appendingPathComponent("setup/mcp.toml"), encoding: .utf8)
    #expect(refreshed.contains("command = \"\(helper.path)\""))
    #expect(refreshed.contains("CODEX_HOME = \"\(chosenProfile.path)\""))
    #expect(try updated.options(for: .codex).status?.isCurrent == true)
    #expect(try updated.options(for: .claude).status?.isCurrent == true)
}

@Test(arguments: [false, true])
func rejectedSharedPreviewClearsOnlyTentativeLocators(hasInstallation: Bool) throws {
    let fixture = try RegistrationFixture()
    defer { fixture.remove() }
    _ = try fixture.write("source = '\(fixture.root.path)/setup'\n", to: "home/.config/loadout/config.toml")
    let codexOnly = "[[source]]\nname='local'\npath='.'\n[codex]\n"
    let shared = codexOnly + "[claude]\n"
    let manifest = try fixture.write(hasInstallation ? codexOnly : shared, to: "setup/loadout.toml")
    let mcp = try fixture.write("[other]\ntransport='stdio'\ncommand='/bin/true'\n", to: "setup/mcp.toml")
    let registration = fixture.service()
    let destination = AgentDestination.loadout("local")
    if hasInstallation {
        _ = try registration.apply(registration.previewInstall(destination, harness: .codex, acceptSharedScope: true))
        #expect(try registration.options(for: .codex).status?.isCurrent == true)
        #expect(try registration.options(for: .claude).status == nil)
        try Data(shared.utf8).write(to: manifest)
    }
    let before = try Data(contentsOf: mcp)
    let stale = try registration.previewInstall(destination, harness: .codex, acceptSharedScope: true)
    #expect(stale.loadoutHarnesses.map(\.rawValue).sorted() == ["claude", "codex"])
    try Data(codexOnly.utf8).write(to: manifest)
    #expect(throws: AgentRegistrationError.self) { try registration.apply(stale) }
    #expect(try Data(contentsOf: mcp) == before)

    for harness in AgentHarness.allCases {
        let status = try registration.options(for: harness).status
        if hasInstallation, harness == .codex {
            #expect(status?.destination == destination)
            #expect(status?.isCurrent == true)
        } else {
            #expect(status == nil)
            let direct = try registration.previewInstall(.direct, harness: harness)
            #expect(try registration.apply(direct) == "Registration saved. Restart the agent.")
        }
    }
}

struct RegistrationFixture {
    let root: URL
    let helper: URL
    let paths: StagefrightPaths

    init() throws {
        self.root = URL(fileURLWithPath: "/private/tmp/sf-reg-\(UUID())", isDirectory: true)
        self.helper = root.appendingPathComponent("Stagefright Test.app/Contents/Helpers/stagefright")
        self.paths = StagefrightPaths(directory: root.appendingPathComponent("state", isDirectory: true))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try paths.prepare()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: false)
        _ = try write("#!/bin/sh\nexit 0\n", to: "Stagefright Test.app/Contents/Helpers/stagefright")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    }

    func write(_ value: String, to path: String) throws -> URL {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: file)
        return file
    }

    func service(helper location: URL? = nil, environment: [String: String] = [:]) -> AgentRegistration {
        AgentRegistration(helper: location ?? helper, paths: paths, home: root.appendingPathComponent("home").path,
                          environment: environment)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
