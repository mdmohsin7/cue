import EventKit
import Foundation
import UIKit

struct CaptureCalendarEvent: Decodable {
    let key, title, zone, device: String
    let start, end: Int64
    let all_day, saved: Bool
    let location: String?

    var displayDate: String {
        let formatter = DateFormatter()
        formatter.timeZone = all_day ? TimeZone(secondsFromGMT: 0) : TimeZone(identifier: zone)
        formatter.locale = .autoupdatingCurrent
        let date = Date(timeIntervalSince1970: Double(start) / 1000)
        let otherZone = !all_day && formatter.timeZone.secondsFromGMT(for: date) != TimeZone.current.secondsFromGMT(for: date)
        formatter.setLocalizedDateFormatFromTemplate(all_day ? "EEE MMM d y" : (otherZone ? "EEE MMM d y jm z" : "EEE MMM d y jm"))
        let day = formatter.string(from: date)
        return all_day ? day + " · " + String(localized: "All day") : day
    }
}

enum CaptureCalendar {
    static let device: String = {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "cue.calendar.installation") { return existing }
        let id = UUID().uuidString
        defaults.set(id, forKey: "cue.calendar.installation")
        return id
    }()

    enum Access { case available, enabled, denied, restricted }
    static var access: Access {
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(iOS 17, *), status == .writeOnly || status == .fullAccess { return .enabled }
        switch status {
        case .notDetermined: return .available
        case .authorized: return .enabled
        case .restricted: return .restricted
        default: return .denied
        }
    }

    @MainActor static func requestAccess() async throws {
        guard access == .available else { return }
        let store = EKEventStore()
        if #available(iOS 17, *) { _ = try await store.requestWriteOnlyAccessToEvents() }
        else { _ = try await store.requestAccess(to: .event) }
    }

    @MainActor static func save(_ plan: CaptureCalendarEvent, scope: String) async throws {
        guard plan.device == device else { throw problem("Open Cue on the phone that recorded this event.") }
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("CalendarWrites").appendingPathComponent(scope)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appendingPathComponent(Data(plan.key.utf8).map { String(format: "%02x", $0) }.joined())
        func alreadySaved() throws -> Bool {
            guard FileManager.default.fileExists(atPath: marker.path) else { return false }
            if try Data(contentsOf: marker) == Data("saved".utf8) { return true }
            throw problem("Calendar was interrupted during the save. Check Calendar before adding this event manually.")
        }
        if try alreadySaved() { return }
        let store = EKEventStore()
        guard access == .enabled else { throw problem("Calendar access is off.") }
        guard let calendar = store.defaultCalendarForNewEvents, let zone = TimeZone(identifier: plan.zone)
        else { throw problem("Choose a writable default calendar on this iPhone, then retry.") }
        guard JotringAccount.shared.session?.scope == scope else { throw CancellationError() }
        if try alreadySaved() { return }
        func date(_ ms: Int64) -> Date {
            let value = Date(timeIntervalSince1970: Double(ms) / 1000)
            guard plan.all_day else { return value }
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            var local = utc
            local.timeZone = zone
            return local.date(from: utc.dateComponents([.year,.month,.day], from: value)) ?? value
        }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = plan.title
        event.location = plan.location
        event.timeZone = zone
        event.isAllDay = plan.all_day
        event.startDate = date(plan.start)
        event.endDate = date(plan.end)
        // With write-only access a committed event cannot be queried after a crash.
        try Data("saving".utf8).write(to: marker, options: .atomic)
        do { try store.save(event, span: .thisEvent) }
        catch { try FileManager.default.removeItem(at: marker); throw error }
        try Data("saved".utf8).write(to: marker, options: .atomic)
    }

    static func problem(_ text: String) -> NSError {
        NSError(domain: "CueCalendar", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
