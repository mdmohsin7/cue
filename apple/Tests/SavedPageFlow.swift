import AppKit
import CryptoKit
import Network
import ScreenCaptureKit

/// The phone packets use the real encrypted transport. All notes and receipts are disposable.
@main struct SavedPageFlow {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let web = URL(string: "https://example.org/article?q=one#two")!
        let page = SavedPage(title: "An article", url: web, excerpt: "First line\nSecond line", annotation: "For my talk")
        let restoredPage = SavedPage(id: "web-fixture", text: page.text)!
        precondition(restoredPage.url == web && restoredPage.excerpt == page.excerpt && restoredPage.annotation == page.annotation)
        precondition(SavedPage(id: "ordinary-note", text: page.text) == nil)
        precondition(SavedPage(id: "web-local", text: "Title\nfile:///tmp/local") == nil)
        let phoneID = UUID()
        var annotation = PageAnnotationOffer(noteID: "web-fixture", phone: phoneID, opened: 100)
        precondition(annotation.accepts(111, from: phoneID) && !annotation.accepts(113, from: phoneID))
        precondition(!annotation.accepts(99, from: phoneID) && !annotation.accepts(111, from: UUID()))
        annotation.press = 111
        precondition(annotation.accepts(111, from: phoneID) && !annotation.accepts(110, from: phoneID))
        print("Saved page format and annotation gesture bounds passed.")
        let suite = "jotring.web.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "pairedReceiver")
        var port = NWEndpoint.Port(rawValue: UInt16.random(in: 50000...58999))!
        let inbox = Inbox(defaults: defaults, port: port)
        var key = Envelope.key(inbox.token)!
        let phone = UUID()
        let controls = inbox.ringControls
        let appID = "test.editor"
        func effective() -> [RingActionKind] { controls.actions(for: appID, name: "Editor").actions.map(\.kind) }
        precondition(effective() == [.preset(.savePage)] && controls.bindings.isEmpty)
        controls.save(app: appID, name: "Editor", action: RingAction(kind: .preset(.find)))
        precondition(effective() == [.preset(.find), .preset(.savePage)])
        let explicitSave = RingAction(kind: .preset(.savePage))
        controls.save(app: appID, name: "Editor", action: explicitSave)
        precondition(effective() == [.preset(.find), .preset(.savePage)])
        controls.makeFirst(appID, action: explicitSave.id)
        precondition(effective() == [.preset(.savePage), .preset(.find)])
        let clip = try MacCapture.clipping(app: "TextEdit", window: "Draft", document: nil, selection: " selected words ")
        precondition(clip.text == "Draft\nFrom TextEdit\n\nSelected text\n> selected words")
        var chat = SavedCaptureNote(title: "Experiment design", source: "ChatGPT", url: web,
                                    excerpt: "Selected text\n\nYour note\nThis is still quoted.")
        chat.annotation = "> My comment\n\nYour note\nMy second paragraph."
        let decoded = SavedCaptureNote(id: "saved-fixture", text: chat.text)!
        precondition(decoded.source == "ChatGPT" && decoded.title == chat.title && decoded.url == web &&
                     decoded.annotation == chat.annotation && decoded.excerpt == chat.excerpt)
        let legacy = SavedCaptureNote(id: "clip-older", text: "Chat title\nChatGPT\n\nQuote\n\nComment")!
        precondition(legacy.legacyBody && legacy.source == "ChatGPT" && legacy.excerpt == "Quote\n\nComment")
        let oldPage = SavedCaptureNote(id: "web-older", text: page.text)!
        precondition(oldPage.annotation == page.annotation && oldPage.excerpt == page.excerpt)
        let document = try MacCapture.clipping(app: "Preview", window: nil, document: "file:///private/Test.pdf", selection: "")
        precondition(document.text == "Test.pdf\nFrom Preview")
        precondition((try? MacCapture.clipping(app: "Editor", window: "Editor", document: nil, selection: "")) == nil)
        print("Global action, existing overrides, legacy assignments and native clippings passed.")
        var pages: [String: String] = [:]
        controls.annotatePage = { id, words, _ in
            pages[id, default: ""] += words
            return .added
        }
        func exchange(_ data: [String: Any], from sender: UUID) async throws -> Data {
            var object = data
            object["phone"] = ["id": sender.uuidString, "platform": "ios", "name": "Test phone"]
            let body = try JSONSerialization.data(withJSONObject: object)
            let reply: Data? = await withCheckedContinuation { continuation in
                MacExchange.send(body, to: .hostPort(host: "127.0.0.1", port: port), key: key) { continuation.resume(returning: $0) }
            }
            guard let reply else { throw CocoaError(.fileReadUnknown) }
            return reply
        }

