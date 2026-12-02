import SwiftUI
import CoreImage.CIFilterBuiltins
import UserNotifications

fileprivate final class ReminderDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor static weak var account: DeskAccount?
    fileprivate static var openingReminders = false
    fileprivate static var reminderID: String?
    static let opened = Notification.Name("JotringOpenReminders")
    func applicationDidFinishLaunching(_ notification: Notification) {
        ReminderActions.register()
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        if response.actionIdentifier != UNNotificationDefaultActionIdentifier {
            Task { @MainActor in
                await Self.account?.respondToReminder(response)
                completion()
            }
            return
        }
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            Self.openingReminders = true
            Self.reminderID = response.notification.request.content.userInfo["itemId"] as? String
            NotificationCenter.default.post(name: Self.opened, object: nil)
            completion()
        }
    }
}

#if !JOTRING_MAC_CHECK
@main
#endif
struct JotringApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(ReminderDelegate.self) private var reminderDelegate
    @StateObject private var inbox: Inbox
    @StateObject private var account: DeskAccount

    @MainActor init() {
        let account = DeskAccount()
        ReminderDelegate.account = account
        let inbox = Inbox()
        inbox.ringControls.savePage = { try account.saveCapture($0) }
        inbox.ringControls.annotatePage = { id, words, receipt in
            guard account.session != nil else { return .retry }
            guard let note = account.mirror.notes[id], !note.deleted,
                  var capture = SavedCaptureNote(id: id, text: note.text), id.hasPrefix("saved-") else { return .unavailable }
            capture.annotation = [capture.annotation, words].filter { !$0.isEmpty }.joined(separator: "\n\n")
            return account.save(id: id, text: capture.text, pageReceipt: receipt) ? .added : .retry
        }
        inbox.ownsCapture = { id, scope in
            account.notebookScope == scope && account.mirror.notes[id] != nil
        }
        inbox.sourceImage = { id in
            guard account.session != nil, account.mirror.notes[id]?.deleted != true else { throw URLError(.fileDoesNotExist) }
            if let file = account.windowImage(for: id) { return try Data(contentsOf: file) }
            return try await account.fetchWindowImage(id)
        }
        inbox.pageSource = { id in
            guard let note = account.mirror.notes[id], !note.deleted else { return nil }
            return SavedCaptureNote(id: id, text: note.text)?.url
        }
        _account = StateObject(wrappedValue: account)
        _inbox = StateObject(wrappedValue: inbox)
    }

    var body: some Scene {
        WindowGroup("Jotring", id: "notebook") {
            DeskNotebook(inbox: inbox, account: account)
                .task(id: account.session) {
                    guard account.session != nil else { return }
                    while !Task.isCancelled {
                        await account.sync()
                        do { try await Task.sleep(nanoseconds: account.message == nil ? 15_000_000_000 : 60_000_000_000) }
                        catch { return }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    Task { await account.sync() }
                }
                .onChange(of: account.session) { _ in inbox.closeRecallPreview(); inbox.ringControls.clearPageOffers() }
        }
        .defaultSize(width: 960, height: 660)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)

        Window("Recent dictations", id: "dictation-history") {
            DeskDictationHistory(inbox: inbox, account: account)
                .frame(minWidth: 380, minHeight: 220)
        }
        .defaultSize(width: 480, height: 360)

        MenuBarExtra {
            DeskMenu(inbox: inbox)
        } label: {
            Group {
                if inbox.capture == .idle {
                    Image(nsImage: Self.menuIcon).accessibilityLabel("Jotring")
                } else {
                    Label(inbox.captureLabel, systemImage: inbox.capture == .recording ? "record.circle" : "waveform")
                        .labelStyle(.titleAndIcon)
                }
            }.onReceive(NotificationCenter.default.publisher(for: ReminderDelegate.opened)) { _ in
                openWindow(id: "notebook")
            }
        }

    }
    private static let menuIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { _ in
            NSColor.black.setStroke()
            let outline = NSBezierPath()
            outline.lineWidth = 1.5
            outline.lineJoinStyle = .round
            outline.move(to: NSPoint(x: 3, y: 16))
            outline.line(to: NSPoint(x: 15, y: 18))
            outline.line(to: NSPoint(x: 17, y: 8))
            outline.line(to: NSPoint(x: 12, y: 2))
            outline.line(to: NSPoint(x: 5, y: 1))
            outline.close()
            outline.move(to: NSPoint(x: 12, y: 2))
            outline.line(to: NSPoint(x: 11, y: 7))
            outline.line(to: NSPoint(x: 17, y: 8))
            outline.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()

}

