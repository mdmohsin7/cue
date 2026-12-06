import Foundation

struct CloudNote: Codable, Equatable {
    var id: String
    var text: String
    var created_at: Int64
    var updated_at: Int64
    var deleted: Bool
    var image_description: String?
    var savedSummary: SavedNoteSummary?
    var calendar_device: String? = nil
    var capture_zone: String? = nil

    func winsTie(against other: CloudNote) -> Bool {
        if deleted != other.deleted { return deleted }
        if !text.utf16.elementsEqual(other.text.utf16) { return other.text.utf16.lexicographicallyPrecedes(text.utf16) }
        return created_at < other.created_at
    }

    var fitsServer: Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && id.utf16.count <= 192 && text.utf16.count <= 32768
    }
}

struct CloudJournal: Codable {
    var cursor = 0
    var versions: [String: Int64] = [:]
    var pending: [String: CloudNote] = [:]

    mutating func record(_ item: Capture, deleted: Bool = false, importing: Bool = false) {
        guard !item.isDictation else { return }
        guard deleted || !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || versions[item.id] != nil else { return }
        let created = max(1, Int64(item.created.timeIntervalSince1970 * 1000))
        let stamp = max(created, (versions[item.id] ?? 0) + 1, importing ? created : Int64(Date().timeIntervalSince1970 * 1000))
        let change = CloudNote(id: item.id, text: deleted ? "" : item.text, created_at: created, updated_at: stamp, deleted: deleted)
        versions[item.id] = stamp
        pending[item.id] = change
    }
}

struct CaptureReceipt: Codable { let id, question, answer: String }

struct SyncPage: Codable {
    var capture_replies: [CaptureReceipt]? = nil
    var cursor: Int
    var has_more: Bool
    var changes: [CloudNote]
}

extension Notebook {
    func openCloud(scope: String, importing: Bool) throws {
        if cloudScope != scope {
            let next = localURL.deletingLastPathComponent().appendingPathComponent("Accounts/\(scope)/Notebook.json")
            if FileManager.default.fileExists(atPath: next.path) {
                try openArchive(next, scope: scope)
            } else {
                try persist(Archive(entries: [], removedRingIDs: [], cloud: CloudJournal()), at: next, scope: scope)
            }
        }
        if importing { try importLocalNotes(scope: scope) }
    }

