import Foundation
import StagefrightCore
import Testing

@Test
func codexDeliveryClaimsTerminalRequestsOnceWithoutChangingTheirResults() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let thread = UUID()
    let route = CodexRoutingEnvironment(home: "/test/account", codexHome: "/test/profile")
    let interrupted = try noticeRequest(thread: thread, route: route)
    let notYetDelivered = try noticeRequest(thread: thread, route: route)
    let noOrigin = try sampleSubmission()
    let ids: (UUID, UUID)
    do {
        let store = try fixture.store()
        try store.saveBinding(sampleBinding())
        let first = try store.submit(interrupted, workingDirectoryIdentity: sampleDirectoryIdentity)
        let second = try store.submit(notYetDelivered, workingDirectoryIdentity: sampleDirectoryIdentity)
        let third = try store.submit(noOrigin, workingDirectoryIdentity: sampleDirectoryIdentity)
        ids = (first.id, second.id)
        #expect(try store.codexNoticeDelivery(for: first.id) == .pending)
        #expect(try store.claimNextCodexNotice() == nil)
        let reviewed = try store.reviewed(first.id)
        #expect(try store.approve(reviewed))
        let execution = try #require(try store.claim(reviewed))
        #expect(try store.claimNextCodexNotice() == nil)
        #expect(try store.finish(execution, with: ExecutionResult(termination: .exited(status: 0), stdout: "private output")))
        let notice = try #require(try store.claimNextCodexNotice())
        #expect(notice.requestID == first.id)
        #expect(notice.threadID == thread)
        #expect(notice.environment == route)
        #expect(notice.state == .succeeded)
        #expect(try store.codexNoticeDelivery(for: first.id) == .claimed)
        #expect(try store.deny(second.id, reason: "Private review reason"))
        #expect(try store.deny(third.id))
    }

    let restarted = try fixture.store()
    #expect(try restarted.recoverInterruptedCodexNotices() == 1)
    #expect(try restarted.codexNoticeDelivery(for: ids.0) == .interrupted)
    let queued = try #require(try restarted.claimNextCodexNotice())
    #expect(queued.state == .denied)
    #expect(queued.requestID == ids.1)
    #expect(try restarted.finishCodexNotice(queued, attempt: .queued))
    #expect(try restarted.codexNoticeDelivery(for: ids.1) == .queued)
    #expect(try restarted.claimNextCodexNotice() == nil)
    #expect(try restarted.result(receipt: interrupted.receipt).completion == .execution(
        ExecutionResult(termination: .exited(status: 0), stdout: "private output")
    ))
    #expect(try restarted.result(receipt: notYetDelivered.receipt).completion == .denied(reason: "Private review reason"))
    #expect(try restarted.result(receipt: noOrigin.receipt).state == .denied)
    #expect(try restarted.recoverInterruptedCodexNotices() == 0)
}

@Test
func receiptCannotBeReusedWithADifferentCodexProfile() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let thread = UUID()
    let original = try noticeRequest(thread: thread, route: CodexRoutingEnvironment(home: "/account", codexHome: "/first"))
    let first = try store.submit(original, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(try store.existingSubmission(original) == first)
    let altered = try noticeRequest(
        thread: thread, route: CodexRoutingEnvironment(home: "/account", codexHome: "/second"), receipt: original.receipt
    )
    #expect(throws: RequestStoreError.receiptConflict) { try store.existingSubmission(altered) }
}

private func noticeRequest(thread: UUID, route: CodexRoutingEnvironment, receipt: String? = nil) throws -> SubmitRequest {
    SubmitRequest(
        binding: "demo", arguments: ["unchanged"], directory: "/tmp", reason: "Review this request",
        receipt: try receipt ?? RequestReceipt.generate(), codexThreadID: thread, codexEnvironment: route
    )
}