private struct DeskMenu: View {
    @ObservedObject var inbox: Inbox
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Open Jotring") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "notebook")
        }
        if inbox.capture != .idle { Text(inbox.captureLabel) }
        if !inbox.latest.isEmpty {
            Button("Copy latest dictation") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(inbox.latest, forType: .string)
            }
        }
        Button("Recent dictations…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "dictation-history")
        }
        Toggle("Auto-insert text", isOn: $inbox.automatic)
        if inbox.automatic && !inbox.accessibilityGranted { MacAccessibilityButton() }
        Divider()
        Button("Quit Jotring") { NSApp.terminate(nil) }
    }
}

private struct DeskEntry: Identifiable {
    struct ID: Hashable { let phone: UUID; let entry: String }
    let phone: UUID
    let capture: Capture
    var id: ID { ID(phone: phone, entry: capture.id) }
    var title: String { capture.text.isEmpty ? "Ring recording" : capture.text }
}

enum DeskPage: Hashable {
    case notes, account, recall, lists, reminders, ringControls
}

enum DeskStyle {
    static let page = IndexStyle.paper
    static let surface = IndexStyle.surface
    static let sidebar = IndexStyle.ink.opacity(0.035)
    static let selection = IndexStyle.ink.opacity(0.075)
    static let title = Font.system(size: 30, weight: .semibold)
    static let inset: CGFloat = 28
    // Honor an explicit request for a draggable scrollbar. Otherwise keep reading surfaces clear.
    static var readingIndicators: ScrollIndicatorVisibility {
        UserDefaults.standard.string(forKey: "AppleShowScrollBars") == "Always" ? .visible : .never
    }
    static let column: CGFloat = 760
}

struct DeskTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(DeskStyle.title).tracking(-1.1).accessibilityAddTraits(.isHeader)
    }
}

// Let the window own the cursor lifetime, including when a popover or row disappears.
private struct DeskPointer: ViewModifier {
    @Environment(\.isEnabled) private var enabled

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.pointerStyle(enabled ? .link : nil)
        } else {
            content.background {
                if enabled { DeskCursorArea().accessibilityHidden(true) }
            }
        }
    }
}

private struct DeskCursorArea: NSViewRepresentable {
    final class Area: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func resetCursorRects() {
            super.resetCursorRects()
            if !visibleRect.isEmpty { addCursorRect(visibleRect, cursor: .pointingHand) }
        }
    }

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) {}
}

extension View {
    func deskPointer() -> some View { modifier(DeskPointer()) }
}

private struct DeskHover<S: Shape>: ViewModifier {
    let shape: S
    let pressed: Bool
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .overlay {
                shape.fill(Color.primary.opacity(enabled ? (pressed ? 0.14 : hovered ? 0.075 : 0) : 0))
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .onHover { hovered = $0 }
            .deskPointer()
    }
}

struct DeskRowStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(enabled ? 1 : 0.5)
            .modifier(DeskHover(shape: RoundedRectangle(cornerRadius: 7), pressed: configuration.isPressed))
    }
}

struct DeskActionButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 12).frame(minHeight: 32)
            .foregroundStyle(prominent ? DeskStyle.page : Color.primary)
            .background(prominent ? IndexStyle.accent : DeskStyle.surface, in: Capsule())
            .opacity(enabled ? 1 : 0.45)
            .modifier(DeskHover(shape: Capsule(), pressed: configuration.isPressed))
    }
}

struct MacAccessibilityButton: View {
    @State private var requested = false
    var body: some View {
        Button(requested ? "Open Accessibility Settings…" : "Allow Accessibility…") {
            if requested {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            } else {
                requested = true
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
        }
    }
}

struct MacScreenRecordingAccess: View {
    @State private var granted = false
    @AppStorage("JotringMacScreenRecordingRequested") private var requested = false

