import Foundation
import ImageIO
import UniformTypeIdentifiers

// Set JOTRING_TEST_URL and provide three disposable sessions on stdin for the HTTP checks.
@main enum AccountSyncChecks {
    static func main() async throws {
        let original = AccountNote(id: "note", text: "First version", created_at: 1, updated_at: 1, deleted: false)
        var mirror = DeskMirror()
        mirror.notes[original.id] = original
        mirror.pending[original.id] = original
        mirror.edit(id: original.id, text: "Edited during upload", deleted: false)
        try mirror.apply(SyncPage(changes: [original], cursor: 1, has_more: false), sent: [original])
        precondition(mirror.pending[original.id]?.text == "Edited during upload")
        let pending = mirror.pending[original.id]!
        try mirror.apply(SyncPage(changes: [pending], cursor: 2, has_more: false), sent: [pending])
        precondition(mirror.pending.isEmpty)
        var removed = pending
        removed.deleted = true
        removed.text = ""
        try mirror.apply(SyncPage(changes: [removed], cursor: 3, has_more: false), sent: [])
        try mirror.apply(SyncPage(changes: [pending], cursor: 4, has_more: false), sent: [])
        precondition(mirror.notes[original.id]?.deleted == true)
        var tied = original
        tied.text = "Zebra"
        var rival = tied
        rival.text = "Zorro"
        var equalClock = DeskMirror(notes: [tied.id:tied], pending: [tied.id:tied])
        try equalClock.apply(SyncPage(changes: [rival], cursor: 1, has_more: false), sent: [])
        precondition(equalClock.notes[tied.id] == rival && equalClock.pending.isEmpty)
        let disk = try JSONDecoder().decode(DeskMirror.self, from: JSONEncoder().encode(mirror))
        precondition(disk.notes == mirror.notes && disk.cursor == 4)
        do {
            try mirror.apply(SyncPage(changes: [], cursor: 4, has_more: true), sent: [])
            preconditionFailure("Non-advancing cursor accepted")
        } catch AccountError.message {}
        for bad in ["http://example.org", "https://someone@example.org", "https://example.org/?secret=x", "https://example.convex.cloud"] {
            precondition((try? DeskAccountAPI.server(bad)) == nil)
        }
        print("Mac merge, tombstone, persistence, cursor and endpoint checks passed.")
        guard let address = ProcessInfo.processInfo.environment["JOTRING_TEST_URL"] else { return }
        let api = DeskAccountAPI()
        let url = try DeskAccountAPI.server(address)
        guard ["localhost", "127.0.0.1", "[::1]"].contains(url.host ?? "") else {
            throw AccountError.message("Use a disposable loopback deployment.")
        }
        let sessions = try JSONDecoder().decode([AccountSession].self, from: FileHandle.standardInput.readDataToEndOfFile())
        guard sessions.count == 3, sessions.allSatisfy({ $0.server == url }),
              sessions[0].user == sessions[1].user, sessions[0].user != sessions[2].user else {
            throw AccountError.message("Expected two sessions for one user and one for another on the test server.")
        }
        let (owner, second, stranger) = (sessions[0], sessions[1], sessions[2])
        var note = AccountNote(id: UUID().uuidString, text: "The workshop meets at Juniper Bay.", created_at: 1000, updated_at: 1000, deleted: false)
        _ = try await api.sync(owner, cursor: 0, changes: [note])
        let pulled = try await api.sync(second, cursor: 0, changes: [])
        precondition(pulled.changes.contains(note))
        let recall = try await api.recall("Where does the workshop meet?", account: second)
        precondition(recall.sources.contains { $0.id == note.id })
        let unrelated = try await api.sync(stranger, cursor: 0, changes: [])
        precondition(unrelated.changes.isEmpty)
        let noMatch = try await api.recall("Juniper Bay workshop", account: stranger)
        precondition(noMatch.sources.isEmpty)
        note.text = "Workshop moved to Willow Lake."
        note.updated_at += 1
        _ = try await api.sync(second, cursor: pulled.cursor, changes: [note])
        let edited = try await api.sync(owner, cursor: pulled.cursor, changes: [])
        precondition(edited.changes.contains(note))
        note.text = ""
        note.deleted = true
        note.updated_at += 1
        _ = try await api.sync(owner, cursor: edited.cursor, changes: [note])
        let deleted = try await api.sync(second, cursor: edited.cursor, changes: [])
        precondition(deleted.changes.contains(note))
        let imageID = "saved-image-" + UUID().uuidString
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(imageID + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let context = CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
        let output = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(output))
        var imageNote = AccountNote(id: imageID, text: "Test capture", created_at: 1000, updated_at: 1000, deleted: false)
        _ = try await api.sync(owner, cursor: 0, changes: [imageNote])
        try await api.uploadWindowImage(file, id: imageID, account: owner)
        let jpeg = try await api.windowImage(imageID, account: second)
        let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
        precondition(CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString)
        precondition(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width == 32)
        imageNote.deleted = true
        imageNote.updated_at += 1
        imageNote.text = ""
        _ = try await api.sync(owner, cursor: 0, changes: [imageNote])
        print("Native Mac capture encoded, uploaded and decoded from another session.")
        #if JOTRING_MAC_CHECK
        try await checkIndependentUploads(owner: owner, second: second, png: Data(contentsOf: file))
        #endif
        try await api.signOut(owner)
        do {
            _ = try await api.sync(owner, cursor: 0, changes: [])
            preconditionFailure("Revoked token accepted")
        } catch AccountError.expired {}
        try await api.signOut(second)
        try await api.signOut(stranger)
        print("Mac native HTTP session, edit, delete, sourced Recall, isolation and revocation passed.")
    }
    #if JOTRING_MAC_CHECK
    @MainActor static func checkIndependentUploads(owner: AccountSession, second: AccountSession, png: Data) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try DeskAccount(root: root, session: owner)
        let missing = "saved-image-00000000-0000-0000-0000-000000000001"
        precondition(account.save(id: missing, text: "Missing image", uploadImage: true))
        var capture = MacCapture(title: "Available image", source: "Fixture")
        capture.windowPNG = png
        let valid = try account.saveCapture(capture)
        await account.sync()
        precondition(account.mirror.imageUploads == [missing])
        precondition(account.mirror.imageRetries?[missing]?.failures == 1)
        precondition(account.mirror.lastLocalCaptureID == valid)
        let received = try await DeskAccountAPI().windowImage(valid, account: second)
        precondition(!received.isEmpty)
        let restored = try DeskAccount(root: root, session: owner)
        precondition(restored.mirror.imageRetries?[missing]?.retryAfter == account.mirror.imageRetries?[missing]?.retryAfter)
        print("A missing screenshot retained its retry across relaunch while the next capture uploaded.")
    }
    #endif

}
