import AppKit
import ApplicationServices
import ScreenCaptureKit

typealias MacCapture = SavedCaptureNote

extension SavedCaptureNote {
    static func clipping(app: String, window: String?, document: String?, selection: String) throws -> Self {
        let passage = String(selection.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        let fileName = document.flatMap(URL.init(string:)).flatMap { $0.isFileURL ? $0.lastPathComponent : nil }
        let title = [window, fileName].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != app }
        guard title != nil || !passage.isEmpty else {
            throw RingActionError("Select some text or focus a document in " + app + " and try again.")
        }
        return Self(title: title ?? app, source: app, excerpt: passage)
    }

    static let chromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser"]
    @MainActor static func capture(in app: NSRunningApplication) async throws -> Self {
        let pid = app.processIdentifier
        let originalWindow = frontWindowID(pid)
        var note = try await metadata(in: app)
        guard note.excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return note }
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw RingActionError("Allow Screen Recording for Jotring in System Settings, then save this window again.")
        }
        func isOriginalWindow() -> Bool {
            originalWindow != nil && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && frontWindowID(pid) == originalWindow
        }
        guard let originalWindow, isOriginalWindow() else { throw RingActionError("Bring the window you want to save to the front and try again.") }
        if #available(macOS 14.0, *) {
            let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = shareable.windows.first(where: { $0.windowID == originalWindow && $0.owningApplication?.processID == pid }),
                  isOriginalWindow() else { throw RingActionError("That window is no longer available to capture.") }
            note.windowPNG = try await windowPNG(for: window)
        } else {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: file) }
            _ = try await ActionProgram.output(URL(fileURLWithPath: "/usr/sbin/screencapture"),
                                               ["-x", "-o", "-l" + String(originalWindow), "-t", "png", file.path], timeout: 5)
            note.windowPNG = try Data(contentsOf: file)
        }
        guard isOriginalWindow(), note.windowPNG?.isEmpty == false else { throw RingActionError("Couldn’t capture that window. Bring it to the front and try again.") }
        return note
    }

    @available(macOS 14.0, *)
    static func windowPNG(for window: SCWindow) async throws -> Data {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(CGFloat(filter.pointPixelScale), 3000 / max(1, max(window.frame.width, window.frame.height)))
        config.width = max(1, Int(window.frame.width * scale))
        config.height = max(1, Int(window.frame.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw RingActionError("Couldn’t encode the window screenshot.")
        }
        return png
    }

    private static func frontWindowID(_ pid: pid_t) -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        return windows?.first {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid &&
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
        }.flatMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
    }

    private static func metadata(in app: NSRunningApplication) async throws -> Self {
        guard let id = app.bundleIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            throw RingActionError("Bring the app you want to save from to the front.")
        }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        let trusted = AXIsProcessTrusted()
        let window = trusted ? element(application, kAXFocusedWindowAttribute) : nil
        let focused = trusted ? element(application, kAXFocusedUIElementAttribute) : nil
        if let focused, attribute(focused, kAXSubroleAttribute) as? String == "AXSecureTextField" {
            throw RingActionError("Leave the password field before saving.")
        }
        let name = app.localizedName ?? id
        let titleAtPress = window.flatMap { attribute($0, kAXTitleAttribute) as? String }
        let document = window.flatMap { urlString(attribute($0, kAXDocumentAttribute)) }
        let passage = focused.map(selectedPassage) ?? ""
        let link = focused.flatMap { attribute($0, kAXRoleAttribute) as? String == "AXLink" ? urlString(attribute($0, kAXURLAttribute)) : nil }
        let url = link.flatMap(SavedPage.webURL) ?? focused.flatMap(webAreaURL).flatMap(SavedPage.webURL) ?? document.flatMap(SavedPage.webURL)
        if let url {
            let browsers = chromium + ["com.apple.Safari", "org.mozilla.firefox", "company.thebrowser.Browser"]
            return Self(title: titleAtPress ?? "", source: browsers.contains(id) ? site(url) : name, url: url, excerpt: passage)
        }
        guard id == "com.apple.Safari" || chromium.contains(id) else {
            return (try? clipping(app: name, window: titleAtPress, document: document, selection: passage)) ?? Self(title: name, source: name)
        }
        let tab = id == "com.apple.Safari" ? "current tab of front window" : "active tab of front window"
        let title = id == "com.apple.Safari" ? "name" : "title"
        // Only allowlisted bundle IDs and fixed dictionary terms enter the script.
        let script = """
            tell application id "\(id)"
                set pageTab to \(tab)
                return (URL of pageTab) & linefeed & (\(title) of pageTab)
            end tell
            """
        let output: String
        do {
            output = try await ActionProgram.output(URL(fileURLWithPath: "/usr/bin/osascript"), ["-"], input: script, timeout: 25)
        } catch {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
                throw RingActionError("The active app changed. Bring the page to the front and try again.")
            }
            if !passage.isEmpty {
                return try clipping(app: name, window: titleAtPress, document: document, selection: passage)
            }
            return Self(title: titleAtPress ?? name, source: name)
        }
        let lines = output.split(separator: "\n", maxSplits: 1)
        guard let raw = lines.first, let url = SavedPage.webURL(String(raw)) else {
            return (try? clipping(app: name, window: titleAtPress, document: document, selection: passage)) ?? Self(title: name, source: name)
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            throw RingActionError("The active app changed. Bring the page to the front and try again.")
        }
        return Self(title: lines.count == 2 ? String(lines[1]) : "", source: site(url), url: url, excerpt: passage)
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, 0.15)
        return AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success ? result : nil
    }

    private static func urlString(_ value: CFTypeRef?) -> String? {
        (value as? URL)?.absoluteString ?? value as? String
    }

    private static func element(_ app: AXUIElement, _ key: String) -> AXUIElement? {
        guard let result = attribute(app, key), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    private static func webAreaURL(_ focused: AXUIElement) -> String? {
        var candidate = focused
        for _ in 0..<10 {
            let role = attribute(candidate, kAXRoleAttribute) as? String
            if role == "AXWebArea" {
                return urlString(attribute(candidate, kAXURLAttribute)) ?? urlString(attribute(candidate, kAXDocumentAttribute))
            }
            guard role != "AXWindow", let parent = element(candidate, kAXParentAttribute) else { break }
            candidate = parent
        }
        return nil
    }

    private static func selectedPassage(_ element: AXUIElement) -> String {
        var candidate = element
        for _ in 0..<8 {
            if attribute(candidate, kAXSubroleAttribute) as? String == "AXSecureTextField" { return "" }
            if let text = attribute(candidate, kAXSelectedTextAttribute) as? String, !text.isEmpty { return text }
            // WebKit can expose a selection as a text marker on the enclosing web area.
            if let range = attribute(candidate, "AXSelectedTextMarkerRange") {
                var text: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(candidate, "AXStringForTextMarkerRange" as CFString, range, &text) == .success,
                   let value = text as? String, !value.isEmpty { return value }
            }
            if attribute(candidate, kAXRoleAttribute) as? String == "AXWebArea" { break }
            guard let parent = attribute(candidate, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            candidate = parent as! AXUIElement
        }
        return ""
    }
}

/// Only the first recording begun during the offer can annotate the page.
/// A later network delivery is matched by both its frozen route token and button timestamp.
struct PageAnnotationOffer: Codable {
    var token = UUID()
    let noteID: String
    let phone: UUID
    let opened: Double
    var gesture: Double?
    var completedRecording: String?
    var closed: Double?
    var press: Double?
    static let window = 12.0

    func accepts(_ time: Double, from sender: UUID) -> Bool {
        phone == sender && (opened...opened + Self.window).contains(time) && time < (closed ?? .infinity) && (press == nil || press == time)
    }
}