    var body: some View {
        HStack(spacing: 8) {
            if granted {
                Label("Screen Recording enabled", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            } else {
                Button(requested ? "Open Screen Recording Settings…" : "Allow Screen Recording…") {
                    if requested {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    } else {
                        requested = true
                        _ = CGRequestScreenCaptureAccess()
                    }
                    granted = CGPreflightScreenCaptureAccess()
                }.deskPointer()
            }
        }
        .onAppear { granted = CGPreflightScreenCaptureAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            granted = CGPreflightScreenCaptureAccess()
        }
    }
}

struct DeskNotebook: View {
    @ObservedObject var inbox: Inbox
    @ObservedObject var account: DeskAccount
    @State private var page = DeskPage.notes
    @Namespace private var sidebarSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedItem: String?
    @State private var chatDraft = ""
    @AppStorage("JotringAccountWelcomeComplete") private var welcomeComplete = false
    @AppStorage("JotringMacCaptureSetupComplete") private var accessSetupComplete = false
    @State private var cloudNote: String?
    @State private var reading: DeskEntry.ID?
    @State private var devicesOpen = false
    @State private var pairing = false
    @State private var search = ""
    @State private var searchOpen = false
    @FocusState private var searching: Bool

    private var entries: [DeskEntry] {
        inbox.notebooks.flatMap { phone, captures in
            captures.map { DeskEntry(phone: phone, capture: $0) }
        }.sorted {
            if $0.capture.created != $1.capture.created { return $0.capture.created > $1.capture.created }
            if $0.phone != $1.phone { return $0.phone.uuidString < $1.phone.uuidString }
            return $0.capture.id < $1.capture.id
        }
    }

