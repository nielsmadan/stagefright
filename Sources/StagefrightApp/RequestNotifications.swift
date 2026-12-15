import AppKit
import Observation
import StagefrightCore
import SwiftUI
import UserNotifications

@MainActor
@Observable
final class RequestNotifications {
    private static let preferenceKey = "notifyOnNewRequests"
    private let preferences: UserDefaults
    private let authorize: () async throws -> Bool
    private let permission: () async -> UNAuthorizationStatus
    private let deliver: (UUID) async throws -> Void
    private let withdraw: (UUID) -> Void
    private let withdrawAll: () -> Void

    private(set) var enabled: Bool
    private(set) var changing = false
    private(set) var authorization: UNAuthorizationStatus?
    var denied: Bool { authorization == .denied }
    private(set) var error: String?

    convenience init() {
        self.init(preferences: .standard, authorize: {
            try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        }, permission: {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }, deliver: { id in
            try await UNUserNotificationCenter.current().add(Self.makeRequest(id))
        }, withdraw: { id in
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [id.uuidString])
            center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
        }, withdrawAll: {
            let center = UNUserNotificationCenter.current()
            center.removeAllPendingNotificationRequests()
            center.removeAllDeliveredNotifications()
        })
    }

    static func makeRequest(_ id: UUID) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "New Stagefright request"
        content.body = "Open the inbox to review it."
        return UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil)
    }

    init(preferences: UserDefaults, authorize: @escaping () async throws -> Bool,
         permission: @escaping () async -> UNAuthorizationStatus, deliver: @escaping (UUID) async throws -> Void,
         withdraw: @escaping (UUID) -> Void, withdrawAll: @escaping () -> Void) {
        self.preferences = preferences
        self.authorize = authorize
        self.permission = permission
        self.deliver = deliver
        self.withdraw = withdraw
        self.withdrawAll = withdrawAll
        self.enabled = preferences.bool(forKey: Self.preferenceKey)
    }

    func setEnabled(_ value: Bool) async {
        guard !changing else { return }
        changing = true
        defer { changing = false }
        error = nil
        do {
            if value {
                guard try await authorize() else {
                    authorization = .denied
                    return
                }
                authorization = .authorized
            }
            if !value { withdrawAll() }
            enabled = value
            preferences.set(value, forKey: Self.preferenceKey)
        } catch {
            self.error = "Could not request notification permission. Try again."
        }
    }

    func refreshPermission() async {
        authorization = await permission()
    }

    func receive(_ change: RequestStoreChange, isPending: () -> Bool) async {
        guard enabled else { return }
        switch change {
        case .submitted(let id):
            let status = await permission()
            authorization = status
            guard enabled, status == .authorized || status == .provisional, isPending() else { return }
            do {
                try await deliver(id)
                error = nil
                if !enabled || !isPending() { withdraw(id) }
            } catch {
                if enabled { self.error = "Could not deliver a notification. Your request is in the inbox." }
            }
        case .stateChanged(let id):
            if !isPending() { withdraw(id) }
        case .bindingsChanged, .recoveredExecutions, .scoresChanged, .rulesChanged:
            break
        }
    }
}

struct RequestNotificationSettings: View {
    let notifications: RequestNotifications

    var body: some View {
        Form {
            Toggle("Notify me when a new request arrives", isOn: Binding(
                get: { notifications.enabled },
                set: { value in Task { await notifications.setEnabled(value) } }
            ))
            .disabled(notifications.changing)
            if notifications.denied {
                Text("Allow notifications for Stagefright in System Settings → Notifications.")
            }
            if notifications.enabled, notifications.authorization == .notDetermined {
                Text("Turn request notifications off and on to request macOS permission again.")
            }
            if let error = notifications.error { Text(error).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .task { await notifications.refreshPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notifications.refreshPermission() }
        }
    }
}
