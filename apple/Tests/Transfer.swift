import AppKit
import Foundation
import Network
import CryptoKit

// Run as a separate CLI so the check never writes to the real app's inbox or pastes text.
@main struct TransferCheck {
    static func main() {
        _ = NSApplication.shared
        for instruction in ["Make this shorter.", "Please translate this into French.", "Could you rephrase the selected text?", "Fix the grammar.", "Make it a little more formal.", "Turn this into bullet points."] {
            precondition(Inbox.isVoiceEdit(instruction), instruction)
        }
        for literal in ["The meeting starts at five.", "I said make this shorter.", "Make this shorter cable reach the desk.", "Rewrite this chapter tomorrow.", "Fix the grammar checker."] {
            precondition(!Inbox.isVoiceEdit(literal), literal)
        }
        let panel = DeskRecallPreview()
        let source = RecallSource(id: "fixture", text: "Cedar Hall", created_at: 1)
        var accepted = 0
        func offer(_ hasFocus: Bool) -> UUID {
            panel.show(query: "Where?", answer: source.text, sources: [source], pickField: false, canConfirm: true) {
                if hasFocus { accepted += 1 }; return hasFocus
            }!
        }
        let first = offer(true), second = offer(true)
        precondition(panel.confirm(first) == "inactive" && accepted == 0)
        precondition(panel.confirm(second) == "inserted" && accepted == 1)
        precondition(panel.confirm(second) == "inactive" && accepted == 1)
        let changed = offer(false)
        precondition(panel.confirm(changed) == "focusChanged" && accepted == 1)
        let dismissed = offer(true)
        panel.close()
        precondition(panel.confirm(dismissed) == "inactive" && accepted == 1)
        print("Ring confirmation, supersession, focus changes and duplicate clicks passed.")
        let a = UUID(), b = UUID()
        var history = FocusHistory()
        history.observe(token:a, at:100, activity:99)
        history.observe(token:a, at:101, activity:100.5)
        history.observe(token:b, at:102, activity:102)
        history.observe(token:b, at:103, activity:102)
        let prior = history.atPress(100.8, now:104)!
        let later = history.atPress(102.3, now:104)!
        precondition(prior.token == a && later.token == b && prior.token != later.token)
        precondition(history.atPress(101.5, now:104) == nil)
        precondition(history.atPress(100.8, now:250) == nil)
        var idle = FocusHistory()
        idle.observe(token: a, at: 300, activity: 100)
        idle.observe(token: a, at: 301, activity: 100)
        var queued = Utterance(id: "keyboard", text: "hello", time: 300.5)
        precondition(!queued.matchesKeyboard(a, history: idle, now: 302))
        queued.matchKeyboardFocus = true
        precondition(queued.matchesKeyboard(a, history: idle, now: 302))
        precondition(!queued.matchesKeyboard(b, history: idle, now: 302))
        precondition(!queued.matchesKeyboard(a, history: idle, now: 500))
        queued.field = b
        precondition(!queued.matchesKeyboard(a, history: idle, now: 302))
        precondition(macWins(phone:nil, mac:prior))
        precondition(macWins(phone:prior, mac:later))
        precondition(!macWins(phone:later, mac:prior))
        precondition(!macWins(phone:prior, mac:prior))
        let suite = "jotring.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defaults.set(false, forKey: "autoInsert") // Keep this receiver from sampling or inserting into the live editor.
        let port = NWEndpoint.Port(rawValue: 50000 + UInt16.random(in: 0...9000))!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let inbox = Inbox(defaults: defaults, port: port, notebookDirectory: directory)
        precondition(!inbox.automatic)
        defaults.removeObject(forKey: "autoInsert")
        precondition(defaults.bool(forKey: "autoInsert"))
        inbox.showPairingCode()
        let key = Envelope.key(inbox.token)!
        let id = UUID().uuidString
        let phrase = CommandLine.arguments.dropFirst().first ?? "Can you hear me this way?"
        func send(_ text: String, id: String = id, field: UUID? = nil, detailed: Bool = false, _ done: @escaping () -> Void) {
            do {
                let note = Utterance(id:id, text:text, field:field, time:Date().timeIntervalSince1970, requestInsertionReceipt: detailed ? true : nil)
                let data = try Envelope.seal(JSONEncoder().encode(note), key:key)
                var length = UInt32(data.count).bigEndian
                let frame = withUnsafeBytes(of:&length) { Data($0) } + data
                let conn = NWConnection(host:"127.0.0.1", port:port, using:.tcp)
                conn.start(queue:.main)
                conn.send(content:frame,completion:.contentProcessed { error in
                    guard error == nil else { fatalError("Failed to send") }
                    let ack = Data(((detailed ? "saved:" : (field == nil ? "received:" : "deferred:")) + id).utf8)
                    conn.receive(minimumIncompleteLength:ack.count+28, maximumLength:ack.count+28) { sealed,_,_,_ in
                        guard let sealed, (try? Envelope.open(sealed,key:key)) == ack else { fatalError("Invalid receipt") }
                        conn.cancel(); done()
                    }
                })
            } catch { fatalError(error.localizedDescription) }
        }
        func checkDeliveries() {
            send("must never be inserted", id: "missed-field", field: UUID(), detailed: true) {
                precondition(inbox.latest == "must never be inserted")
                precondition(inbox.recoveryPanel.id == "missed-field")
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                precondition(inbox.recoveryPanel.copy(to: board))
                precondition(board.string(forType: .string) == "must never be inserted")
                precondition(inbox.recoveryPanel.id == nil)
                send("duplicate stale packet", id: "missed-field", field: UUID(), detailed: true) {
                    precondition(inbox.recoveryPanel.id == nil)
                    checkUntargetedDelivery()
                }
            }
        }
        func checkUntargetedDelivery() {
            send(phrase) {
                send("duplicate transmission", detailed: true) {
                    precondition(inbox.recoveryPanel.id == nil)
                    precondition(inbox.dictations.map(\.text) == [phrase, "must never be inserted"])
                    inbox.removeDictation("missed-field")
                    precondition(inbox.dictations.count == 1)
                    precondition(defaults.dictionary(forKey:"receipts")?.count == 1)
                    Task { @MainActor in
                        let source = "I wanted to let you know we ship Monday."
                        inbox.rewriteSelection = { selected, instruction in
                            precondition(selected == source && instruction == phrase)
                            return "We ship Monday."
                        }
                        let note = Utterance(id: id, text: phrase, time: Date().timeIntervalSince1970)
                        await inbox.runVoiceEdit(note, source: source, target: UUID())
                        precondition(inbox.recoveryPanel.id == id)
                        let board = NSPasteboard.withUniqueName()
                        precondition(inbox.recoveryPanel.copy(to: board))
                        precondition(board.string(forType: .string) == "We ship Monday.")
                        board.releaseGlobally()
                        try? FileManager.default.removeItem(at: directory)
                        defaults.removePersistentDomain(forName: suite)
                        print("Encrypted delivery, duplicate receipts, and copying the rewritten passage after a focus change passed.")
                        exit(0)
                    }
                }
            }
        }
        func checkRecallPreview() {
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
            let packet: [String: Any] = ["type":"recall.preview", "id":"test-preview",
                "query":"Where?", "answer":"Willow Lake", "sources":[],
                "field":UUID().uuidString, "pressedAt":Date().timeIntervalSince1970]
            MacExchange.send(try! JSONSerialization.data(withJSONObject: packet), to: endpoint, key: key) { data in
                precondition(data == Data("deferred:test-preview".utf8))
                precondition(inbox.latest.isEmpty)
                print("Recall safely deferred on a changed field.")
                checkDeliveries()
            }
        }
        func checkCapture() {
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
            let now = Date().timeIntervalSince1970
            func sendActivity(_ activity: IndexCaptureActivity, at time: Double,
                              expecting state: IndexCaptureActivity, then: @escaping () -> Void) {
                let update = CaptureUpdate(activity: activity, sentAt: time)
                MacExchange.send(try! JSONEncoder().encode(update), to: endpoint, key: key) { data in
                    guard let data, let reply = try? JSONDecoder().decode(CaptureUpdate.self, from: data),
                          reply.sentAt == time, inbox.capture == state else { fatalError("Incorrect live status") }
                    then()
                }
            }
            sendActivity(.recording, at: now - CaptureUpdate.lifetime + 1, expecting: .recording) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    precondition(inbox.capture == .idle)
                    sendActivity(.transcribing, at: now, expecting: .transcribing) {
                        sendActivity(.recording, at: now - 1, expecting: .transcribing) {
                            sendActivity(.idle, at: now + 0.1, expecting: .idle) {
                                precondition(inbox.latest.isEmpty && defaults.dictionary(forKey: "receipts") == nil)
                                print("Authenticated capture updates, ordering, clearing and expiry passed.")
                                checkRecallPreview()
                            }
                        }
                    }
                }
            }
        }
        func checkNotebooks() {
            let phone = PhoneIdentity(id: UUID(), name: "Test phone", platform: "ios")
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
            let entry = Capture(text: String(repeating: "Ring note. ", count: 15000), kind: .reminder)
            let payload = try! JSONEncoder().encode([entry])
            let digest = NotebookChunk.digest(of: payload)
            func sendPiece(_ offset: Int) {
                let end = min(offset + NotebookChunk.chunkSize, payload.count)
                let chunk = NotebookChunk(phone: phone, digest: digest, offset: offset, total: payload.count,
                                          bytes: payload.subdata(in: offset..<end))
                MacExchange.send(try! JSONEncoder().encode(chunk), to: endpoint, key: key) { data in
                    guard let data, let ack = try? JSONDecoder().decode(NotebookReceipt.self, from: data),
                          ack.digest == digest && ack.nextOffset == end else { fatalError("Missing notebook receipt") }
                    if end < payload.count {
                        precondition(inbox.notebooks[phone.id] == nil)
                        sendPiece(end)
                    } else {
                        precondition(inbox.notebooks[phone.id] == [entry] && inbox.latest.isEmpty)
                        let hello = MacHello(challenge: UUID(), phone: phone, sentAt: Date(), ringControlsEnabled: true)
                        MacExchange.send(try! JSONEncoder().encode(hello), to: endpoint, key: key) { response in
                            let reply = try! JSONDecoder().decode(MacHelloReply.self, from: response!)
                            precondition(reply.notebookDigest == digest && reply.notebookVersion == 1)
                            precondition(inbox.phones.first(where: { $0.id == phone.id })?.ringControlsEnabled == true)
                            let disk = directory.appendingPathComponent(phone.id.uuidString + ".json")
                            let saved = try! Data(contentsOf: disk)
                            precondition(saved == payload)
                            var edited = entry
                            edited.text = "Edited"
                            edited.done = true
                            func publish(_ entries: [Capture], from sender: PhoneIdentity) {
                                let data = try! JSONEncoder().encode(entries)
                                let packet = NotebookChunk(phone: sender, digest: NotebookChunk.digest(of: data),
                                                           offset: 0, total: data.count, bytes: data)
                                _ = try! inbox.accept(packet)
                            }
                            publish([edited], from: phone)
                            let other = PhoneIdentity(id: UUID(), name: "Other phone", platform: "ios")
                            publish([edited], from: other)
                            let bad = NotebookChunk(phone: phone, digest: digest, offset: 0, total: 2, bytes: Data("[]".utf8))
                            precondition((try? inbox.accept(bad)) == nil && inbox.notebooks[phone.id] == [edited])
                            publish([], from: phone)
                            precondition(inbox.notebooks[phone.id] == [] && inbox.notebooks[other.id] == [edited])
                            print("Notebook chunking, persisted digest, edits, deletion, phone isolation and corrupt transfer recovery passed.")
                            let packet: [String: Any] = ["type": "ring.clicks", "count": 2,
                                "released": Date().timeIntervalSince1970,
                                "phone": ["id": phone.id.uuidString, "name": phone.name, "platform": phone.platform]]
                            MacExchange.send(try! JSONSerialization.data(withJSONObject: packet), to: endpoint, key: key) { receipt in
                                precondition(try! JSONDecoder().decode(Bool.self, from: receipt!) == false)
                                precondition(inbox.ringControls.feedback.contains("sign in"))
                                guard let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { fatalError("No frontmost app") }
                                let action = RingAction(kind: .script(title: "Gesture fixture", source: "return 42"))
                                inbox.ringControls.save(app: app, name: "Fixture", action: action)
                                inbox.ringControls.setTripleTap(app, action: action.id)
                                var next = packet
                                next["count"] = 3
                                next["released"] = Date().timeIntervalSince1970
                                MacExchange.send(try! JSONSerialization.data(withJSONObject: next), to: endpoint, key: key) { result in
                                    precondition(try! JSONDecoder().decode(Bool.self, from: result!) == true)
                                    let deadline = Date().addingTimeInterval(5)
                                    @MainActor func checkScript() {
                                        if inbox.ringControls.feedback.contains("Ran “Gesture fixture”") {
                                            print("Encrypted ring clicks offered Save for later in an unconfigured app and executed the saved script for the active app.")
                                            checkCapture()
                                        } else {
                                            precondition(Date() < deadline, "Script did not finish")
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { checkScript() }
                                        }
                                    }
                                    DispatchQueue.main.async { checkScript() }
                                }
                            }
                        }
                    }
                }
            }
            sendPiece(0)
        }
        func checkPairing() {
            inbox.showPairingCode()
            let invite = PairingInvite.scan(inbox.invitation!.qrText!)!
            precondition(PairingInvite.scan("invalid pairing code") == nil)
            let codeKey = Envelope.key(invite.secret)!
            let endpoint = MacService.endpoint(invite.service)
            let request = PairRequest(claim: UUID())
            let bytes = try! JSONEncoder().encode(request)
            MacExchange.send(bytes, to: endpoint, key: codeKey, timeout: 8) { data in
                guard let data, let reply = try? JSONDecoder().decode(PairResponse.self, from: data) else { fatalError("Bonjour QR redemption failed") }
                precondition(reply.claim == request.claim && reply.credential == inbox.token && inbox.invitation == nil)
                MacExchange.send(bytes, to: endpoint, key: codeKey) { replay in
                    precondition(replay == nil)
                    let hello = MacHello(challenge: UUID())
                    MacExchange.send(try! JSONEncoder().encode(hello), to: endpoint, key: key) { result in
                        guard let result, let verified = try? JSONDecoder().decode(MacHelloReply.self, from: result),
                              verified.challenge == hello.challenge else { fatalError("Paired discovery failed") }
                        print("Bonjour resolution, QR redemption, replay rejection and authenticated reconnection passed.")
                        checkNotebooks()
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.25) {
            let probe = FocusProbe(nonce: UUID(), pressedAt: Date().timeIntervalSince1970)
            let data = try! Envelope.seal(JSONEncoder().encode(probe), key: key)
            var length = UInt32(data.count).bigEndian
            let frame = withUnsafeBytes(of:&length) { Data($0) } + data
            let conn = NWConnection(host:"127.0.0.1",port:port,using:.tcp)
            conn.start(queue:.main)
            conn.send(content:frame,completion:.contentProcessed { error in
                precondition(error == nil)
                var buffer = Data()
                func read() {
                    conn.receive(minimumIncompleteLength:1,maximumLength:8192) { part,_,end,error in
                        precondition(error == nil)
                        if let part { buffer.append(part) }
                        if !end { read(); return }
                        let reply = try! JSONDecoder().decode(FocusReply.self,from: Envelope.open(buffer,key:key))
                        precondition(reply.nonce == probe.nonce && reply.focus == nil)
                        conn.cancel()
                        DispatchQueue.main.async { checkPairing() }
                    }
                }
                read()
            })
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+25) { fatalError("Timed out") }
        NSApplication.shared.run()
    }
}