    var body: some View {
        Group {
            if welcomeComplete || account.session != nil || !inbox.phones.isEmpty || !inbox.notebooks.isEmpty {
                if !accessSetupComplete {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Text("Use your ring on this Mac").font(.title.bold())
                            VStack(alignment: .leading, spacing: 7) {
                                Label("Accessibility", systemImage: "keyboard").font(.headline)
                                Text("Type at the cursor, run shortcuts, and save selected text.")
                                    .foregroundStyle(.secondary)
                                if inbox.accessibilityGranted {
                                    Label("Accessibility enabled", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                                } else {
                                    MacAccessibilityButton().deskPointer()
                                }
                            }
                            Divider()
                            VStack(alignment: .leading, spacing: 7) {
                                Label("Screen Recording", systemImage: "macwindow").font(.headline)
                                Text("Save a screenshot when no text is selected.")
                                    .foregroundStyle(.secondary)
                                MacScreenRecordingAccess()
                            }
                            Divider()
                            HStack {
                                Spacer()
                                Button("Continue") { accessSetupComplete = true }
                                    .buttonStyle(DeskActionButton(prominent: true))
                            }
                        }.frame(maxWidth: 450, alignment: .leading).padding(32)
                         .frame(maxWidth: .infinity)
                    }.frame(minWidth: 560, minHeight: 370).background(DeskStyle.page)
                } else {
                    notebook
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 54, height: 54)
                        Text("Welcome to Jotring").font(.largeTitle.weight(.semibold))
                        DeskSignIn(account: account)
                        if let message = account.message { Text(message).font(.callout).foregroundStyle(.secondary) }
                        Button("Continue without an account") { welcomeComplete = true }
                            .buttonStyle(.link).deskPointer().disabled(account.authenticating)
                    }.frame(maxWidth: 360, alignment: .leading).padding(32)
                        .frame(maxWidth: .infinity)
                }.frame(minWidth: 560, minHeight: 368).background(DeskStyle.page)
            }
        }.onReceive(NotificationCenter.default.publisher(for: ReminderDelegate.opened)) { _ in
            openReminder()
        }.onAppear {
            if ReminderDelegate.openingReminders { openReminder() }
            if account.session != nil || !inbox.phones.isEmpty || !inbox.notebooks.isEmpty { welcomeComplete = true }
        }.onChange(of: account.session?.user) { user in
            if user != nil { welcomeComplete = true }; page = .notes; cloudNote = nil; selectedItem = nil; chatDraft = ""; reading = nil; endSearch()
        }
    }

    private var notebook: some View {
        let all = entries
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 32, height: 32)
                    Text("Jotring").font(.system(size: 20, weight: .bold, design: .rounded)).tracking(-0.7)
                }.padding(.leading, 7).padding(.bottom, 24)
                Text("Library").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.leading, 11).padding(.bottom, 5)
                navigation("Notes", "note.text", .notes)
                if account.session == nil { navigation("Sign in", "person.crop.circle", .account) }
                navigation("Lists", "checklist", .lists)
                navigation("Reminders", "bell", .reminders)
                navigation("Chat", "bubble.left.and.bubble.right", .recall)
                Text("Ring").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.leading, 11).padding(.top, 19).padding(.bottom, 4)
                navigation("Ring controls", "switch.2", .ringControls)
                Spacer(minLength: 10)
                HStack(spacing: 0) {
                    Button { devicesOpen.toggle() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "iphone").frame(width: 18)
                            Text("Phones")
                            TimelineView(.periodic(from: .now, by: 5)) { tick in
                                let online = !inbox.connectedPhones(at: tick.date).isEmpty
                                Image(systemName: online ? "circle.fill" : "circle")
                                    .font(.system(size: 7, weight: .semibold))
                                    .foregroundStyle(online ? IndexStyle.connected : IndexStyle.muted)
                                    .accessibilityLabel(online ? "Connected" : "Offline")
                            }
                        }.padding(.horizontal, 8).frame(height: 30)
                    }.buttonStyle(DeskRowStyle()).accessibilityLabel("Phones")
                        .help("Connected phones")
                        .popover(isPresented: $devicesOpen) { DeviceList(inbox: inbox) }
                    Spacer()
                    Button { pairing = true } label: { Image(systemName: "plus").frame(width: 26, height: 26) }
                        .buttonStyle(DeskRowStyle()).accessibilityLabel("Pair phone").help("Pair phone")
                }.foregroundStyle(.secondary)
            }.padding(.horizontal, 10).padding(.top, 42).padding(.bottom, 14)
                .frame(width: 178).background(DeskStyle.sidebar)
            VStack(spacing: 0) {
                switch page {
                case .ringControls: RingControlsView(controls: inbox.ringControls, inbox: inbox) { pairing = true }
                case .account, .recall, .lists, .reminders:
                    DeskCloudView(account: account, inbox: inbox, page: page, selectedItem: selectedItem, searchingNotes: $searchOpen, query: $chatDraft, openOriginal: { id in cloudNote = id; page = .notes }) { item in
                        selectedItem = item.id
                        page = item.due_at == nil ? .lists : .reminders
                    }.id(page)
                case .notes:
                    if account.session != nil {
                        DeskCloudView(account: account, inbox: inbox, page: .notes, searchingNotes: $searchOpen, query: $chatDraft, initialNote: cloudNote)
                    } else if let reading, let entry = all.first(where: { $0.id == reading }) {
                        reader(entry)
                    } else {
                        library(all)
                    }
                }
                if inbox.capture != .idle || !inbox.status.isEmpty {
                    Label(inbox.capture == .idle ? inbox.status : inbox.captureLabel,
                          systemImage: inbox.capture == .idle ? "info.circle" : "waveform")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DeskStyle.inset).padding(.vertical, 7)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DeskStyle.page).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(IndexStyle.rule.opacity(0.65), lineWidth: 1).allowsHitTesting(false) }
                .padding(8)
        }.background(IndexStyle.paper).ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 620, minHeight: 440)
        .background(Button("Find entry") { beginSearch() }.keyboardShortcut("f").hidden())
        .sheet(isPresented: $pairing, onDismiss: inbox.closePairingCode) {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Pair a phone").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Done") { pairing = false }.deskPointer().keyboardShortcut(.cancelAction)
                }
                PairControls(inbox: inbox)
            }.padding(DeskStyle.inset).frame(width: 448).background(DeskStyle.page).onAppear { inbox.showPairingCode() }
        }
    }

    private func openReminder() {
        selectedItem = ReminderDelegate.reminderID
        page = .reminders
        ReminderDelegate.openingReminders = false
        ReminderDelegate.reminderID = nil
    }

    private func navigation(_ title: String, _ icon: String, _ destination: DeskPage) -> some View {
        let selected = page == destination
        return Button {
            selectedItem = nil
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { page = destination }
            cloudNote = nil
            reading = nil
            search = ""
            searchOpen = false
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? IndexStyle.accent : IndexStyle.muted).frame(width: 17)
                Text(title).font(.system(size: 14, weight: selected ? .semibold : .regular)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer()
            }.padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 7).fill(DeskStyle.selection)
                            .overlay(alignment: .leading) { Capsule().fill(IndexStyle.accent).frame(width: 3, height: 16) }
                            .matchedGeometryEffect(id: "selectedPage", in: sidebarSelection)
                    }
                }
        }.buttonStyle(DeskRowStyle()).accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func beginSearch() {
        page = .notes
        reading = nil
        searchOpen = true
        DispatchQueue.main.async { searching = true }
    }

    private func endSearch() { search = ""; searchOpen = false; searching = false }

    private func library(_ all: [DeskEntry]) -> some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = all.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
        let groups = Dictionary(grouping: visible) { Calendar.current.startOfDay(for: $0.capture.created) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                if searchOpen {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find an entry", text: $search).textFieldStyle(.plain).focused($searching)
                        .font(.system(size: 17)).onExitCommand { endSearch() }
                    Button { endSearch() } label: { Image(systemName: "xmark.circle.fill").frame(width: 24, height: 24) }
                        .buttonStyle(DeskRowStyle()).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                } else {
                    DeskTitle("Notes")
                    Text(visible.count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel("\(visible.count) entries")
                    Spacer()
                    Button { beginSearch() } label: { Image(systemName: "magnifyingglass").frame(width: 28, height: 28) }
                        .buttonStyle(DeskRowStyle()).foregroundStyle(.secondary).accessibilityLabel("Find an entry").help("Find an entry (⌘F)")
                }
            }.frame(minHeight: 42).padding(.horizontal, DeskStyle.inset).padding(.top, 22).padding(.bottom, 8)
            if visible.isEmpty {
                VStack(spacing: 8) {
                    Text(all.isEmpty ? "Your notebook is empty" : "No matching entries").font(.headline)
                    if all.isEmpty {
                        Text("Open Jotring on your paired iPhone to sync entries.").foregroundStyle(.secondary)
                    } else {
                        Button("Show all entries") { page = .notes; endSearch() }.deskPointer()
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                            HStack(spacing: 10) {
                                Text(deskDayLabel(day)).font(.system(size: 13, weight: .semibold))
                                Rectangle().fill(.primary.opacity(0.09)).frame(height: 1).accessibilityHidden(true)
                                if Calendar.current.isDateInToday(day) || Calendar.current.isDateInYesterday(day) {
                                    Text(day.formatted(.dateTime.month(.abbreviated).day()))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.top, 19).padding(.bottom, 6)
                            ForEach(groups[day] ?? []) { item in
                                EntryRow(item: item) { reading = item.id }
                            }
                        }
                    }.padding(.horizontal, DeskStyle.inset).padding(.bottom, 24)
                }.scrollIndicators(DeskStyle.readingIndicators)
            }
        }
    }

    private func reader(_ item: DeskEntry) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { reading = nil } label: { Label("Back", systemImage: "chevron.left") }
                .buttonStyle(DeskRowStyle()).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
            DeskTitle("Note")
            Text([item.capture.created.formatted(), inbox.phones.first { $0.id == item.phone }?.phone.name]
                .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            readingText(item.title)
            CopyButton(text: item.title)
        }.padding(DeskStyle.inset)
    }

    private func readingText(_ text: String) -> some View {
        ScrollView {
            Text(text).font(.system(size: 17)).lineSpacing(5).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.scrollIndicators(DeskStyle.readingIndicators).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EntryRow: View {
    let item: DeskEntry
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(item.title).font(.system(size: 15)).lineSpacing(2).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(item.capture.created.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.vertical, 10).padding(.horizontal, 6).contentShape(Rectangle())
        }.buttonStyle(DeskRowStyle())
    }
}

