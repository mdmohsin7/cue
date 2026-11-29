import AppKit
import ApplicationServices
import SwiftUI

struct RingKey: Codable, Equatable {
    let code: UInt16
    let flags: UInt
    let label: String

    init?(event: NSEvent) {
        guard event.type == .keyDown, event.keyCode != 53, !event.isARepeat else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let special: [UInt16: String] = [36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 117: "Forward Delete",
                                         123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End",
                                         116: "Page Up", 121: "Page Down"]
        let name: String
        if let value = special[event.keyCode] { name = value }
        else if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first,
                (0xf704...0xf717).contains(scalar.value) { name = "F" + String(scalar.value - 0xf704 + 1) }
        else if let letters = event.charactersIgnoringModifiers, !letters.isEmpty,
                letters.rangeOfCharacter(from: .controlCharacters) == nil { name = letters.uppercased() }
        else { return nil }
        code = event.keyCode
        flags = modifiers.rawValue
        label = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { modifiers.contains($0.0) }.map { $0.1 }.joined() + name
    }

    static func send(code: UInt16, flags: UInt, to app: NSRunningApplication) throws {
        guard AXIsProcessTrusted() else {
            throw RingActionError("Allow Accessibility for Jotring in System Settings, then try again.")
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            throw RingActionError("The active app changed. Try the action again.")
        }
        down.flags = CGEventFlags(rawValue: UInt64(flags))
        up.flags = down.flags
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
    }
}

struct RingActionError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum RingPreset: String, Codable, CaseIterable {
    case savePage = "Save for later", newNote = "New note", newWindow = "New window", find = "Find", newTab = "New tab", address = "Focus address bar",
         folder = "Go to folder", info = "Get info", newDocument = "New document", build = "Build project"
    static func available(in id: String) -> [Self] {
        appPresets(in: id) + [.savePage]
    }

    private static func appPresets(in id: String) -> [Self] {
        switch id {
        case "com.apple.finder": return [.newWindow, .folder, .info, .find]
        case "com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser":
            return [.newTab, .address, .find, .newWindow]
        case "org.mozilla.firefox", "company.thebrowser.Browser":
            return [.newTab, .address, .find, .newWindow]
        case "com.apple.dt.Xcode": return [.build, .find, .newTab]
        case "com.apple.Notes": return [.newNote, .find]
        case "com.apple.TextEdit": return [.newDocument, .find]
        case "com.apple.Terminal", "com.googlecode.iterm2": return [.newTab, .newWindow, .find]
        default: return [.find]
        }
    }
    func resolvedKey() throws -> (code: UInt16, modifiers: NSEvent.ModifierFlags) {
        let letter: String
        var modifiers: NSEvent.ModifierFlags = .command
        switch self {
        case .savePage: throw RingActionError("Saving a page uses the notebook.")
        case .newNote, .newWindow, .newDocument: letter = "n"
        case .find: letter = "f"
        case .newTab: letter = "t"
        case .address: letter = "l"
        case .info: letter = "i"
        case .folder: letter = "g"; modifiers.insert(.shift)
        case .build: letter = "b"
        }
        // Resolve the letter against the current keyboard layout rather than assuming US QWERTY.
        for code in UInt16(0)..<128 {
            if let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
               let event = NSEvent(cgEvent: key), event.type == .keyDown,
               event.characters(byApplyingModifiers: .command)?.lowercased() == letter {
                return (code, modifiers)
            }
        }
        throw RingActionError("Record this shortcut using your current keyboard layout.")
    }
    func perform(in app: NSRunningApplication) throws {
        let key = try resolvedKey()
        try RingKey.send(code: key.code, flags: key.modifiers.rawValue, to: app)
    }
}

enum RingActionKind: Codable, Equatable {
    case preset(RingPreset), keyboard(RingKey), appleShortcut(String), script(title: String, source: String)
    var allowsRadioGesture: Bool {
        switch self {
        case .preset(.newTab), .preset(.address), .preset(.find), .preset(.newWindow),
             .preset(.newDocument), .preset(.newNote), .preset(.folder), .preset(.info): return true
        default: return false
        }
    }
    var title: String {
        switch self {
        case .preset(let p): return p.rawValue
        case .keyboard(let k): return k.label
        case .appleShortcut(let s), .script(let s, _): return s
        }
    }
    var icon: String {
        switch self {
        case .preset(.savePage): return "bookmark"
        case .preset: return "bolt"
        case .keyboard: return "keyboard"
        case .appleShortcut: return "square.stack.3d.up"
        case .script: return "applescript"
        }
    }
}

struct RingAction: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: RingActionKind
}

struct AppActions: Codable, Identifiable {
    let id: String
    let appName: String
    var actions: [RingAction]
    var tripleTap: UUID?
}

enum ActionProgram {
    static var claude: URL? {
        let user = FileManager.default.homeDirectoryForCurrentUser
        let paths = [user.appendingPathComponent(".local/bin/claude").path, "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/claude" }
        return paths.first(where: FileManager.default.isExecutableFile(atPath:)).map { URL(fileURLWithPath: $0) }
    }

    static func output(_ executable: URL, _ args: [String], input: String? = nil, timeout: Double = 60) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let process = Process(), pipe = Pipe()
            process.executableURL = executable
            process.arguments = args
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardOutput = pipe
            process.standardError = pipe
            let stdin = Pipe()
            process.standardInput = input == nil ? FileHandle.nullDevice : stdin.fileHandleForReading
            try process.run()
            if let input {
                DispatchQueue.global().async {
                    try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                    try? stdin.fileHandleForWriting.close()
                }
            }
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            var data = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                data.append(chunk.prefix(max(0, 65536 - data.count)))
            }
            process.waitUntilExit()
            deadline.cancel()
            let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0 else {
                throw RingActionError(output.isEmpty ? "The action stopped before it finished." : String(output.prefix(450)))
            }
            return output
        }.value
    }

    static func draft(for app: String, prompt: String) async throws -> String {
        guard let claude else { throw RingActionError("Install Claude Code and sign in on this Mac, or write the AppleScript below.") }
        let instruction = "Write a standalone AppleScript for a macOS ring action. Target the given application by bundle ID. Return only editable AppleScript source without Markdown. Prefer native app commands. Never execute the script. If the action cannot be expressed, return an AppleScript comment explaining why."
        let args = ["-p", "--safe-mode", "--tools", "", "--strict-mcp-config", "--no-session-persistence",
                    "--output-format", "text", "--system-prompt", instruction]
        let text = try await output(claude, args, input: "Application: \(app)\nAction: \(prompt)", timeout: 90)
        guard !text.isEmpty, text.utf8.count <= 32768 else { throw RingActionError("Claude returned an empty or oversized draft.") }
        var lines = text.components(separatedBy: "\n")
        if lines.first?.hasPrefix("```") == true && lines.last == "```" { lines.removeFirst(); lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}
