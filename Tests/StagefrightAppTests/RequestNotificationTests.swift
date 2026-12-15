import Foundation
@testable import StagefrightApp
import StagefrightCore
import Testing
import UserNotifications

@Test @MainActor func onlyNewPendingRequestsNotifyAfterPermissionAndOptIn() async throws {
    let suite = "Stagefright.NotificationTests.\(UUID())"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    var sent: [UUID] = []
    var removed: [UUID] = []
    var cleared = false
    var status = UNAuthorizationStatus.denied
    func makeNotifications() -> RequestNotifications {
        RequestNotifications(preferences: preferences, authorize: { status == .authorized }, permission: { status },
                             deliver: { sent.append($0) }, withdraw: { removed.append($0) }, withdrawAll: { cleared = true })
    }
    let notifications = makeNotifications()
    let id = UUID()
    await notifications.receive(.submitted(id)) { true }
    await notifications.setEnabled(true)
    #expect(notifications.denied)
    #expect(!notifications.enabled)
    await notifications.receive(.submitted(id)) { true }
    status = .authorized
    await notifications.setEnabled(true)
    let reopened = makeNotifications()
    #expect(reopened.enabled)
    await reopened.receive(.recoveredExecutions) { true }
    await reopened.receive(.submitted(UUID())) { false }
    await reopened.receive(.submitted(id)) { true }
    await reopened.receive(.stateChanged(id)) { false }
    await reopened.setEnabled(false)
    await reopened.receive(.submitted(UUID())) { true }
    #expect(sent == [id])
    #expect(removed == [id])
    #expect(cleared)
    #expect(!makeNotifications().enabled)
}

@Test @MainActor func revokedPermissionAndTransientFailuresRecoverWithoutAnotherOptIn() async throws {
    let suite = "Stagefright.NotificationTests.\(UUID())"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    var status = UNAuthorizationStatus.authorized
    var fail = true
    var attempts: [UUID] = []
    let notifications = RequestNotifications(preferences: preferences, authorize: { true }, permission: { status },
                                             deliver: { id in
                                                 attempts.append(id)
                                                 if fail { throw CocoaError(.fileWriteUnknown) }
                                             }, withdraw: { _ in }, withdrawAll: {})
    await notifications.setEnabled(true)
    status = .denied
    await notifications.receive(.submitted(UUID())) { true }
    #expect(notifications.denied)
    #expect(notifications.enabled)
    #expect(attempts.isEmpty)
    status = .authorized
    let retry = UUID()
    await notifications.receive(.submitted(retry)) { true }
    #expect(notifications.error != nil)
    fail = false
    let fresh = UUID()
    await notifications.receive(.submitted(fresh)) { true }
    #expect(attempts == [retry, fresh])
    #expect(notifications.error == nil)
    let request = RequestNotifications.makeRequest(fresh)
    #expect(request.identifier == fresh.uuidString)
    #expect(request.content.title == "New Stagefright request")
    #expect(request.content.body == "Open the inbox to review it.")
    #expect(request.content.userInfo.isEmpty)
}
