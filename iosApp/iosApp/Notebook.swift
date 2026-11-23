import Foundation
import SwiftUI

final class Notebook: ObservableObject {
    static let shared = Notebook(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IndexVoice/Notebook.json"), legacy: olderCaptures)
    struct Archive: Codable {
        var entries: [Capture] = []
        var removedRingIDs: Set<String> = []
    }
    @Published private(set) var entries: [Capture] = []
    @Published var issue: String?
    @Published var openedReminder: String?
    private let url: URL
    private var removed = Set<String>()
    private(set) var loaded = false

    init(url: URL, legacy: () -> [Utterance]) {
        self.url = url
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url))
                entries = data.entries
                removed = data.removedRingIDs
            } else {
                var ids = Set<String>()
                let previous = legacy().filter { !$0.text.isEmpty && ids.insert($0.id).inserted }.map(Capture.init)
                try commit(previous, removed: [])
            }
            loaded = true
        } catch { issue = "Couldn’t open the notebook. Unlock your iPhone and reopen Jotring." }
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

    private func commit(_ values: [Capture], removed: Set<String>) throws {
        let ordered = values.sorted { $0.created == $1.created ? $0.id > $1.id : $0.created > $1.created }
        let data = try JSONEncoder().encode(Archive(entries: ordered, removedRingIDs: removed))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        self.removed = removed
        entries = ordered
    }

    func containsRecording(_ id: String) -> Bool {
        removed.contains(id) || entries.contains { $0.fromRing && $0.id == id }
    }

    func saveRecording(id: String, pressedAt: Double) throws {
        guard !containsRecording(id) else { return }
        var entry = Capture(Utterance(id: id, text: "", time: pressedAt))
        entry.audioOnly = true
        try save(entry)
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
        try commit(entries.filter { $0.id != item.id } + [item], removed: removed)
    }

    func delete(_ item: Capture) throws {
        guard loaded else { throw CocoaError(.fileReadUnknown) }
        try commit(entries.filter { $0.id != item.id }, removed: item.fromRing ? removed.union([item.id]) : removed)
        if item.fromRing, !item.id.isEmpty, item.id.allSatisfy({ $0.isLetter || $0.isNumber || "_-".contains($0) }) {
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
