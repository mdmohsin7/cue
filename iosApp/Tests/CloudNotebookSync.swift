import Foundation

@main
enum CloudNotebookSyncCheck {
    @MainActor static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("JotringSyncTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Notebook.json")
        let book = Notebook(url: file, legacy: { [] })
        let personal = Capture(id: "local", text: "Local draft")
        try book.save(personal)
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        try book.openCloud(scope: a, importing: false)
        precondition(book.entries.isEmpty)
        try book.saveRecording(id: "clip", pressedAt: Date().timeIntervalSince1970)
        precondition(book.cloudJournal?.pending.isEmpty == true)
        try book.capture(Utterance(id: "clip", text: "Original", time: Date().timeIntervalSince1970))
        let sent = try require(book.cloudJournal?.pending["clip"])
        var edited = try require(book.entries.first)
        edited.text = "Edited during sync"
        try book.save(edited)
        try book.apply(SyncPage(cursor: 1, has_more: false, changes: [sent]), acknowledged: [sent], scope: a)
        precondition(book.entries.first?.text == edited.text && book.cloudJournal?.pending["clip"]?.text == edited.text)
        var editedUpdate = try require(book.cloudJournal?.pending["clip"])
        let localUpdate = editedUpdate
        var concurrent = localUpdate
        concurrent.text = "A concurrent edit"
        try book.apply(SyncPage(cursor: 2, has_more: false, changes: [concurrent]), acknowledged: [], scope: a)
        precondition(book.cloudJournal?.pending["clip"] == localUpdate)
        try book.delete(edited)
        let deleted = try require(book.cloudJournal?.pending["clip"])
        editedUpdate.updated_at = deleted.updated_at
        try book.apply(SyncPage(cursor: 2, has_more: false, changes: [editedUpdate]), acknowledged: [], scope: a)
        precondition(book.entries.isEmpty && book.cloudJournal?.pending["clip"] == deleted)
        try book.apply(SyncPage(cursor: 3, has_more: false, changes: [deleted]), acknowledged: [deleted], scope: a)
        precondition(book.entries.isEmpty && book.cloudJournal?.pending.isEmpty == true)
        try book.openLocal()
        precondition(book.entries == [personal])
        try book.openCloud(scope: b, importing: true)
        precondition(book.entries == [personal] && book.cloudJournal?.pending["local"]?.text == personal.text)
        let note = Utterance(id: "late", text: "Old phone recording", time: 42)
        try book.notebook(for: nil).capture(note)
        precondition(!book.entries.contains { $0.id == note.id })
        try book.openCloud(scope: a, importing: false)
        precondition(book.cloudJournal?.cursor == 3 && book.entries.isEmpty)
        try book.openLocal()
        precondition(book.entries.contains { $0.id == note.id })
        try book.openCloud(scope: a, importing: false)
        let ghost = CloudNote(id: "remote", text: "Old server", created_at: 1, updated_at: 1, deleted: false)
        try book.apply(SyncPage(cursor: 4, has_more: false, changes: [ghost]), acknowledged: [], scope: a)
        try book.save(Capture(id: "oversized", text: String(repeating: "a", count: 32769)))
        for id in ["first", "second", "third"] { try book.save(Capture(id: id, text: id)) }
        var didSplit = false, didReset = false
        let remaining = try await book.syncChanges(scope: a) { cursor, changes in
            precondition(!changes.contains { $0.id == "oversized" })
            if cursor == 4 && !didReset {
                didReset = true
                throw CloudIssue.http(409, "Restored server")
            }
            if changes.count > 1 {
                didSplit = true
                throw CloudIssue.http(413, "Smaller batch required")
            }
            return SyncPage(cursor: cursor + 1, has_more: false, changes: changes)
        }
        precondition(remaining == 1 && didReset && didSplit)
        precondition(book.cloudJournal?.pending.keys.first == "oversized")
        precondition(!book.entries.contains { $0.id == ghost.id })
        try book.importLocalNotes(scope: a)
        precondition(!book.entries.contains(personal) && book.entries.contains { $0.id == note.id })
        let adopted = try require(book.entries.first { $0.id == note.id })
        try book.delete(adopted)
        try book.openLocal()
        precondition(book.entries.isEmpty)
        try book.saveRecording(id: "unfinished", pressedAt: 12)
        try book.openCloud(scope: b, importing: true)
        try book.openCloud(scope: a, importing: true)
        try book.notebook(for: nil, recording: "unfinished").capture(Utterance(id: "unfinished", text: "Late text", time: 12))
        precondition(!book.entries.contains { $0.id == "unfinished" || $0.id == note.id })
        try book.openCloud(scope: b, importing: true)
        precondition(book.entries.contains { $0.id == "unfinished" && $0.text == "Late text" })
        precondition(book.entries.contains(personal))
        for target in [DictationTarget.iphone, .mac] {
            let id = "dictated-" + target.rawValue
            let words = Utterance(id: id, text: "Same words as a note", time: 42)
            try book.saveRecording(id: id, pressedAt: 42, target: target)
            try book.capture(words)
            try book.capture(words)
            try book.queueCapture(words, scope: b)
            precondition(!book.notes.contains { $0.id == id })
            precondition(book.dictations.filter { $0.id == id }.count == 1)
            precondition(book.cloudJournal?.pending[id] == nil && book.cloudJournal?.versions[id] == nil)
        }
        try book.openLocal()
        precondition(book.dictations.isEmpty)
        try book.openCloud(scope: b, importing: false)
        let history = try require(book.dictations.first)
        precondition(history.text == "Same words as a note")
        try book.delete(history)
        precondition(!book.dictations.contains(history) && book.cloudJournal?.pending[history.id] == nil)
        print("Passed iOS automatic notebook adoption, account isolation, offline queue, delayed capture, edit and tombstone checks.")
    }

    static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }
}
