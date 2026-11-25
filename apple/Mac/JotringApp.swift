import SwiftUI
import CoreImage.CIFilterBuiltins
import UserNotifications

fileprivate final class ReminderDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    fileprivate static var openingReminders = false
    fileprivate static var reminderID: String?
    static let opened = Notification.Name("JotringOpenReminders")
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            Self.openingReminders = true
            Self.reminderID = response.notification.request.content.userInfo["itemId"] as? String
            NotificationCenter.default.post(name: Self.opened, object: nil)
            completion()
        }
    }
}

@main struct JotringApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(ReminderDelegate.self) private var reminderDelegate
    @StateObject private var inbox = Inbox()
    @StateObject private var account = DeskAccount()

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
                .onChange(of: account.session) { _ in inbox.closeRecallPreview() }
        }
        .defaultSize(width: 800, height: 570)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            DeskMenu(inbox: inbox)
        } label: {
            Group {
                if inbox.capture == .idle {
                    Image(nsImage: Self.menuIcon).accessibilityLabel("Jotring")
                } else {
                    Label(inbox.capture.label, systemImage: inbox.capture == .recording ? "record.circle" : "waveform")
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
        if inbox.capture != .idle { Text(inbox.capture.label) }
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
    case notes, dictation, account, recall, lists, reminders
}

private enum DeskStyle {
    static let page = IndexStyle.adaptive(0xFEFDFC, 0x202022)
    static let sidebar = IndexStyle.adaptive(0xF1F0EE, 0x28282B)
    static let selection = IndexStyle.adaptive(0xE0DFDC, 0x404043)
    static let inset: CGFloat = 28
}

struct DeskNotebook: View {
    @ObservedObject var inbox: Inbox
    @ObservedObject var account: DeskAccount
    @State private var page = DeskPage.notes
    @State private var selectedItem: String?
    @State private var chatDraft = ""
    @AppStorage("JotringAccountWelcomeComplete") private var welcomeComplete = false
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
                notebook
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 54, height: 54)
                        Text("Welcome to Jotring").font(.largeTitle.weight(.semibold))
                        DeskSignIn(account: account)
                        if let message = account.message { Text(message).font(.callout).foregroundStyle(.secondary) }
                        Button("Continue without an account") { welcomeComplete = true }
                            .buttonStyle(.link).disabled(account.authenticating)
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
            if user != nil { welcomeComplete = true }; page = .notes; selectedItem = nil; chatDraft = ""; reading = nil; endSearch()
        }
    }

    private var notebook: some View {
        let all = entries
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 26, height: 26)
                    Text("Jotring").font(.system(size: 17, weight: .semibold)).tracking(-0.5)
                }.padding(.leading, 7).padding(.bottom, 24)
                Text("Library").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.leading, 11).padding(.bottom, 5)
                navigation("Notes", "note.text", .notes)
                if account.session == nil { navigation("Sign in", "person.crop.circle", .account) }
                navigation("Lists", "checklist", .lists)
                navigation("Reminders", "bell", .reminders)
                navigation("Chat", "bubble.left.and.bubble.right", .recall)
                Divider().padding(.horizontal, 9).padding(.vertical, 12)
                navigation("Dictation", "waveform", .dictation)
                Spacer(minLength: 10)
                HStack(spacing: 0) {
                    Button { devicesOpen.toggle() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "iphone").frame(width: 18)
                            Text("Phones")
                            TimelineView(.periodic(from: .now, by: 5)) { tick in
                                let online = !inbox.connectedPhones(at: tick.date).isEmpty
                                Circle().fill(online ? Color.green : Color.secondary.opacity(0.55)).frame(width: 6, height: 6)
                                    .accessibilityLabel(online ? "Connected" : "Offline")
                            }
                        }.padding(.horizontal, 8).frame(height: 30)
                    }.buttonStyle(.plain).accessibilityLabel("Phones")
                        .help("Connected phones")
                        .popover(isPresented: $devicesOpen) { DeviceList(inbox: inbox) }
                    Spacer()
                    Button { pairing = true } label: { Image(systemName: "plus").frame(width: 26, height: 26) }
                        .buttonStyle(.plain).accessibilityLabel("Pair phone").help("Pair phone")
                }.foregroundStyle(.secondary)
            }.padding(.horizontal, 10).padding(.top, 42).padding(.bottom, 10)
                .frame(width: 165).background(DeskStyle.sidebar)
            Divider()
            VStack(spacing: 0) {
                switch page {
                case .dictation: dictation
                case .account, .recall, .lists, .reminders:
                    DeskCloudView(account: account, inbox: inbox, page: page, selectedItem: selectedItem, searchingNotes: $searchOpen, query: $chatDraft) { item in
                        selectedItem = item.id
                        page = item.due_at == nil ? .lists : .reminders
                    }.id(page)
                case .notes:
                    if account.session != nil {
                        DeskCloudView(account: account, inbox: inbox, page: .notes, searchingNotes: $searchOpen, query: $chatDraft)
                    } else if let reading, let entry = all.first(where: { $0.id == reading }) {
                        reader(entry)
                    } else {
                        library(all)
                    }
                }
                if inbox.capture != .idle || !inbox.status.isEmpty {
                    Label(inbox.capture == .idle ? inbox.status : inbox.capture.label,
                          systemImage: inbox.capture == .idle ? "info.circle" : "waveform")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DeskStyle.inset).padding(.vertical, 7)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(DeskStyle.page)
        }.ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 560, minHeight: 368)
        .background(Button("Find entry") { beginSearch() }.keyboardShortcut("f").hidden())
        .sheet(isPresented: $pairing, onDismiss: inbox.closePairingCode) {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Pair a phone").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Done") { pairing = false }.keyboardShortcut(.cancelAction)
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
            page = destination
            reading = nil
            search = ""
            searchOpen = false
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? IndexStyle.accent : .secondary).frame(width: 17)
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer()
            }.padding(.horizontal, 10).frame(height: 31).contentShape(Rectangle())
                .background(selected ? DeskStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).accessibilityLabel(destination == .dictation ? "Latest dictation" : title).accessibilityAddTraits(selected ? .isSelected : [])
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
                    Button { endSearch() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                } else {
                    Text("Notes").font(.system(size: 23, weight: .semibold)).tracking(-0.6)
                    Text(visible.count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel("\(visible.count) entries")
                    Spacer()
                    Button { beginSearch() } label: { Image(systemName: "magnifyingglass").frame(width: 28, height: 28) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Find an entry").help("Find an entry (⌘F)")
                }
            }.frame(height: 33).padding(.horizontal, DeskStyle.inset).padding(.top, 22).padding(.bottom, 8)
            if visible.isEmpty {
                VStack(spacing: 8) {
                    Text(all.isEmpty ? "Your notebook is empty" : "No matching entries").font(.headline)
                    if all.isEmpty {
                        Text("Open Jotring on your paired iPhone to sync entries.").foregroundStyle(.secondary)
                    } else {
                        Button("Show all entries") { page = .notes; endSearch() }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                            HStack(spacing: 10) {
                                Text(dayLabel(day)).font(.system(size: 13, weight: .semibold))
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
                }.scrollIndicators(.never)
            }
        }
    }

    private func dayLabel(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        if calendar.isDate(day, equalTo: Date(), toGranularity: .year) {
            return day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        }
        return day.formatted(date: .abbreviated, time: .omitted)
    }

    private func reader(_ item: DeskEntry) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { reading = nil } label: { Label("Back", systemImage: "chevron.left") }
                .buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
            Text("Note").font(.title2.weight(.semibold))
            Text([item.capture.created.formatted(), inbox.phones.first { $0.id == item.phone }?.phone.name]
                .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            readingText(item.title)
            CopyButton(text: item.title)
        }.padding(DeskStyle.inset)
    }

    private var dictation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Latest dictation").font(.title2.weight(.semibold))
            if let date = inbox.latestDate {
                Text(date.formatted()).font(.caption).foregroundStyle(.secondary)
            }
            readingText(inbox.latest.isEmpty ? "Click a text field on your Mac and dictate with your ring." : inbox.latest)
            HStack {
                Toggle("Auto-insert text", isOn: $inbox.automatic)
                Spacer()
                CopyButton(text: inbox.latest)
            }
            if inbox.automatic && !inbox.accessibilityGranted {
                Button("Allow Accessibility…") { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }
            }
        }.padding(DeskStyle.inset)
    }

    private func readingText(_ text: String) -> some View {
        ScrollView {
            Text(text).font(.system(size: 17)).lineSpacing(5).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.scrollIndicators(.never).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EntryRow: View {
    let item: DeskEntry
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(item.title).font(.system(size: 15)).lineSpacing(2).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(item.capture.created.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.vertical, 10).padding(.horizontal, 6).contentShape(Rectangle())
                .background(.primary.opacity(hovering ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).onHover { hovering = $0 }
    }
}

private struct CopyButton: View {
    let text: String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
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
                                    Text("Connected").font(.caption).foregroundStyle(.green)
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
                    Text("On your phone, open Mac connection and tap Scan Mac code.")
                    Text("Valid for two minutes.").font(.caption).foregroundStyle(IndexStyle.muted)
                }
            }
        } else {
            Button("Pair phone…") { inbox.showPairingCode() }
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
