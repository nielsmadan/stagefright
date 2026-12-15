import Foundation
@testable import StagefrightApp
import Testing

@Test func selectedRequestAndReviewVisibilitySurviveScoringReorder() throws {
    let a = UUID(), b = UUID(), c = UUID()
    var review = ReviewSelection()
    review.reconcile(previous: [], pending: [a, b, c])
    let first = try #require(review.presentation)
    review.setPresented(true, for: first)
    review.setEndVisible(true, for: first)

    review.reconcile(previous: [a, b, c], pending: [b, c, a])

    #expect(review.presentation == first)
    #expect(review.canAct(on: first, requiresEnd: true))
}

@Test func newSelectionNeedsItsOwnRenderedDetailAndEnd() throws {
    let a = UUID(), b = UUID()
    var review = ReviewSelection()
    review.select(a)
    let first = try #require(review.presentation)
    review.setPresented(true, for: first)
    review.setEndVisible(true, for: first)
    review.reconcile(previous: [a, b], pending: [b])
    let second = try #require(review.presentation)
    #expect(second.requestID == b)
    review.setEndVisible(true, for: first)
    #expect(!review.canAct(on: first, requiresEnd: true))
    #expect(!review.canAct(on: second, requiresEnd: false))

    review.setPresented(true, for: second)
    #expect(review.canAct(on: second, requiresEnd: false))
    #expect(!review.canAct(on: second, requiresEnd: true))
    review.setEndVisible(true, for: second)
    #expect(review.canAct(on: second, requiresEnd: true))

    review.setPresented(false, for: second)
    #expect(!review.canAct(on: second, requiresEnd: true))
}

@Test func delayedVisibilityCannotArmRemountedRequest() throws {
    let a = UUID()
    var review = ReviewSelection()
    review.select(a)
    let first = try #require(review.presentation)
    review.select(UUID())
    review.select(a)
    let remounted = try #require(review.presentation)
    review.setPresented(true, for: remounted)
    review.setEndVisible(true, for: first)

    #expect(remounted.requestID == a)
    #expect(!review.canAct(on: remounted, requiresEnd: true))
    review.setEndVisible(true, for: remounted)
    review.setPresented(false, for: first)
    #expect(review.canAct(on: remounted, requiresEnd: true))
}

@Test func literalTextDistinguishesArgumentsAndEscapesAmbiguity() {
    #expect(ReviewText.literal("") == #""""#)
    #expect(ReviewText.literal("  name ") == #""\x20\x20name\x20""#)
    let input = "a\t\n\r\"\\\u{001B}\u{007F}\u{200B}\u{202E}\u{00A0}e\u{0301}"
    #expect(ReviewText.literal(input) == #""a\t\n\r\"\\\u{1B}\u{7F}\u{200B}\u{202E}\u{A0}e\u{301}""#)
    #expect(ReviewText.literal("\u{00E9}") == #""\u{E9}""#)
}

@Test func commandSummaryPreservesArgumentBoundariesAndMarksOmissions() {
    let arguments = ["", "a b", "a", "b", "\u{202E}", String(repeating: "z", count: 65), "last"]
    let prefix = #""gh" "" "a\x20b" "a" "b" "\u{202E}" "#
    #expect(ReviewText.command(executable: "/opt/tools/gh", arguments: arguments) == prefix + ReviewText.literal(String(
        repeating: "z",
        count: 64
    )) + "… …")
}

@Test func ruleEditorRequiresAnExplicitGlobalGrantOrAVerifiedSession() {
    var unpaired = RuleEditorDraft(command: "gh pr view 42", hasSession: false)
    #expect(!unpaired.canSave(.matches))
    unpaired.scope = .any
    #expect(unpaired.canSave(.matches))

    var paired = RuleEditorDraft(command: "gh pr view 42", hasSession: true)
    #expect(paired.scope == .session)
    #expect(!paired.canSave(.matches))
    paired.verifiedKey = true
    #expect(paired.canSave(.matches))
}

@Test func regexPreviewSeparatesSyntaxErrorsFromWholeCommandMisses() {
    var draft = RuleEditorDraft(command: "gh pr view 42", hasSession: false)
    draft.scope = .any
    draft.regex = true
    draft.pattern = "gh pr view ["
    #expect(draft.test(draft.command) == .invalid("Invalid regular expression."))
    #expect(!draft.canSave(draft.test(draft.command)))
    draft.pattern = "gh pr view [0-9]+"
    #expect(draft.canSave(draft.test(draft.command)))
    #expect(draft.test("gh pr view 13") == .matches)
    #expect(draft.test("gh pr view 13 --json files") == .misses)
    draft.pattern = "gh pr list"
    #expect(draft.test(draft.command) == .misses)
    #expect(!draft.canSave(draft.test(draft.command)))
}

@Test func regexExampleMatchesTheEncodedArguments() throws {
    var draft = RuleEditorDraft(command: "echo report plain", hasSession: false)
    draft.pattern = "echo report [^+ ]+"
    draft.example = #"["report","one+two"]"#
    let encoded = try #require(draft.exampleCommand(executable: "echo"))
    #expect(encoded == #"echo report one\x2Btwo"#)
    #expect(draft.test(encoded) == .matches)
    draft.example = #"["", "two words"]"#
    #expect(draft.exampleCommand(executable: "echo") == #"echo '' two\x20words"#)
    draft.example = "[]"
    #expect(draft.exampleCommand(executable: "echo") == "echo")
    draft.example = "[42]"
    #expect(draft.exampleCommand(executable: "echo") == nil)
}
