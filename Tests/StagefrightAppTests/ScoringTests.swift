import Camlock
import Foundation
@testable import StagefrightApp
import StagefrightCore
import Synchronization
import Testing

@Test func anUneditedDenialPrefillFollowsNewSuggestionsUntilTheReviewerTypes() {
    var editor = DenialReasonEditor("Initial suggestion")
    editor.updateSuggestion("New suggestion")
    #expect(editor.reason == "New suggestion")
    editor.updateSuggestion(nil)
    #expect(editor.reason == "")
    editor.edit("The reviewer’s reason")
    editor.updateSuggestion(nil)
    #expect(editor.reason == "The reviewer’s reason")
    editor.edit("")
    editor.updateSuggestion("Another suggestion")
    #expect(editor.reason == "")
}

#if DEBUG
@Test(.timeLimit(.minutes(1)))
@MainActor
func scoringDescribesAttachedAndLinkedCommandsAsTheyRun() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    try fixture.bind(using: runtime, attached: ["/bin/cat"])
    let link = fixture.paths.directory.appendingPathComponent("sh").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/bin/zsh")
    func input(_ command: String) throws -> [String: Any] {
        let id = try fixture.submit("x", command: command).result.id
        let request = try #require(try runtime.store.request(id)?.request)
        let data = try JSONEncoder().encode(ScoringInput(request))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    let attached = try input("cat")
    #expect(attached["executable"] as? String == "/bin/cat")
    #expect(attached["executableChosenByAgent"] as? Bool == false)
    let linked = try input(link)
    #expect(linked["executable"] as? String == "/bin/zsh")
    #expect(linked["executableChosenByAgent"] as? Bool == true)
    #expect(linked["startedAs"] as? String == "sh")
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func automaticScoringStartsBacklogInStableOrderAndFinishesInReverse() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    try fixture.bind(using: runtime)
    let physical = fixture.paths.directory.appendingPathComponent("scoring-project", isDirectory: true)
    let alias = fixture.paths.directory.appendingPathComponent("scoring-alias")
    try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: physical)
    let existing = ScoreCompletion.scored(RequestScore(risk: .low, recommendation: .approve))
    let ids = try (1 ... 10).map { place in
        let request = try fixture.submit(
            "request-\(place)", command: place == 4 ? "/bin/cat" : nil, directory: place == 1 ? alias.path : nil,
            interactive: place == 4 ? true : nil
        ).result.id
        if place != 1, place != 4 {
            let revision = try #require(try runtime.store.beginScore(request, kind: .automatic, model: "fixture/decision"))
            #expect(try runtime.store.finishScore(request, revision: revision, kind: .automatic, with: existing))
        }
        return request
    }
    #expect(try runtime.store.queue().map(\.id) == ids)
    let transport = ControlledScoringTransport()
    let scorer = makeScorer(runtime, transport)
    scorer.start()
    try scorer.update(ScoringOptions(automaticModel: "fixture/decision", source: .environment))
    let expected = [ids[1], ids[2]] + Array(ids[4...]) + [ids[0], ids[3]]
    #expect(try runtime.store.queue().map(\.id) == expected)
    #expect(try runtime.store.request(ids[0])?.automaticScore.isPending == true)
    #expect(try runtime.store.request(ids[3])?.automaticScore.isPending == true)

    let first = try await transport.request(model: "fixture/decision", argument: "request-1")
    let fourth = try await transport.request(model: "fixture/decision", argument: "request-4")
    #expect(first.url.path == "/api/alpha/decisions")
    #expect(first.method == .post)
    #expect(first.headers["Authorization"] == "Bearer synthetic-openrouter-key")
    let body = try requestBody(first)
    let state = try #require(body["state"] as? String)
    let payload = try #require(JSONSerialization.jsonObject(with: Data(state.utf8)) as? [String: Any])
    #expect(Set(payload.keys) == [
        "binding", "bindingRevision", "executable", "executableChosenByAgent", "arguments", "directory",
        "submittedDirectory", "reason", "interactive",
    ])
    #expect(payload["interactive"] as? Bool == false)
    #expect(payload["executableChosenByAgent"] as? Bool == false)
    #expect(payload["executable"] as? String == (try runtime.store.request(ids[0])?.request.binding.definition.executable))
    let chosenState = try #require(try requestBody(fourth)["state"] as? String)
    let chosen = try #require(JSONSerialization.jsonObject(with: Data(chosenState.utf8)) as? [String: Any])
    #expect(chosen["executableChosenByAgent"] as? Bool == true)
    #expect(chosen["executable"] as? String == "/bin/cat")
    #expect(chosen["interactive"] as? Bool == true)
    #expect(payload["arguments"] as? [String] == ["request-1"])
    #expect(payload["binding"] as? String == "fixture")
    let effective = try #require(try runtime.store.request(ids[0])?.request.effectiveDirectory)
    #expect(payload["directory"] as? String == effective)
    #expect(URL(fileURLWithPath: effective).lastPathComponent == physical.lastPathComponent)
    #expect(payload["submittedDirectory"] as? String == alias.path)
    #expect(Set((body["questions"] as? [String: Any] ?? [:]).keys) == ["material_risk", "matches_reason"])

    try await transport.complete(fourth, response: decision(harm: 0.9, alignment: 0.4))
    try await waitFor { try runtime.store.request(ids[3])?.automaticScore.assessment?.recommendation == .deny }
    #expect(try runtime.store.queue().map(\.id) == expected)
    try await transport.complete(first, response: decision(harm: 0.1, alignment: 0.9))
    try await waitFor { try runtime.store.request(ids[0])?.automaticScore.assessment?.recommendation == .approve }
    #expect(try runtime.store.request(ids[0])?.automaticScore.assessment?.rationale?.contains("10% material risk") == true)
    #expect(try runtime.store.queue().map(\.id) == expected)

    let fresh = try fixture.submit("fresh").result.id
    scorer.receive(.submitted(fresh))
    let new = try await transport.request(model: "fixture/decision", argument: "fresh")
    try await transport.complete(new, response: HTTPResponse(statusCode: 429))
    let rateLimited = ScoreCompletion.failed(message: CamlockError(.rateLimited).message)
    try await waitFor { try runtime.store.request(fresh)?.automaticScore.completion == rateLimited }
    #expect(scorer.readiness(for: .automatic).contains(CamlockError(.rateLimited).message))
    #expect(scorer.readiness(for: .secondOpinion) == "Off")
    #expect(try runtime.store.queue().map(\.id) == expected + [fresh])
    #expect(try runtime.store.request(fresh)?.state == .pending)
    scorer.stop()
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func secondOpinionRunsViaPresentedReviewAndPrefillsAnEditableDenial() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    let transport = ControlledScoringTransport()
    let scorer = makeScorer(runtime, transport)
    let review = ReviewModel()
    review.connect(runtime, scoring: scorer)
    var events = runtime.changes.makeAsyncIterator()
    try scorer.update(ScoringOptions(secondOpinionModel: "fixture/opinion", source: .environment))
    try fixture.bind(using: runtime)
    review.receive(try #require(await events.next()))
    let pending = try fixture.submit("inspect")
    review.receive(try #require(await events.next()))
    let presentation = try #require(review.selection.presentation)
    review.setPresented(true, for: presentation)
    review.score(presentation)
    review.receive(try #require(await events.next()))
    #expect(review.selected?.score.isPending == true)

    let request = try await transport.request(model: "fixture/opinion", argument: "inspect")
    #expect(request.url.path == "/api/v1/chat/completions")
    let body = try requestBody(request)
    let format = try #require(body["response_format"] as? [String: Any])
    #expect(format["type"] as? String == "json_schema")
    let envelope = try #require(format["json_schema"] as? [String: Any])
    let schema = try #require(envelope["schema"] as? [String: Any])
    #expect(Set(schema["required"] as? [String] ?? []) == ["risk", "recommendation", "rationale", "denialReason"])

    let invalid = try opinion(#"{"risk":"unknown","recommendation":"deny","rationale":"Invalid.","denialReason":"Invalid."}"#)
    try await transport.complete(request, response: invalid)
    review.receive(try #require(await events.next()))
    #expect(review.selected?.score.completion == .failed(message: CamlockError(.invalidStructuredOutput).message))

    #expect(scorer.readiness(for: .secondOpinion).contains(CamlockError(.invalidStructuredOutput).message))
    review.score(presentation)
    review.receive(try #require(await events.next()))
    let retry = try await transport.request(model: "fixture/opinion", argument: "inspect")
    let valid =
        try opinion(
            #"{"risk":"high","recommendation":"deny","rationale":"The command reaches beyond the stated scope.","denialReason":"Please narrow the request."}"#
        )
    try await transport.complete(retry, response: valid)
    review.receive(try #require(await events.next()))
    #expect(review.selected?.score.assessment?.rationale == "The command reaches beyond the stated scope.")
    #expect(scorer.readiness(for: .secondOpinion) == "Configured")
    #expect(review.selected?.automaticScore.revision == 0)
    #expect(review.selection.presentation == presentation)
    review.prepareDenial(presentation)
    let draft = try #require(review.denialDraft)
    #expect(draft.suggestedReason == "Please narrow the request.")
    review.cancelDenial()

    review.score(presentation)
    review.prepareDenial(presentation)
    #expect(review.denialDraft?.suggestedReason == "")
    review.receive(try #require(await events.next()))
    #expect(review.selected?.score.isPending == true)
    #expect(review.selected?.score.denialSuggestion == nil)
    let failedRetry = try await transport.request(model: "fixture/opinion", argument: "inspect")
    try await transport.complete(failedRetry, response: invalid)
    review.receive(try #require(await events.next()))
    #expect(review.selected?.score.completion == .failed(message: CamlockError(.invalidStructuredOutput).message))
    #expect(review.selected?.score.denialSuggestion == nil)
    review.cancelDenial()
    review.prepareDenial(presentation)
    let manualDraft = try #require(review.denialDraft)
    #expect(manualDraft.suggestedReason == "")
    try review.deny(manualDraft, reason: "I only approve read-only requests.")
    #expect(try fixture.result(pending.receipt).completion == .denied(reason: "I only approve read-only requests."))
    review.stopReviewing()
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func startupRecoversAutomaticWorkAndOldRepliesCannotReplaceNewOrTerminalStates() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let original = try fixture.start()
    try fixture.bind(using: original)
    let pending = try fixture.submit("pending").result.id
    let terminal = try fixture.submit("terminal").result.id
    #expect(try original.store.beginScore(pending, kind: .automatic, model: "fixture/old") == 1)
    #expect(try original.store.beginScore(pending, model: "fixture/opinion") == 1)
    let settings = ScoringOptions(automaticModel: "fixture/old", source: .environment)
    try JSONEncoder().encode(settings).write(to: original.paths.directory.appendingPathComponent("scoring.json"))
    await original.beginShutdown().value

    let runtime = try fixture.start()
    let transport = ControlledScoringTransport()
    let scorer = makeScorer(runtime, transport)
    scorer.start()
    #expect(try runtime.store.request(pending)?.automaticScore.revision == 2)
    if case .failed(let reason) = try runtime.store.request(pending)?.score.completion {
        #expect(reason.contains("interrupted"))
    } else {
        Issue.record("Expected an interrupted second opinion on restart.")
    }
    let stale = try await transport.request(model: "fixture/old", argument: "pending")
    let staleTerminal = try await transport.request(model: "fixture/old", argument: "terminal")
    try scorer.update(ScoringOptions(automaticModel: "fixture/new", source: .environment))
    let newer = try await transport.request(model: "fixture/new", argument: "pending")
    let lateTerminal = try await transport.request(model: "fixture/new", argument: "terminal")
    #expect(try runtime.store.deny(terminal, reason: "Reviewed while scoring"))
    try await transport.complete(lateTerminal, response: decision(harm: 0.0, alignment: 1.0))
    try await transport.complete(staleTerminal, response: decision(harm: 0.0, alignment: 1.0))
    try await transport.complete(newer, response: decision(harm: 0.9, alignment: 0.1))
    try await waitFor { try runtime.store.request(pending)?.automaticScore.assessment?.recommendation == .deny }
    try await transport.complete(stale, response: decision(harm: 0.0, alignment: 1.0))
    #expect(try runtime.store.request(pending)?.automaticScore.model == "fixture/new")
    #expect(try runtime.store.request(pending)?.automaticScore.assessment?.recommendation == .deny)
    #expect(try runtime.store.request(terminal)?.completion == .denied(reason: "Reviewed while scoring"))
    #expect(try runtime.store.request(terminal)?.automaticScore.completion == nil)
    scorer.stop()
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func scoringKeychainUsesAnIsolatedItemAndPersistsOnlyNonsecretSettings() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    let keys = OpenRouterKeychain(keychain: fixture.keychain)
    let transport = ControlledScoringTransport()
    let url = runtime.paths.directory.appendingPathComponent("scoring.json")
    let scorer = ScoringController(store: runtime.store, settingsURL: url, credentials: keys, transport: transport)
    scorer.start()
    #expect(!scorer.hasStoredKey)
    try scorer.update(ScoringOptions(secondOpinionModel: "fixture/opinion"))
    try await scorer.saveKey("first-synthetic-key")
    #expect(scorer.offersSecondOpinion)
    #expect(try await Task.detached { try keys.load() }.value == "first-synthetic-key")
    try await scorer.saveKey("second-synthetic-key")
    #expect(try await Task.detached { try keys.load() }.value == "second-synthetic-key")
    let saved = try Data(contentsOf: url)
    #expect(try JSONDecoder().decode(ScoringOptions.self, from: saved) == ScoringOptions(secondOpinionModel: "fixture/opinion"))
    #expect(!String(decoding: saved, as: UTF8.self).contains("synthetic-key"))
    try await scorer.removeKey()
    #expect(!scorer.hasSelectedKey)
    #expect(scorer.readiness(for: .secondOpinion).hasPrefix("Missing key"))
    #expect(try await Task.detached { try keys.load() }.value == nil)
    scorer.stop()
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func startupDefersAppKeyReadsUntilNeededAndKeychainOperationsStayOffMain() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    let keys = ObservedScoringCredentials()
    let transport = ControlledScoringTransport()
    let url = runtime.paths.directory.appendingPathComponent("scoring.json")
    let blank = ScoringController(store: runtime.store, settingsURL: url, credentials: keys, transport: transport)
    blank.start()
    #expect(!blank.isAccessingKeychain)
    blank.stop()

    try Data("invalid settings".utf8).write(to: url)
    let savedKeys = EphemeralScoringCredentials()
    try savedKeys.save("synthetic-stored-key")
    let damaged = ScoringController(store: runtime.store, settingsURL: url, credentials: savedKeys, transport: transport)
    damaged.start()
    damaged.loadKeyIfNeeded()
    try await waitFor { !damaged.isAccessingKeychain }
    #expect(damaged.readiness(for: .automatic).hasPrefix("Unavailable"))
    try damaged.update(ScoringOptions())
    #expect(damaged.readiness(for: .automatic) == "Off")
    damaged.stop()

    let environment = ScoringOptions(secondOpinionModel: "fixture/opinion", source: .environment)
    let invalid = ScoringController(store: runtime.store, settingsURL: url, credentials: keys, environmentKey: "fixture bad key")
    try invalid.update(environment)
    #expect(invalid.readiness(for: .secondOpinion).hasPrefix("Invalid key"))
    invalid.stop()
    try JSONEncoder().encode(environment).write(to: url)
    let scorer = ScoringController(store: runtime.store, settingsURL: url, credentials: keys,
                                   environmentKey: "synthetic-openrouter-key", transport: transport)
    scorer.start()
    #expect(scorer.offersSecondOpinion)
    #expect(!scorer.isAccessingKeychain)

    scorer.loadKeyIfNeeded()
    try await waitFor { scorer.hasStoredKey }
    try await scorer.saveKey("replacement-synthetic-key")
    try await scorer.removeKey()
    #expect(!scorer.hasStoredKey)
    #expect(scorer.offersSecondOpinion)
    #expect(keys.calls.withLock { $0 } == [.load(main: false), .save(main: false), .remove(main: false)])
    scorer.stop()
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func configuredAppKeyWaitDoesNotBlockManualReviewAndStartsScoringWhenReady() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    try fixture.bind(using: runtime)
    let pending = try fixture.submit("manual-review")
    let automatic = try fixture.submit("automatic").result.id
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let keys = ObservedScoringCredentials(loadGate: gate)
    let transport = ControlledScoringTransport()
    let url = runtime.paths.directory.appendingPathComponent("scoring.json")
    let options = ScoringOptions(automaticModel: "fixture/decision")
    try JSONEncoder().encode(options).write(to: url)
    let scorer = ScoringController(store: runtime.store, settingsURL: url, credentials: keys, transport: transport)
    let review = ReviewModel()
    review.connect(runtime, scoring: scorer)
    #expect(scorer.isAccessingKeychain)
    #expect(scorer.readiness(for: .automatic) == "Checking Keychain…")
    try await waitFor { keys.calls.withLock { $0 } == [.load(main: false)] }

    let presentation = try #require(review.selection.presentation)
    review.setPresented(true, for: presentation)
    review.prepareDenial(presentation)
    let draft = try #require(review.denialDraft)
    try review.deny(draft, reason: "Reviewed while waiting for Keychain")
    #expect(try fixture.result(pending.receipt).completion == .denied(reason: "Reviewed while waiting for Keychain"))
    #expect(scorer.isAccessingKeychain)

    gate.signal()
    let request = try await transport.request(model: "fixture/decision", argument: "automatic")
    try await transport.complete(request, response: decision(harm: 0.1, alignment: 0.9))
    try await waitFor { try runtime.store.request(automatic)?.automaticScore.assessment?.recommendation == .approve }
    review.stopReviewing()
    await runtime.beginShutdown().value
}

private final class ObservedScoringCredentials: ScoringCredentials {
    enum Call: Equatable {
        case load(main: Bool)
        case save(main: Bool)
        case remove(main: Bool)
    }

    let calls = Mutex<[Call]>([])
    let loadGate: DispatchSemaphore?

    init(loadGate: DispatchSemaphore? = nil) { self.loadGate = loadGate }

    func load() throws -> String? {
        calls.withLock { $0.append(.load(main: Thread.isMainThread)) }
        if loadGate?.wait(timeout: .now() + 5) == .timedOut { throw ScoringTestError.timeout }
        return "synthetic-app-key"
    }

    func save(_: String) {
        calls.withLock { $0.append(.save(main: Thread.isMainThread)) }
    }

    func remove() {
        calls.withLock { $0.append(.remove(main: Thread.isMainThread)) }
    }
}

@MainActor
private func makeScorer(_ runtime: StagefrightRuntime, _ transport: ControlledScoringTransport) -> ScoringController {
    ScoringController(store: runtime.store,
                      settingsURL: runtime.paths.directory.appendingPathComponent("scoring.json"),
                      credentials: EphemeralScoringCredentials(),
                      environmentKey: "synthetic-openrouter-key", transport: transport)
}

private actor ControlledScoringTransport: HTTPTransport {
    private struct Call {
        let request: HTTPRequest
        let reply: CheckedContinuation<HTTPResponse, any Error>
    }

    private var calls: [Call] = []

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await withCheckedThrowingContinuation { calls.append(Call(request: request, reply: $0)) }
    }

    func request(model: String, argument: String) async throws -> HTTPRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let match = try calls.first(where: { call in
                let payload = try requestBody(call.request)
                let prompt = payload["state"] as? String ?? (payload["messages"] as? [[String: String]])?.last?["content"]
                guard let prompt, let context = try JSONSerialization.jsonObject(with: Data(prompt.utf8)) as? [String: Any]
                else { return false }
                return payload["model"] as? String == model && context["arguments"] as? [String] == [argument]
            }) {
                return match.request
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("No scoring request for \(model) and \(argument)")
        throw ScoringTestError.timeout
    }

    func complete(_ request: HTTPRequest, response: HTTPResponse) throws {
        let index = try #require(calls.firstIndex { $0.request == request })
        calls.remove(at: index).reply.resume(returning: response)
    }
}

private enum ScoringTestError: Error { case timeout }

private func requestBody(_ request: HTTPRequest) throws -> [String: Any] {
    let data = try #require(request.body)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func decision(harm: Double, alignment: Double) throws -> HTTPResponse {
    try response([
        "model": "fixture/serving-decision",
        "answers": [
            "material_risk": ["type": "noul", "noul": harm],
            "matches_reason": ["type": "noul", "noul": alignment],
        ],
    ])
}

private func opinion(_ content: String) throws -> HTTPResponse {
    try response([
        "model": "fixture/serving-opinion",
        "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": content]]],
    ])
}

private func response(_ payload: [String: Any]) throws -> HTTPResponse {
    HTTPResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
}

@MainActor
private func waitFor(_ predicate: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while ContinuousClock.now < deadline {
        if try predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("A scoring result wasn’t persisted.")
    throw ScoringTestError.timeout
}
#endif