    // Keep edits and deletion history on the account when a phone imports its local notebook again.
    func importLocalNotes(scope: String) throws {
        guard cloudScope == scope, var journal = cloudJournal else { throw CloudIssue.noAccount }
        var guest = try localArchive()
        guard !guest.entries.isEmpty else { return }
        var owners = guest.adopted ?? [:]
        // Older versions copied guest notes when importing. Keep those copies with their existing account.
        let accounts = activeURL.deletingLastPathComponent().deletingLastPathComponent()
        var previouslyAdopted = Set<String>()
        let directories = try FileManager.default.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil)
        for directory in directories where directory.lastPathComponent != scope {
            let file = directory.appendingPathComponent("Notebook.json")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            let other = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file))
            var ids = Set(other.entries.map(\.id)).union(other.removedRingIDs)
            if let versions = other.cloud?.versions { ids.formUnion(versions.keys) }
            for id in ids where owners[id] == nil || owners[id] == directory.lastPathComponent {
                owners[id] = directory.lastPathComponent
                previouslyAdopted.insert(id)
            }
        }
        for entry in guest.entries where owners[entry.id] == nil { owners[entry.id] = scope }
        // Record ownership before the copy so a restart or account switch can safely resume it.
        if owners != guest.adopted {
            guest.adopted = owners
            try JSONEncoder().encode(guest).write(to: localURL, options: .atomic)
        }
        let assigned = guest.entries.filter { owners[$0.id] == scope }
        guard !assigned.isEmpty || !previouslyAdopted.isEmpty else { return }
        let known = Set(entries.map(\.id)).union(journal.versions.keys).union(removedRingIDs)
        let additions = assigned.filter { !known.contains($0.id) }
        for entry in additions { journal.record(entry, importing: true) }
        let recordings = Dictionary(uniqueKeysWithValues: assigned.filter(\.fromRing).map { ($0.id, $0) })
        var restoredAudio = false
        let merged = entries.map { existing -> Capture in
            guard !existing.fromRing, var recording = recordings[existing.id] else { return existing }
            recording.text = existing.text
            recording.kind = existing.kind
            recording.done = existing.done
            recording.due = existing.due
            if !existing.text.isEmpty { recording.audioOnly = nil }
            restoredAudio = true
            return recording
        }
        if !additions.isEmpty || restoredAudio {
            try persist(Archive(entries: merged + additions, removedRingIDs: removedRingIDs, cloud: journal),
                        at: activeURL, scope: scope)
        }
        guest.entries.removeAll { owners[$0.id] == scope || previouslyAdopted.contains($0.id) }
        try JSONEncoder().encode(guest).write(to: localURL, options: .atomic)
    }

    func openLocal() throws {
        guard cloudScope != nil else { return }
        try openArchive(localURL, scope: nil)
    }

    @MainActor func syncChanges(scope: String, send: (Int, [CloudNote]) async throws -> SyncPage) async throws -> Int {
        var batchSize = 100
        var blocked = Set<String>()
        var didReset = false
        while true {
            try Task.checkCancellation()
            guard cloudScope == scope, let journal = cloudJournal else { throw CancellationError() }
            let eligible = journal.pending.values.filter { $0.fitsServer && !blocked.contains($0.id) }
            let changes = Array(eligible.sorted { $0.updated_at < $1.updated_at }.prefix(batchSize))
            let page: SyncPage
            do {
                page = try await send(journal.cursor, changes)
            } catch CloudIssue.http(413, _) where !changes.isEmpty {
                if changes.count == 1 { blocked.insert(changes[0].id) }
                else { batchSize = max(1, changes.count / 2) }
                continue
            } catch CloudIssue.http(409, _) where !didReset {
                try Task.checkCancellation()
                try resetMirror(scope: scope)
                didReset = true
                continue
            }
            try Task.checkCancellation()
            try apply(page, acknowledged: changes, scope: scope)
            if !page.has_more, let pending = cloudJournal?.pending,
               !pending.values.contains(where: { $0.fitsServer && !blocked.contains($0.id) }) {
                return pending.count
            }
        }
    }

    func resetMirror(scope: String) throws {
        guard scope == cloudScope, let journal = cloudJournal else { throw CancellationError() }
        let unsent = journal.pending
        let keep = entries.compactMap { entry -> Capture? in
            if unsent[entry.id] != nil || journal.versions[entry.id] == nil { return entry }
            if entry.fromRing {
                var recording = entry
                recording.text = ""
                recording.audioOnly = true
                return recording
            }
            return nil
        }
        let reset = CloudJournal(cursor: 0, versions: unsent.mapValues(\.updated_at), pending: unsent)
        try persist(Archive(entries: keep, removedRingIDs: removedRingIDs, cloud: reset), at: activeURL, scope: scope)
    }

    func apply(_ page: SyncPage, acknowledged sent: [CloudNote], scope: String) throws {
        guard scope == cloudScope, var journal = cloudJournal else { throw CancellationError() }
        guard page.cursor >= journal.cursor, !page.has_more || page.cursor > journal.cursor else { throw CloudIssue.invalidReply }
        var byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var removedIDs = removedRingIDs
        for change in sent where journal.pending[change.id] == change {
            journal.pending.removeValue(forKey: change.id)
        }
        for change in page.changes {
            if let known = journal.versions[change.id], known > change.updated_at { continue }
            if let pending = journal.pending[change.id], pending.updated_at == change.updated_at,
               pending.winsTie(against: change) { continue }
            if !change.deleted, byID[change.id] == nil, journal.versions[change.id] == change.updated_at { continue }
            journal.pending.removeValue(forKey: change.id)
            journal.versions[change.id] = change.updated_at
            if change.deleted {
                if byID.removeValue(forKey: change.id)?.fromRing == true { removedIDs.insert(change.id) }
            } else if var existing = byID[change.id] {
                existing.imageDescription = change.image_description
                existing.savedSummary = change.savedSummary
                existing.text = change.text
                if !change.text.isEmpty { existing.audioOnly = nil }
                byID[change.id] = existing
            } else {
                byID[change.id] = Capture(id: change.id, created: Date(timeIntervalSince1970: Double(change.created_at) / 1000), text: change.text)
                byID[change.id]?.imageDescription = change.image_description
                byID[change.id]?.savedSummary = change.savedSummary
            }
        }
        journal.cursor = page.cursor
        guard journal.cursor != cloudJournal?.cursor || !sent.isEmpty || !page.changes.isEmpty else { return }
        try persist(Archive(entries: Array(byID.values), removedRingIDs: removedIDs, cloud: journal), at: activeURL, scope: scope)
    }
}