struct CopyButton: View {
    let text: String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }.deskPointer()
            .disabled(text.isEmpty)
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(nanoseconds: 1_500_000_000); copied = false } catch {}
            }
    }
}

private struct DeviceList: View {
    @ObservedObject var inbox: Inbox
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Phones").font(.title3.weight(.semibold))
                    Text("Pebble Index 01").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let url = Bundle.main.url(forResource: "ring", withExtension: "png"), let ring = NSImage(contentsOf: url) {
                    Image(nsImage: ring).resizable().scaledToFit().frame(width: 38, height: 38)
                }
            }
            Divider()
            TimelineView(.periodic(from: .now, by: 5)) { tick in
                let connected = inbox.connectedPhones(at: tick.date)
                if connected.isEmpty {
                    Text("No phones connected").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(connected) { device in
                                HStack(spacing: 9) {
                                    Image(systemName: device.phone.platform == "ios" ? "iphone" : "apps.iphone")
                                        .frame(width: 20)
                                    Text(device.phone.name)
                                    Spacer()
                                    Text("Connected").font(.caption).foregroundStyle(IndexStyle.connected)
                                }
                            }
                        }
                    }.frame(height: min(174, CGFloat(connected.count) * 32))
                }
            }
        }.padding(18).frame(width: 310)
    }
}