        try await Task.sleep(nanoseconds: 150_000_000)
        controls.showsEdge = true
        controls.hasRingPhone = true
        try await Task.sleep(nanoseconds: 250_000_000)
        guard let edge = NSApp.windows.first(where: { $0.identifier?.rawValue == "JotringRingEdge" && $0.isVisible }) else {
            fatalError("The edge tab did not appear")
        }
        let anchor = edge.frame
        let contentView = edge.contentView
        let observed = Date().timeIntervalSince1970
        let preview: [String: Any] = ["type":"ring.activity", "observed":observed]
        func accepted(_ data: Data) throws -> Bool { try JSONDecoder().decode(Bool.self, from: data) }
        let unknown = try await exchange(preview, from: UUID())
        precondition(try! !accepted(unknown))
        _ = try await exchange(["challenge": UUID().uuidString, "ringControlsEnabled":true], from: phone)
        let firstPreview = try await exchange(preview, from: phone)
        precondition(try! !accepted(firstPreview))
        try await Task.sleep(nanoseconds: 150_000_000)
        precondition(edge.frame == anchor && pages.isEmpty)
        let single = try await exchange(["type":"ring.clicks", "count":1, "released":observed], from: phone)
        precondition(try! accepted(single))
        precondition(controls.feedback.contains("One click received") && pages.isEmpty)
        let late = try await exchange(preview, from: phone)
        precondition(try! !accepted(late))
        print("An unconfirmed press kept the edge in place. A single click explained the miss and a late preview was ignored.")
        let front = NSWorkspace.shared.frontmostApplication!.bundleIdentifier!
        controls.capturePage = { _ in clip }
        var writes = 0
        controls.savePage = { _ in writes += 1; return "saved-test" }
        let second = Date().timeIntervalSince1970
        let early: [String: Any] = ["type":"ring.twoPresses", "observed":second]
        let shortcut = RingAction(kind: .preset(.find))
        controls.save(app: front, name: "Editor", action: shortcut)
        let ambiguous = try await exchange(early, from: phone)
        precondition(try! !accepted(ambiguous))
        precondition(writes == 0)
        controls.remove(front, action: shortcut.id)
        let sole = try await exchange(early, from: phone)
        precondition(try! !accepted(sole))
        precondition(writes == 0)
        let final: [String: Any] = ["type":"ring.command", "command":"activate", "released":second]
        let confirmed = try await exchange(final, from: phone)
        precondition(try! accepted(confirmed))
        let repeated = try await exchange(final, from: phone)
        precondition(try! !accepted(repeated))
        precondition(writes == 1)
        let chunk: [String: Any] = ["type":"ring.followUpAudio", "observed":second]
        let delivered = try await exchange(chunk, from: phone)
        precondition(try! accepted(delivered))
        precondition(controls.feedback == "Receiving your note…" && writes == 1)
        precondition(controls.edgeMessage?.style.highlightsRing == true)
        let held = Date().timeIntervalSince1970
        _ = try await exchange(["activity":"recording", "sentAt":held, "holdStartedAt":held], from: phone)
        precondition(controls.edgeMessage?.style == .recording)
        // The XR may send only audio while connected. Cross the original 12-second
        // banner expiry with the same four-second progress cadence as the phone.
        for _ in 0..<3 {
            try await Task.sleep(nanoseconds: 4_100_000_000)
            precondition(controls.edgeMessage?.style == .recording)
            let continued = try await exchange(chunk, from: phone)
            precondition(try! accepted(continued))
        }
        let claim = try await exchange(["nonce":UUID().uuidString, "pressedAt":held, "annotationIntent":"claim"], from: phone)
        let heldRoute = try JSONDecoder().decode(FocusReply.self, from: claim)
        precondition(heldRoute.pageAnnotation == true && controls.edgeMessage?.style == .progress)
        let body = String(repeating: "Keep this sentence. ", count: 80) + "purple notebook"
        let annotationReceipt = try await exchange(["id":"after-long-hold", "field":heldRoute.focus!.token.uuidString,
            "time":held, "text":body, "requestInsertionReceipt":true], from: phone)
        precondition(String(decoding:annotationReceipt, as: UTF8.self) == "annotated:after-long-hold")
        precondition(pages.removeValue(forKey:"saved-test") == body && controls.feedback == "Note added")
        print("Orange stayed on past the original timeout with only audio updates; the full transcript attached to the saved page.")
        let mismatch = try await exchange(["type":"ring.followUpAudio", "observed":second - 2], from: phone)
        precondition(try! !accepted(mismatch))
        controls.clearPageOffers()
        print("The confirmed double saved once. Partial signals and a retransmission caused no writes.")
        controls.offerAnnotation(noteID: "web-first", phone: phone)
        let press = Date().timeIntervalSince1970
        let probe: [String: Any] = ["nonce": UUID().uuidString, "pressedAt": press, "annotationIntent": "claim"]
        let other = try await exchange(probe, from: UUID())
        let wrongPhone = try JSONDecoder().decode(FocusReply.self, from: other)
        precondition(wrongPhone.pageAnnotation != true)
        let recording: [String: Any] = ["activity":"recording", "sentAt":Date().timeIntervalSince1970, "holdStartedAt":press]
        _ = try await exchange(recording, from: UUID())
        precondition(controls.feedback.contains("Hold to add"))
        _ = try await exchange(recording, from: phone)
        precondition(controls.feedback == "Recording your note…")
        try await Task.sleep(nanoseconds: 180_000_000)
        precondition(edge.isVisible && edge.contentView === contentView && edge.frame.width > anchor.width)
        precondition(abs(edge.frame.maxX - anchor.maxX) <= 1 && abs(edge.frame.midY - anchor.midY) <= 1)
        _ = try await exchange(["activity":"idle", "sentAt":Date().timeIntervalSince1970], from: phone)
        precondition(controls.feedback == "Recording your note…")
        print("Recording banner leaves the edge host and icon anchor in place.")
        _ = try await exchange(["activity":"receiving", "sentAt":Date().timeIntervalSince1970], from: phone)
        precondition(controls.feedback == "Processing your note…")
        _ = try await exchange(["activity":"transcribing", "sentAt":Date().timeIntervalSince1970], from: phone)
        _ = try await exchange(recording, from: phone)
        precondition(controls.feedback == "Transcribing your note…")
        controls.offerAnnotation(noteID: "web-second", phone: phone)
        let valid = try await exchange(probe, from: phone)
        let route = try JSONDecoder().decode(FocusReply.self, from: valid)
        precondition(route.pageAnnotation == true)
        let field = route.focus!.token
        let words = "Use this chart in my presentation."
        let packet: [String: Any] = ["id": "test-utterance", "field": field.uuidString,
                                     "time": press, "text": words, "requestInsertionReceipt": true]
        for _ in 0..<2 {
            let reply = try await exchange(packet, from: phone)
            precondition(String(decoding: reply, as: UTF8.self) == "annotated:test-utterance")
        }
        precondition(pages == ["web-first": words] && inbox.dictations.isEmpty && controls.feedback.contains("Hold to add"))
        let later = try await exchange(["nonce": UUID().uuidString, "pressedAt": press + 20,
                                        "annotationIntent": "claim"], from: phone)
        let ended = try JSONDecoder().decode(FocusReply.self, from: later)
        precondition(ended.pageAnnotation != true)
        let finalPress = Date().timeIntervalSince1970
        let finalProbe = try await exchange(["nonce": UUID().uuidString, "pressedAt": finalPress, "annotationIntent": "claim"], from: phone)
        let finalField = try JSONDecoder().decode(FocusReply.self, from: finalProbe).focus!.token
        _ = try await exchange(["id":"follow-up", "field":finalField.uuidString, "time":finalPress, "text":"Second comment."], from: phone)
        precondition(controls.feedback == "Note added" && pages["web-second"] == "Second comment.")
        // The receiver that accepted the save goes away. Before reconnecting,
        // the phone has the gesture receipt, but has never claimed focused text.
        let offlineGesture = Date().timeIntervalSince1970 - 5
        controls.offerAnnotation(noteID: "saved-offline", phone: phone, gesture: offlineGesture)
        let offlinePress = Date().timeIntervalSince1970
        let recoveryPacket: [String: Any] = ["type":"page.comment", "gesture":offlineGesture, "pressedAt":offlinePress,
                                             "recordingID":"pending-comment", "words":"After reconnect: purple notebook"]
        port = NWEndpoint.Port(rawValue: UInt16.random(in: 59000...62999))!
        do {
            _ = try await exchange(recoveryPacket, from: phone)
            fatalError("Offline receiver unexpectedly replied")
        } catch {}
        let restored = Inbox(defaults: defaults, port: port)
        key = Envelope.key(restored.token)!
        restored.ringControls.annotatePage = controls.annotatePage
        restored.ringControls.offerAnnotation(noteID: "saved-newer", phone: phone)
        try await Task.sleep(nanoseconds: 250_000_000)
        for _ in 0..<2 {
            let reply = try await exchange(recoveryPacket, from: phone)
            precondition(String(decoding: reply, as: UTF8.self) == "annotated:pending-comment")
        }
        precondition(pages["saved-offline"] == "After reconnect: purple notebook" && pages["saved-newer"] == nil)
        var refused = recoveryPacket
        refused["recordingID"] = "unrelated"
        let refusedReply = try await exchange(refused, from: phone)
        precondition(String(decoding: refusedReply, as: UTF8.self) == "unavailable:unrelated" && restored.dictations.isEmpty)
        print("Offline delivery, restored receiver, original destination, duplicate receipt and no dictation fallback passed.")

