import Foundation
import SwiftUI

final class Notebook: ObservableObject {
    static let shared = Notebook(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IndexVoice/Notebook.json"), legacy: olderCaptures, restoreAccount: true)
    struct Archive: Codable {
        var entries: [Capture] = []
        var removedRingIDs: Set<String> = []
        var cloud: CloudJournal? = nil
        var adopted: [String: String]? = nil
    }
    @Published private(set) var entries: [Capture] = []
    var notes: [Capture] { entries.filter { !$0.isDictation } }
    var dictations: [Capture] { entries.filter(\.isDictation) }
    @Published var issue: String?
    @Published var openedReminder: String?
    let localURL: URL
    private(set) var activeURL: URL
    private(set) var cloudScope: String?
    private(set) var cloudJournal: CloudJournal?
    var removedRingIDs: Set<String> { removed }

    private var removed = Set<String>()
    private var adopted: [String: String]?
    private(set) var loaded = false

    init(url: URL, legacy: () -> [Utterance], restoreAccount: Bool = false) {
        self.localURL = url
        self.activeURL = url
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
                entries = data.entries
                removed = data.removedRingIDs
                adopted = data.adopted
            } else {
                var ids = Set<String>()
                let previous = legacy().filter { !$0.text.isEmpty && ids.insert($0.id).inserted }.map(Capture.init)
                try persist(Archive(entries: previous), at: url, scope: nil)
            }
            loaded = true
            if restoreAccount, let account = CloudSession.read() {
                try openCloud(scope: account.scope, importing: true)
            }
        } catch { loaded = false; issue = "Couldn’t open the notebook. Unlock your iPhone and reopen Cue." }
    }

    private init(localURL: URL, archiveURL: URL, scope: String?) throws {
        self.localURL = localURL
        self.activeURL = archiveURL
        try openArchive(archiveURL, scope: scope)
    }

    func notebook(for requestedScope: String?, recording id: String? = nil) throws -> Notebook {
        var scope = requestedScope
        if scope == nil, let id { scope = try localArchive().adopted?[id] }

        if scope == cloudScope { return self }
        let url: URL
        if let scope {
            guard scope.count == 64, scope.allSatisfy({ $0.isHexDigit }) else { throw CloudIssue.invalidReply }
            url = localURL.deletingLastPathComponent().appendingPathComponent("Accounts/\(scope)/Notebook.json")
        } else { url = localURL }
        return try Notebook(localURL: localURL, archiveURL: url, scope: scope)
    }

    private static func olderCaptures() -> [Utterance] {
        let prefs = UserDefaults.standard
        let decoder = JSONDecoder()
        var notes = prefs.data(forKey: "voice.deepgramResults").flatMap { try? decoder.decode([Utterance].self, from: $0) } ?? []
        if let data = prefs.data(forKey: "voice.latestTranscript"), let note = try? decoder.decode(Utterance.self, from: data) { notes.append(note) }
        let group = "group." + (Bundle.main.bundleIdentifier ?? "") + ".dictation"
        if let inbox = UserDefaults(suiteName: group) {
            for (key, value) in inbox.dictionaryRepresentation() where key.hasPrefix("voice.out.") {
                if let data = value as? Data, let note = try? decoder.decode(Utterance.self, from: data) { notes.append(note) }
            }
        }
        return notes
    }

    func localArchive() throws -> Archive {
        try JSONDecoder().decode(Archive.self, from: Data(contentsOf: localURL))
    }

    func openArchive(_ url: URL, scope: String?) throws {
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
        install(archive, at: url, scope: scope)
    }

    private func install(_ archive: Archive, at url: URL, scope: String?) {
        activeURL = url
        cloudScope = scope
        cloudJournal = archive.cloud
        removed = archive.removedRingIDs
        adopted = archive.adopted
        entries = archive.entries.sorted { $0.created == $1.created ? $0.id > $1.id : $0.created > $1.created }
        loaded = true
    }

    func persist(_ archive: Archive, at url: URL, scope: String?) throws {
        let data = try JSONEncoder().encode(archive)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        install(archive, at: url, scope: scope)
    }

    private func commit(_ values: [Capture], removed: Set<String>, change: Capture, deleted: Bool = false) throws {
        var journal = cloudJournal
        journal?.record(change, deleted: deleted)
        try persist(Archive(entries: values, removedRingIDs: removed, cloud: journal, adopted: adopted), at: activeURL, scope: cloudScope)
        if journal != nil { NotificationCenter.default.post(name: .jotringCloudChanged, object: nil) }
    }

    func containsRecording(_ id: String) -> Bool {
        removed.contains(id) || entries.contains { $0.fromRing && $0.id == id }
    }

    func saveRecording(id: String, pressedAt: Double, target: DictationTarget? = nil) throws {
        guard !containsRecording(id) else { return }
        var entry = Capture(Utterance(id: id, text: "", time: pressedAt))
        entry.dictationTarget = target
        entry.audioOnly = true
        try save(entry)
    }

    func queueCapture(_ note: Utterance, scope: String) throws {
        guard var journal = cloudJournal, cloudScope == scope,
              let entry = entries.first(where: { !$0.isDictation && $0.id == note.id && $0.text == note.text }) else { return }
        journal.record(entry)
        journal.pending[note.id]?.calendar_device = CaptureCalendar.device
        journal.pending[note.id]?.capture_zone = TimeZone.current.identifier
        try persist(Archive(entries: entries, removedRingIDs: removed, cloud: journal, adopted: adopted), at: activeURL, scope: scope)
        NotificationCenter.default.post(name: .jotringCloudChanged, object: nil)
    }

    func finishedRecording(_ id: String) -> Bool {
        removed.contains(id) || entries.contains { $0.id == id && $0.fromRing && $0.audioOnly != true }
    }

    func capture(_ note: Utterance) throws {
        guard !finishedRecording(note.id) else { return }
        if var entry = entries.first(where: { $0.id == note.id }) {
            if entry.text.isEmpty { entry.text = note.text }
            entry.audioOnly = nil
            try save(entry)
        } else {
            try save(Capture(note))
        }
    }

    func save(_ item: Capture) throws {
        guard loaded else { throw CocoaError(.fileReadUnknown) }
        try commit(entries.filter { $0.id != item.id } + [item], removed: removed, change: item)
    }

    private func otherLibraryHasRecording(_ id: String) -> Bool {
        let accounts = localURL.deletingLastPathComponent().appendingPathComponent("Accounts")
        var archives = [localURL]
        if FileManager.default.fileExists(atPath: accounts.path) {
            guard let folders = try? FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil) else { return true }
            archives += folders.map { $0.appendingPathComponent("Notebook.json") }
        }
        for url in archives where url.standardizedFileURL != activeURL.standardizedFileURL {
            guard let data = try? Data(contentsOf: url), let archive = try? JSONDecoder().decode(Archive.self, from: data) else { return true }
            if archive.entries.contains(where: { $0.id == id && $0.fromRing }) { return true }
        }
        return false
    }

    func delete(_ item: Capture) throws {
        guard loaded else { throw CocoaError(.fileReadUnknown) }
        try commit(entries.filter { $0.id != item.id }, removed: item.fromRing ? removed.union([item.id]) : removed, change: item, deleted: true)
        if item.fromRing, !otherLibraryHasRecording(item.id), !item.id.isEmpty, item.id.allSatisfy({ $0.isLetter || $0.isNumber || "_-".contains($0) }) {
            let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("IndexVoiceAudio").appendingPathComponent(item.id + ".wav")
            try? FileManager.default.removeItem(at: file)
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            for version in ["JotringSpeechV1", "JotringSpeechV2", "JotringTranscriptionV1"] {
                try? FileManager.default.removeItem(at: cache.appendingPathComponent(version).appendingPathComponent(file.lastPathComponent))
            }
        }
    }
}