private struct PairControls: View {
    @ObservedObject var inbox: Inbox
    var body: some View {
        if let invite = inbox.invitation, let image = Self.qrImage(invite) {
            HStack(spacing: 18) {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: 128, height: 128)
                    .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 8)).accessibilityLabel("One-time phone pairing code")
                VStack(alignment: .leading, spacing: 10) {
                    Text("On your phone, go to Mac connection → Scan Mac code.")
                    Text("Valid for two minutes.").font(.caption).foregroundStyle(IndexStyle.muted)
                }
            }
        } else {
            Button("Pair phone…") { inbox.showPairingCode() }.deskPointer()
            if inbox.token.isEmpty { Text(inbox.status) }
        }
    }

    private static func qrImage(_ invite: PairingInvite) -> NSImage? {
        guard let text = invite.qrText else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: output.extent.size)
    }
}

func deskDayLabel(_ day: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(day) { return "Today" }
    if calendar.isDateInYesterday(day) { return "Yesterday" }
    if calendar.isDate(day, equalTo: Date(), toGranularity: .year) {
        return day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }
    return day.formatted(date: .abbreviated, time: .omitted)
}

private struct DeskDictationHistory: View {
    @ObservedObject var inbox: Inbox
    @ObservedObject var account: DeskAccount

    @State private var correcting: Inbox.Dictation?
    @State private var corrected = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if inbox.dictations.isEmpty {
                Text("No recent dictations")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                List(inbox.dictations) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            if item.date != .distantPast {
                                Text(item.date, format: .dateTime.month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            CopyButton(text: item.text)
                            Menu {
                                if account.session != nil {
                                    Button("Remember a spelling…") { corrected = item.text; correcting = item }
                                    let noteID = "dictation-" + item.id
                                    let alreadyAdded = account.notes.contains { $0.id == noteID || $0.id == item.id }
                                    Button(alreadyAdded ? "Already in Notes" : "Add to Notes") {
                                        guard !alreadyAdded else { return }
                                        _ = account.save(id: noteID, text: item.text)
                                    }.disabled(alreadyAdded)
                                }
                                Button("Remove from history", role: .destructive) { inbox.removeDictation(item.id) }
                            } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).deskPointer().fixedSize().accessibilityLabel("Dictation actions")
                        }
                        Text(item.text).textSelection(.enabled)
                    }.padding(.vertical, 6)
                }.listStyle(.plain).scrollContentBackground(.hidden)
            }
        }.padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $correcting) { item in
            VStack(alignment: .leading, spacing: 14) {
                Text("Remember a spelling").font(.headline)
                Text("Correct a name or term in this dictation.").foregroundStyle(.secondary)
                TextEditor(text: $corrected).frame(minHeight: 72)
                let rule = Spelling.suggestion(before: item.text, after: corrected)
                if let rule { Text("“" + rule.heard + "” → “" + rule.spelling + "”").font(.callout) }
                HStack {
                    Spacer()
                    Button("Cancel") { correcting = nil }.deskPointer().keyboardShortcut(.cancelAction)
                    Button("Remember") {
                        if let rule { account.remember(rule) }
                        correcting = nil
                    }.deskPointer().disabled(rule == nil || account.session == nil).keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 380)
        }
        .onChange(of: account.session?.user) { _ in correcting = nil }
    }
}