        if #available(macOS 14.4, *) {
            let fixture = NSWindow(contentRect: NSRect(x: 24, y: 24, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            let ink = NSColor(srgbRed: 1, green: 0.45, blue: 0.02, alpha: 1)
            fixture.backgroundColor = ink
            let swatch = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            swatch.wantsLayer = true
            swatch.layer?.backgroundColor = ink.cgColor
            fixture.contentView = swatch
            fixture.display()
            fixture.orderFrontRegardless()
            defer { fixture.orderOut(nil) }
            try await Task.sleep(nanoseconds: 200_000_000)
            let own = try await SCShareableContent.currentProcess
            let target = own.windows.first { $0.windowID == CGWindowID(fixture.windowNumber) }!
            let png = try await MacCapture.windowPNG(for: target)
            let bitmap = NSBitmapImageRep(data: png)!
            let pixel = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)!.usingColorSpace(.sRGB)!
            precondition(pixel.redComponent > 0.8 && pixel.greenComponent > 0.3 && pixel.blueComponent < 0.3, "Unexpected fixture pixel " + pixel.description)
            precondition(abs(Double(bitmap.pixelsWide) / Double(bitmap.pixelsHigh) - 320.0 / 180.0) < 0.02)
            print("Captured the fixture window alone and verified the PNG dimensions and center pixel.")
        }
        print("Delayed delivery stayed on its original page. A duplicate was acknowledged once, a different phone could not claim the offer, and dictation history stayed empty.")
    }
}
