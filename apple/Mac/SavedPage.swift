import AppKit
import ApplicationServices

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
    static func capture(in app: NSRunningApplication) async throws -> Self {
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
            guard trusted else { throw RingActionError("Allow Accessibility for Jotring to save selected text and window titles.") }
            return try clipping(app: name, window: titleAtPress, document: document, selection: passage)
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
            if error.localizedDescription.contains("-1743") {
                throw RingActionError("Allow Jotring to access this browser in System Settings → Privacy & Security → Automation.")
            }
            throw RingActionError("The browser didn’t return a page. Check for an Automation prompt and try again.")
        }
        let lines = output.split(separator: "\n", maxSplits: 1)
        guard let raw = lines.first, let url = SavedPage.webURL(String(raw)) else {
            return try clipping(app: name, window: titleAtPress, document: document, selection: passage)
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
struct PageAnnotationOffer {
    let token = UUID()
    let noteID: String
    let phone: UUID
    let opened: Double
    var closed: Double?
    var press: Double?
    static let window = 12.0

    func accepts(_ time: Double, from sender: UUID) -> Bool {
        phone == sender && (opened...opened + Self.window).contains(time) && time < (closed ?? .infinity) && (press == nil || press == time)
    }
}
