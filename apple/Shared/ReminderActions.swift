import Foundation
import UserNotifications

enum ReminderActions {
    static let category = "jotring.reminder.actions"
    static let done = category + ".done"
    static let snooze = category + ".snooze"

    static func register() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            let actions = [
                UNNotificationAction(identifier: done, title: "Done", options: []),
                UNNotificationAction(identifier: snooze, title: "In 15 minutes", options: [])
            ]
            let reminder = UNNotificationCategory(identifier: category, actions: actions, intentIdentifiers: [], options: [])
            center.setNotificationCategories(Set(existing.filter { $0.identifier != category }).union([reminder]))
        }
    }

    struct Change: Encodable {
        let id: String
        let expectedDue: Int64
        let action: String
        let snoozeUntil: Int64?
    }

    static func change(_ response: UNNotificationResponse, prefix: String) -> Change? {
        let request = response.notification.request
        guard request.identifier.hasPrefix(prefix),
              request.content.categoryIdentifier == category,
              let due = request.content.userInfo["due"] as? NSNumber,
              [done, snooze].contains(response.actionIdentifier) else { return nil }
        let id = String(request.identifier.dropFirst(prefix.count))
        guard !id.isEmpty else { return nil }
        let later = response.actionIdentifier == snooze
        return Change(id: id, expectedDue: due.int64Value, action: later ? "snooze" : "done",
                      snoozeUntil: later ? Int64(Date.now.addingTimeInterval(900).timeIntervalSince1970 * 1000) : nil)
    }

    struct Receipt: Decodable {
        let applied: Bool
        let expired: Bool?
    }

    // A confirmed snooze must still ring if the subsequent notebook refresh loses connectivity.
    static func apply(_ receipt: Receipt, change: Change, to request: UNNotificationRequest) async {
        if receipt.expired == true { await showFailure(request); return }
        guard receipt.applied, let due = change.snoozeUntil,
              let content = request.content.mutableCopy() as? UNMutableNotificationContent else { return }
        content.userInfo["due"] = due
        if let title = content.userInfo["reminderTitle"] as? String { content.title = title }
        let delay = Double(due) / 1000 - Date.now.timeIntervalSince1970
        let next = UNNotificationRequest(identifier: request.identifier, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false))
        try? await UNUserNotificationCenter.current().add(next)
    }

    static func showFailure(_ request: UNNotificationRequest) async {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else { return }
        if content.userInfo["reminderTitle"] == nil { content.userInfo["reminderTitle"] = content.title }
        content.title = "Couldn’t update reminder"
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: request.identifier, content: content, trigger: nil))
    }

    static func obsolete(_ delivered: [UNNotification], prefix: String, active: [String: Int64]) -> [String] {
        delivered.compactMap {
            let request = $0.request
            guard request.identifier.hasPrefix(prefix) else { return nil }
            let id = String(request.identifier.dropFirst(prefix.count))
            guard let due = active[id], (request.content.userInfo["due"] as? NSNumber)?.int64Value == due else { return request.identifier }
            return nil
        }
    }
}
