import Foundation

/// Only identifiers are stored here. The server owns the transcript and the result.
struct CaptureDeliveryJournal {
    let scope: String
    var defaults = UserDefaults.standard

    private var prefix: String { "jotring.captureDelivery." + scope + "." }
    var pending: [String: String] {
        defaults.dictionary(forKey: prefix + "pending") as? [String: String] ?? [:]
    }

    func track(_ id: String, newAttempt: Bool = false) {
        var requests = pending
        guard requests[id] == nil || newAttempt else { return }
        requests[id] = UUID().uuidString
        defaults.set(requests, forKey: prefix + "pending")
    }

    func finish(_ id: String, attempt: String) {
        var requests = pending
        guard requests[id] == attempt else { return }
        requests.removeValue(forKey: id)
        defaults.set(requests, forKey: prefix + "pending")
    }

    func takeReceipt(_ id: String) -> Bool {
        let key = prefix + "received." + id
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        return true
    }

    static func shouldKeepChecking(state: String, retryScheduled: Bool?, hasReceipt: Bool) -> Bool {
        state == "pending" || (state == "failed" && !hasReceipt && retryScheduled != false)
    }
}
