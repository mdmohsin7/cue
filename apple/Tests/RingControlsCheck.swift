import AppKit
import Foundation

/// Exercises the actual loopback server, permission card, and Python hook against a temporary endpoint.
@main struct RingControlsCheck {
    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func until(line: Int = #line, _ condition: () -> Bool) {
            let end = Date().addingTimeInterval(7)
            while !condition() && Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.025), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                NSApp.updateWindows()
            }
            precondition(condition(), "Timed out at line \(line); unlocked \(RingControls.unlocked), windows \(NSApp.windows.map { ($0.title, $0.isVisible, $0.occlusionState.rawValue) })")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let endpoint = directory.appendingPathComponent("endpoint.json")
        let server = AgentApprovalServer(location: endpoint)
        defer { server.stop(); try? FileManager.default.removeItem(at: directory) }
        server.start { fatalError($0) }
        until { FileManager.default.fileExists(atPath: endpoint.path) }
        let suite = "jotring.controls.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tool = directory.appendingPathComponent("mock-shortcuts")
        let invocation = directory.appendingPathComponent("invocation")
        let script = """
            #!/bin/sh
            printf '%s\\n' "$@" >> "\(invocation.path)"
            """
        try Data(script.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { fatalError("Missing frontmost app") }
        let old = [["id": id, "appName": "Fixture", "shortcut": "A shortcut with spaces"]]
        defaults.set(try JSONEncoder().encode(old), forKey: "ring.shortcuts")
        let controls = RingControls(defaults: defaults, shortcutsTool: tool)
        let phone = PhoneIdentity(id: UUID(), name: "Fixture", platform: "ios")
        func click(_ count: Int, _ date: Date = Date(), collection: Int? = nil) -> MacClicks {
            MacClicks(type: "ring.clicks", phone: phone, count: count, released: date.timeIntervalSince1970, collectionStart: collection)
        }
        let pending = click(2)
        let primary = controls.bindings[0].actions[0]
        precondition(primary.kind == .appleShortcut("A shortcut with spaces"))
        controls.resetFocus()
        precondition(!controls.accept(pending))
        precondition(!controls.accept(click(2, Date().addingTimeInterval(-15))))
        precondition(controls.actions(for: id, name: "Fixture").actions.map(\.kind) == [primary.kind, .preset(.savePage)])
        func edgeWindow() -> NSWindow? {
            NSApp.windows.first { $0.identifier?.rawValue == "JotringRingEdge" && $0.isVisible }
        }
        controls.showsEdge = true
        until { edgeWindow() != nil }
        precondition(edgeWindow()?.canBecomeKey == false && edgeWindow()!.frame.width < 48)
        precondition(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == id)
        let contact = RingActivityPreview(type: "ring.contact", phone: phone, observed: Date().timeIntervalSince1970)
        precondition(!controls.previewClicks(contact))
        precondition(edgeWindow()!.frame.width < 48)
        precondition(controls.pickerDeadline(for: phone.id) == nil && !FileManager.default.fileExists(atPath: invocation.path))
        let firstCounter = Date().timeIntervalSince1970
        for stamp in [firstCounter, firstCounter, firstCounter + 0.10] {
            precondition(!controls.previewClicks(.init(type: "ring.activity", phone: phone, observed: stamp, evidence: "collection")))
        }
        precondition(edgeWindow()!.frame.width < 48)
        precondition(controls.pickerDeadline(for: phone.id) == nil && !FileManager.default.fileExists(atPath: invocation.path))
        controls.resetFocus(awake: false)
        until { edgeWindow() == nil }
        controls.resetFocus()
        until { edgeWindow() != nil }
        controls.showsEdge = false
        until { edgeWindow() == nil }
        print("Edge tab, focus preservation, sleep/wake and visibility preference passed.")
        let valid = click(2)
        let delayedReceipt = Date(timeIntervalSince1970: valid.released + 4.16)
        precondition(!controls.accept(valid, now: delayedReceipt.addingTimeInterval(2)))
        precondition(controls.accept(valid, now: delayedReceipt) && !controls.accept(valid, now: delayedReceipt))
        precondition(!FileManager.default.fileExists(atPath: invocation.path))
        until { edgeWindow()?.occlusionState.contains(.visible) == true }
        precondition(controls.accept(click(2)))
        until { controls.feedback.hasPrefix("Ran") }
        let args = try String(contentsOf: invocation, encoding: .utf8)
        precondition(args == "run\nA shortcut with spaces\n")
        let extra = RingAction(kind: .script(title: "Fixture script", source: "return 42"))
        let third = RingAction(kind: .appleShortcut("Third action"))
        controls.save(app: id, name: "Fixture", action: extra)
        controls.save(app: id, name: "Fixture", action: third)
        precondition(!controls.accept(click(3))) // No triple-tap assigned yet.
        precondition(controls.accept(click(2)))
        until { edgeWindow()?.occlusionState.contains(.visible) == true }
        let otherClick = MacClicks(type: "ring.clicks", phone: .init(id: UUID(), name: "Other", platform: "android"), count: 1, released: Date().timeIntervalSince1970)
        precondition(!controls.accept(otherClick))
        func command(_ action: MacRingCommand, at time: Date = Date(), collection: Int? = nil) -> MacClicks {
            MacClicks(type: "ring.command", phone: phone, command: action, released: time.timeIntervalSince1970, collectionStart: collection)
        }
        controls.capturePage = { _ in fatalError("Navigation started a screenshot") }
        for type in ["ring.activity", "ring.twoPresses", "ring.contact"] {
            precondition(!controls.previewClicks(.init(type: type, phone: phone, observed: Date().timeIntervalSince1970)))
        }
        precondition(controls.visiblePickerIndex == 0)
        let timestamp = Date()
        let first = command(.cycle, at: timestamp, collection: 65535)
        let second = command(.cycle, at: timestamp, collection: 0)
        precondition(controls.accept(first) && !controls.accept(first))
        let preview = RingActivityPreview(type: "ring.pickerStep", phone: phone, observed: timestamp.timeIntervalSince1970, collectionStart: 0)
        precondition(controls.previewClicks(preview))
        precondition(!controls.previewClicks(preview))
        precondition(controls.presentedPickerIndex == 1 && controls.visiblePickerIndex == 2)
        precondition(controls.accept(second) && !controls.accept(first))
        precondition(!controls.previewClicks(preview))
        until { controls.visiblePickerIndex == 2 }
        for count in [4, 5, 7, 8, 11, 13] {
            precondition(!controls.accept(click(count, collection: 1090 + count)))
        }
        precondition(controls.visiblePickerIndex == 2)
        let firstTapOfDouble = RingActivityPreview(type: "ring.broadcastStep", phone: phone, observed: Date().timeIntervalSince1970, collectionStart: 1)
        precondition(controls.previewClicks(firstTapOfDouble))
        precondition(controls.visiblePickerIndex == 3 && controls.presentedPickerIndex == 2)
        let run = command(.activate, collection: 2)
        precondition(controls.accept(run) && !controls.accept(run))
        until { controls.feedback.contains("Third action") }
        controls.setTripleTap(id, action: third.id)
        func radio(_ count: Int, _ end: Int) -> Bool {
            controls.previewClicks(.init(type: "ring.firmwareClicks", phone: phone, observed: Date().timeIntervalSince1970,
                                         collectionStart: end, collectionCount: count))
        }
        controls.forgetOffers(from: phone.id)
        let find = RingAction(kind: .preset(.find))
        controls.save(app: id, name: "Fixture", action: find)
        var sent: [RingPreset] = []
        controls.sendPreset = { preset, _ in sent.append(preset) }
        precondition(!radio(3, 252) && radio(2, 253) && !radio(2, 253))
        until { controls.presentedPickerIndex == 0 }
        precondition(controls.pickerDeadline(for: phone.id) != nil)
        precondition(radio(1, 254) && !radio(1, 254) && controls.presentedPickerIndex == 1)
        precondition(controls.accept(command(.activate, collection: 253)))
        precondition(controls.presentedPickerIndex == 1)
        precondition(radio(1, 255) && radio(1, 0) && controls.presentedPickerIndex == 3)
        precondition(radio(2, 2) && sent == [.find] && controls.pickerDeadline(for: phone.id) == nil)
        precondition(!radio(2, 2))
        for (action, end) in [(MacRingCommand.cycle, 254), (.cycle, 255), (.cycle, 256), (.activate, 258)] {
            precondition(controls.accept(command(action, collection: end)))
        }
        precondition(controls.pickerDeadline(for: phone.id) == nil && sent == [.find])
        precondition(controls.accept(command(.activate, collection: 260)))
        until { controls.presentedPickerIndex == 0 }
        precondition(!radio(2, 4) && controls.presentedPickerIndex == 0)
        // This row runs a user script/shortcut and requires the bonded transfer.
        precondition(!radio(2, 6))
        precondition(controls.accept(command(.activate, collection: 262)))
        until { controls.feedback.contains("A shortcut with spaces") }
        controls.remove(id, action: find.id)
        precondition(controls.accept(command(.favorite)))
        until { controls.feedback.contains("Third action") }
        precondition(controls.accept(command(.activate)))
        until { controls.presentedPickerIndex == 0 }
        let cycle = command(.cycle)
        let releasedBeforeHighlight = command(.activate)
        precondition(controls.accept(cycle))
        precondition(!controls.accept(releasedBeforeHighlight))
        until { controls.visiblePickerIndex == 1 }
        precondition(controls.accept(command(.activate)))
        until { controls.feedback.contains("Fixture script") }
        print("Confirmed singles cycle, doubles run the visible row, triples run the assigned action. Firmware singles committed the highlight and a firmware double dispatched Find before transfer. Replayed packets did not run actions.")
        controls.makeFirst(id, action: third.id)
        let restored = RingControls(defaults: defaults, shortcutsTool: tool)
        precondition(restored.bindings[0].actions == [third, primary, extra])
        precondition(restored.bindings[0].tripleTap == third.id)
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                                     timestamp: 1, windowNumber: 0, context: nil, characters: "T",
                                     charactersIgnoringModifiers: "T", isARepeat: false, keyCode: 17)!
        let key = RingKey(event: event)!
        precondition(key.label == "⇧⌘T" && key.code == 17)
        for preset in RingPreset.allCases where preset != .savePage {
            let resolved = try preset.resolvedKey()
            precondition(resolved.modifiers.contains(.command))
        }
        precondition(RingPreset.available(in: "com.apple.Safari").contains(.newTab))
        precondition(!RingPreset.available(in: "com.apple.finder").contains(.address))
        for action in [extra, primary, third] { controls.remove(id, action: action.id) }
        precondition(RingControls(defaults: defaults).bindings.isEmpty)
        print("Legacy migration, keyboard capture, app presets, ring palette, script execution, precedence and persistence passed.")
        precondition(!controls.accept(click(2)))
        print("Frontmost app mapping, shortcut arguments, stale, replay, focus change and unassigned gestures passed.")
        let hook = URL(fileURLWithPath: "apple/Mac/Hooks/jotring_permission.py").standardizedFileURL.path
        func request() throws -> (Process, Pipe) {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-B", "-c", """
                import json, runpy, sys
                from pathlib import Path
                hook = runpy.run_path(sys.argv[1])
                result = hook["decision"]({"hook_event_name":"PermissionRequest","tool_name":"Read",
                    "tool_input":{"file_path":"/tmp/jotring-fixture"},"cwd":"/tmp"}, Path(sys.argv[2]))
                print(json.dumps(result))
                """, hook, endpoint.path]
            process.standardOutput = output
            try process.run()
            return (process, output)
        }
        func result(_ process: Process, _ output: Pipe) -> String {
            until { !process.isRunning }
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        for (count, expected) in [(2, "deny"), (3, "allow")] {
            let before = Date()
            let (process, output) = try request()
            until { server.promptVisible }
            precondition(server.handle(count: count, released: before) == false)
            let (other, otherOutput) = try request()
            // An overlapping request either defers in the hook or observes a closed socket.
            until { !other.isRunning }
            precondition(!String(decoding: otherOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains("behavior"))
            let released = Date()
            precondition(server.handle(count: count, released: released) == true)
            precondition(server.handle(count: count, released: released) == false)
            precondition(result(process, output).contains("\"behavior\": \"" + expected + "\""))
        }
        let (process, output) = try request()
        until { server.promptVisible }
        server.dismiss()
        precondition(!result(process, output).contains("behavior"))
        server.stop()
        precondition(!FileManager.default.fileExists(atPath: endpoint.path))
        print("Hook round trip passed for allow once, deny, overlap, stale clicks, replay and dismissal.")
    }
}
