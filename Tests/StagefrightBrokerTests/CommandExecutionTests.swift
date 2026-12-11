import Darwin
import Foundation
import StagefrightCore
import Testing
@testable import StagefrightBroker

private func physicalPath(_ path: String) throws -> String {
    let resolved = try #require(realpath(path, nil))
    defer { free(resolved) }
    return String(cString: resolved)
}

@Test func attachedCommandRunsWithTheTokenAndFindsTheBindingExecutableOnPATH() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let gh = try fixture.executable(name: "fixture-gh", folder: "gh-bin", body: #"printf 'gh:%s\n' "$*""#)
    let tofu = try fixture.executable(
        name: "tofu", folder: "tofu-bin",
        body: #"fixture-gh called-from-tofu "$1" && printf 'token:%s\n' "$STAGEFRIGHT_TEST_TOKEN""#
    )
    try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable, token: fixture.canary,
        description: "GitHub", attachedExecutables: [tofu]
    )

    let (request, _) = try fixture.submit(binding: nil, command: "tofu", arguments: ["apply"])
    let snapshot = try fixture.reviewed(request.id)
    #expect(snapshot.origin == .attached)
    #expect(snapshot.executable.path == tofu)
    let result = try #require(try await fixture.broker.approveAndExecute(snapshot))
    #expect(result.state == .succeeded)
    #expect(try execution(from: result).stdout == "gh:called-from-tofu apply\ntoken:[REDACTED]\n")

    let (own, _) = try fixture.submit(arguments: ["status"])
    let ownResult = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(own.id)))
    #expect(try execution(from: ownResult).stdout == "gh:status\n")
}

@Test func attachedCommandsStopWhenTheirOwnOrTheBindingExecutableChanges() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let gh = try fixture.executable(name: "fixture-gh", folder: "gh-bin", body: "exit 0")
    let tofu = try fixture.executable(name: "tofu", folder: "tofu-bin", body: "exit 0")
    try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable, token: fixture.canary,
        description: "GitHub", attachedExecutables: [tofu]
    )
    let changed = ExecutionTermination.notStarted(message: CredentialBrokerError.executableChanged.localizedDescription)

    let (attachedChanged, _) = try fixture.submit(binding: nil, command: "tofu")
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: tofu))
    let first = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(attachedChanged.id)))
    #expect(try execution(from: first).termination == changed)

    try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable, attachedExecutables: [tofu]
    )
    let (primaryChanged, _) = try fixture.submit(binding: nil, command: "tofu")
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: gh))
    let second = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(primaryChanged.id)))
    #expect(try execution(from: second).termination == changed)

    let deploy = try fixture.executable(name: "deploy", folder: "tools", body: "exit 0")
    try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable, attachedExecutables: [tofu]
    )
    let (chosen, _) = try fixture.submit(command: deploy)
    try Data("#!/bin/sh\nexit 2\n".utf8).write(to: URL(fileURLWithPath: gh))
    let third = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(chosen.id)))
    #expect(try execution(from: third).termination == changed)
}

@Test func agentChosenExecutableIsResolvedAndPinnedAtSubmission() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "exit 3"))
    let deploy = try fixture.executable(name: "deploy", folder: "tools", body: #"printf 'deploy:%s\n' "$STAGEFRIGHT_TEST_TOKEN""#)
    let link = fixture.directory.appendingPathComponent("deploy-link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: deploy)

    let (linked, _) = try fixture.submit(command: link)
    let snapshot = try fixture.reviewed(linked.id)
    #expect(snapshot.origin == .agentChosen)
    #expect(snapshot.executable.path == (try physicalPath(deploy)))
    #expect(snapshot.startedAs == "deploy-link")
    let result = try #require(try await fixture.broker.approveAndExecute(snapshot))
    #expect(try execution(from: result).stdout == "deploy:[REDACTED]\n")

    let (stale, _) = try fixture.submit(command: deploy)
    try Data("#!/bin/sh\nprintf 'replaced:%s\\n' \"$STAGEFRIGHT_TEST_TOKEN\"\n".utf8).write(to: URL(fileURLWithPath: deploy))
    let replaced = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(stale.id)))
    #expect(try execution(from: replaced).termination ==
        .notStarted(message: CredentialBrokerError.agentChosenExecutableChanged.localizedDescription))

    let notExecutable = fixture.directory.appendingPathComponent("notes.txt")
    try Data("plain".utf8).write(to: notExecutable)
    for path in [fixture.directory.appendingPathComponent("missing").path, notExecutable.path, fixture.directory.path] {
        #expect(throws: IPCFailure(code: .invalidRequest, message: "Select an existing, executable file for the command.")) {
            try fixture.submit(command: path)
        }
    }
}

