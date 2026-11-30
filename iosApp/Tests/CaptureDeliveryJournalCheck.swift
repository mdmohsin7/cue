import Foundation

@main
enum CaptureDeliveryJournalCheck {
    static func main() {
        let suite = "jotring-delivery-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = CaptureDeliveryJournal(scope: "personal", defaults: defaults)
        let other = CaptureDeliveryJournal(scope: "other", defaults: defaults)
        phone.track("clip-1")
        let first = phone.pending["clip-1"]!
        for _ in 0..<100 {
            precondition(CaptureDeliveryJournal.shouldKeepChecking(state: "failed", retryScheduled: true, hasReceipt: false))
        }
        let reopened = CaptureDeliveryJournal(scope: "personal", defaults: UserDefaults(suiteName: suite)!)
        precondition(reopened.pending["clip-1"] == first && other.pending.isEmpty)
        reopened.track("clip-1", newAttempt: true)
        reopened.finish("clip-1", attempt: first)
        let second = reopened.pending["clip-1"]!
        precondition(second != first)
        precondition(reopened.takeReceipt("created"))
        precondition(!phone.takeReceipt("created"))
        precondition(other.takeReceipt("created"))
        precondition(!CaptureDeliveryJournal.shouldKeepChecking(state: "done", retryScheduled: nil, hasReceipt: true))
        precondition(!CaptureDeliveryJournal.shouldKeepChecking(state: "failed", retryScheduled: false, hasReceipt: false))
        reopened.finish("clip-1", attempt: second)
        precondition(phone.pending.isEmpty)
        print("Delayed receipt, relaunch, account isolation, stale poll, and duplicate delivery checks passed.")
    }
}
