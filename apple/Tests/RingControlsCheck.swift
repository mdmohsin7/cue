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
        func click(_ count: Int, _ date: Date = Date()) -> MacClicks {
            MacClicks(type: "ring.clicks", phone: phone, count: count, released: date.timeIntervalSince1970)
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
        until { controls.feedback.hasPrefix("Ran") }
        let args = try String(contentsOf: invocation, encoding: .utf8)
        precondition(args == "run\nA shortcut with spaces\n")
        let extra = RingAction(kind: .script(title: "Fixture script", source: "return 42"))
        let third = RingAction(kind: .appleShortcut("Third action"))
        controls.save(app: id, name: "Fixture", action: extra)
        controls.save(app: id, name: "Fixture", action: third)
        precondition(controls.accept(click(3)))
        until { NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.level == .floating } }
        let otherClick = MacClicks(type: "ring.clicks", phone: .init(id: UUID(), name: "Other", platform: "android"), count: 2, released: Date().timeIntervalSince1970)
        precondition(!controls.accept(otherClick))
        precondition(controls.accept(click(3)))
        precondition(controls.accept(click(2)))
        until { controls.feedback.contains("Fixture script") }
        precondition(controls.accept(click(3)))
        until { NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.level == .floating } }
        precondition(controls.accept(click(3)))
        until { NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.level == .floating } }
        precondition(controls.accept(click(3)))
        precondition(controls.accept(click(2)))
        until { controls.feedback.contains("Third action") }
        controls.makeFirst(id, action: third.id)
        let restored = RingControls(defaults: defaults, shortcutsTool: tool)
        precondition(restored.bindings[0].actions == [third, primary, extra])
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