@Test func agentChosenLinkStartsUnderTheNameTheAgentGave() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "exit 3"))
    let shim = fixture.directory.appendingPathComponent("terraform").path
    try FileManager.default.createSymbolicLink(atPath: shim, withDestinationPath: "/bin/zsh")

    let (request, _) = try fixture.submit(command: shim, arguments: ["-fc", "print -r -- $ZSH_ARGZERO"])
    let snapshot = try fixture.reviewed(request.id)
    #expect(snapshot.executable.path == "/bin/zsh")
    let result = try #require(try await fixture.broker.approveAndExecute(snapshot))
    #expect(try execution(from: result).stdout.split(separator: "\n").last == "terraform")
}

@Test func changingAttachedCommandsCreatesARevisionButDescriptionsDoNot() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let gh = try fixture.executable(name: "fixture-gh", folder: "gh-bin", body: "exit 0")
    let tofu = try fixture.executable(name: "tofu", folder: "tofu-bin", body: "exit 0")
    let first = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable, token: fixture.canary,
        description: "GitHub", attachedExecutables: [tofu]
    )
    let configured = try #require(try fixture.store.configuredBindings().first)
    let described = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable,
        description: "GitHub and OpenTofu", attachedExecutables: [tofu], editing: configured
    )
    #expect(described == first)

    let (pending, _) = try fixture.submit(binding: nil, command: "tofu")
    let reconfigured = try #require(try fixture.store.configuredBindings().first)
    let detached = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable,
        description: "GitHub only", attachedExecutables: [], editing: reconfigured
    )
    #expect(detached.revision == first.revision + 1)
    #expect(detached.definition.attachedExecutables.isEmpty)
    let outdated = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(pending.id)))
    #expect(try execution(from: outdated).termination ==
        .notStarted(message: CredentialBrokerError.bindingChanged.localizedDescription))
    #expect(throws: IPCFailure(code: .unknownBinding, message: RequestStoreError.noBindingForCommand.localizedDescription)) {
        try fixture.submit(binding: nil, command: "tofu")
    }
}

@Test func attachedPathsWithDifferentBytesCreateARevision() throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let gh = try fixture.executable(name: "fixture-gh", folder: "gh-bin", body: "exit 0")
    _ = try fixture.executable(name: "tofu", folder: "caf\u{E9}-bin", body: "exit 0")
    let tofu = fixture.directory.path + "/caf\u{E9}-bin/tofu"
    let decomposed = fixture.directory.path + "/cafe\u{301}-bin/tofu"
    let first = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable, token: fixture.canary,
        description: "GitHub", attachedExecutables: [tofu]
    )
    let configured = try #require(try fixture.store.configuredBindings().first)
    let respelled = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable,
        description: "GitHub tools", attachedExecutables: [decomposed], editing: configured
    )
    #expect(respelled.revision == first.revision + 1)
    #expect(Array(respelled.definition.attachedExecutables[0].path.utf8) == Array(decomposed.utf8))
}

@Test func bindingsRefuseAttachedCommandsThatAreNotExecutableFiles() throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let gh = try fixture.executable(name: "fixture-gh", folder: "gh-bin", body: "exit 0")
    let plain = fixture.directory.appendingPathComponent("plain")
    try Data("plain".utf8).write(to: plain)
    for attached in [fixture.directory.appendingPathComponent("missing").path, plain.path, "tofu-bin/tofu"] {
        #expect(throws: CredentialBrokerError.invalidExecutable) {
            try fixture.broker.saveBinding(
                id: fixture.bindingID, executable: gh, environmentVariable: fixture.variable, token: fixture.canary,
                description: "GitHub", attachedExecutables: [attached]
            )
        }
    }
    #expect(try fixture.store.configuredBindings().isEmpty)
}
