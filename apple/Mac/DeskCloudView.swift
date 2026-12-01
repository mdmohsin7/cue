import SwiftUI
import AuthenticationServices
import CryptoKit

struct DeskCloudView: View {
    @ObservedObject var account: DeskAccount
    @ObservedObject var inbox: Inbox
    let page: DeskPage
    var selectedItem: String?
    private var recall: Bool { page == .recall }
    private var isCollection: Bool { page == .lists || page == .reminders }
    private var title: String {
        switch page {
        case .lists: return "Lists"
        case .reminders: return "Reminders"
        case .recall: return "Chat"
        case .account: return "Account"
        default: return "Notes"
        }
    }
    @Binding var searchingNotes: Bool
    @Binding var query: String
    var openItem: (ChecklistItem) -> Void = { _ in }
    @State private var filter = ""
    @FocusState private var searchFocused: Bool
    private struct Draft: Identifiable { let id: String; let text: String; let existing: Bool }
    @State private var draft: Draft?
    @State private var reading: String?
    @State private var addingItem = false
    @FocusState private var composerFocused: Bool
    @State private var source: RecallSource?
    @State private var showAccount = false
    @State private var sourcesForTurn: String?
    @State private var historyStartVisible = false
    @State private var nearLatestTurn = true
    @State private var followNextTurn = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if recall {
                    Text(title).font(.system(size: 22, weight: .semibold)).tracking(-0.5).accessibilityAddTraits(.isHeader)
                } else { DeskTitle(title).fixedSize(horizontal: true, vertical: false) }
                Spacer()
                if account.session != nil {
                    if page == .reminders && !account.remindersEnabled {
                        Button { Task { await account.enableReminders() } } label: {
                            Image(systemName: "bell.badge")
                        }.buttonStyle(DeskActionButton()).help("Enable reminder notifications on this Mac")
                            .accessibilityLabel("Enable reminder notifications on this Mac")
                    }
                    if isCollection {
                        Button { addingItem = true } label: {
                            ViewThatFits(in: .horizontal) {
                                Label(page == .lists ? "Add item" : "Add reminder", systemImage: "plus").fixedSize()
                                Image(systemName: "plus")
                            }
                        }.buttonStyle(DeskActionButton(prominent: true))
                            .accessibilityLabel(page == .lists ? "Add list item" : "Add reminder")
                            .help(page == .lists ? "Add list item" : "Add reminder")
                    }
                    if page == .notes {
                        Button { draft = Draft(id: UUID().uuidString, text: "", existing: false) } label: {
                            ViewThatFits(in: .horizontal) {
                                Label("New note", systemImage: "square.and.pencil").fixedSize()
                                Image(systemName: "square.and.pencil")
                            }
                        }.buttonStyle(DeskActionButton(prominent: true)).help("New note").accessibilityLabel("New note")
                        Button { searchingNotes.toggle() } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(DeskActionButton()).help("Search notes").accessibilityLabel("Search notes")
                    }
                    Button { showAccount.toggle() } label: { Image(systemName: "person.crop.circle").frame(width: 28, height: 28) }
                        .buttonStyle(DeskRowStyle()).font(.system(size: 16)).foregroundStyle(.secondary)
                        .accessibilityLabel("Account").popover(isPresented: $showAccount) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(account.session?.email ?? "").font(.headline)
                                if let server = account.session?.server, server != DeskSignIn.defaultServer {
                                    Text(server.host ?? "Self-hosted").foregroundStyle(.secondary)
                                }
                                if !account.mirror.pending.isEmpty { Text("Changes are saved on this Mac and will sync automatically.") }
                                Button("Sign out") { showAccount = false; Task { await account.signOut() } }.deskPointer()
                            }.padding()
                        }
                }
            }
            if account.session == nil { DeskSignIn(account: account) }
            else if isCollection || recall { conversationView }
            else {
                if searchingNotes {
                    TextField("Search notes", text: $filter).textFieldStyle(.roundedBorder)
                        .focused($searchFocused).onAppear { searchFocused = true }.onExitCommand { searchingNotes = false }
                }
                let query = searchingNotes ? filter.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let notes = query.isEmpty ? account.notes : account.notes.filter { $0.text.localizedStandardContains(query) || $0.image_description?.localizedStandardContains(query) == true }
                if notes.isEmpty {
                    Spacer()
                    Text(account.notes.isEmpty ? (account.syncing ? "Loading your notes…" : "No notes yet") : "No matching notes").foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).frame(maxWidth: 360).frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    if let reading, let note = notes.first(where: { $0.id == reading }) {
                        HStack {
                            Button { self.reading = nil } label: { Label("Back", systemImage: "chevron.left") }
                                .buttonStyle(DeskRowStyle()).keyboardShortcut(.cancelAction)
                            Spacer()
                            CopyButton(text: note.text)
                            Button("Edit") { draft = Draft(id: note.id, text: note.text, existing: true) }.deskPointer()
                        }
                        Text(note.createdDate.formatted()).font(.caption).foregroundStyle(.secondary)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                if let file = account.windowImage(for: note.id), let image = NSImage(contentsOf: file) {
                                    Button { NSWorkspace.shared.open(file) } label: {
                                        Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 360)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }.buttonStyle(.plain).deskPointer().accessibilityLabel("Open window screenshot")
                                }
                                if account.mirror.imageUploads?.contains(note.id) == true {
                                    let missing = account.windowImage(for: note.id) == nil
                                    Text(missing ? "The screenshot file is missing on this Mac." :
                                         account.mirror.imageRetries?[note.id] != nil ? "Saved on this Mac. Screenshot upload will retry." : "Saved on this Mac. Syncing screenshot…")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if note.id.hasPrefix("saved-image-"), account.windowImage(for: note.id) == nil {
                                    WindowImagePreview { try await account.fetchWindowImage(note.id) }.id(note.id)
                                }
                                if let capture = SavedCaptureNote(id: note.id, text: note.text) {
                                    SavedCaptureDetail(note: capture)
                                } else {
                                    Text(note.text).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                LinkedNoteActions(account: account, noteID: note.id).id(note.id)
                            }
                        }
                    } else {
                        let grouped = Dictionary(grouping: notes) { Calendar.current.startOfDay(for: $0.createdDate) }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(grouped.keys.sorted(by: >), id: \.self) { day in
                                    Text(deskDayLabel(day)).font(.headline).foregroundStyle(.secondary)
                                        .accessibilityAddTraits(.isHeader).padding(.top, 18).padding(.bottom, 6)
                                    ForEach(grouped[day] ?? []) { note in
                                        Button { reading = note.id } label: {
                                            let file = account.windowImage(for: note.id)
                                            let isImage = note.id.hasPrefix("saved-image-") || file != nil
                                            HStack(alignment: isImage ? .center : .firstTextBaseline, spacing: 12) {
                                                if isImage, let scope = account.notebookScope {
                                                    let imageKey = scope + "/" + note.id
                                                    if !query.isEmpty, let match = ScreenshotSearchMatch(text: note.text, description: note.image_description, query: query) {
                                                        ScreenshotSearchResult(match: match, cacheKey: imageKey, localFile: file) {
                                                            try await account.fetchWindowImage(note.id)
                                                        }.id(imageKey)
                                                    } else {
                                                        VStack(alignment: .leading, spacing: 3) {
                                                            if let capture = SavedCaptureNote(id: note.id, text: note.text) {
                                                                Text(capture.title).font(.headline).lineLimit(2)
                                                                Text(capture.annotation.isEmpty ? capture.source : capture.annotation)
                                                                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                                                            } else {
                                                                Text(note.text).lineLimit(2)
                                                            }
                                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                                        ScreenshotThumbnail(cacheKey: imageKey, localFile: file, size: CGSize(width: 80, height: 60)) {
                                                            try await account.fetchWindowImage(note.id)
                                                        }.id(imageKey)
                                                    }
                                                } else {
                                                    Text(note.text).font(.system(size: 15)).lineSpacing(2)
                                                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                                Text(note.createdDate, format: .dateTime.hour().minute())
                                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                            }.padding(.horizontal, 8).padding(.vertical, 12).contentShape(Rectangle())
                                        }.buttonStyle(DeskRowStyle())
                                    }
                                }
                            }
                        }.scrollIndicators(DeskStyle.readingIndicators)
                    }
                }
                if !account.mirror.pending.isEmpty {
                    Text("\(account.mirror.pending.count) pending · Saved on this Mac").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let message = account.message { Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
        }.padding(.horizontal, DeskStyle.inset).padding(.top, DeskStyle.inset).padding(.bottom, 18)
        .frame(maxWidth: DeskStyle.column)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(item: $draft) { value in
            AccountNoteEditor(account: account, noteID: value.id, text: value.text, original: value.text, existing: value.existing, remember: account.remember, summarize: account.summarize) { text, deleted in
                account.save(id: value.id, text: text, deleted: deleted)
            }
        }
        .sheet(isPresented: $addingItem) {
            NewChecklistItem(account: account, reminder: page == .reminders)
        }
        .sheet(item: $source) { value in
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Source passage").font(.headline)
                    Spacer()
                    Button("Done") { source = nil }.deskPointer().keyboardShortcut(.cancelAction)
                }
                Text(Date(timeIntervalSince1970: Double(value.created_at) / 1000), format: .dateTime)
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if value.id.hasPrefix("saved-image-"), let note = account.mirror.notes[value.id], !note.deleted {
                            if let url = account.windowImage(for: value.id) {
                                Button("Open saved screenshot") { NSWorkspace.shared.open(url) }
                            } else {
                                WindowImagePreview { try await account.fetchWindowImage(value.id) }.id(value.id)
                            }
                        }
                        if let url = inbox.pageSource(value.id) { Link("Open original", destination: url) }
                        Text(value.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        if let note = account.mirror.notes[value.id], !note.deleted, note.text != value.text {
                            DisclosureGroup("Full note") { Text(note.text).textSelection(.enabled) }
                        }
                        LinkedNoteActions(account: account, noteID: value.id).id(value.id)
                    }
                }
            }.padding(22).frame(minWidth: 360, minHeight: 210)
        }
        .onChange(of: filter) { _ in reading = nil }
        .onChange(of: account.session?.user) { _ in reading = nil; draft = nil; source = nil; query = ""; addingItem = false }
    }

    private var conversationView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isCollection {
                checklist
                if page == .reminders, let notice = account.reminderNotice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            } else {
                transcript
                composer
            }
            if let error = account.recallError { Text(error).font(.callout).foregroundStyle(.secondary) }
            if let error = account.conversationLoadError {
                HStack {
                    Text(error).font(.callout).foregroundStyle(.secondary)
                    Button("Retry") { Task { await account.loadConversation() } }.deskPointer()
                }
            }
        }
        .frame(maxWidth: recall ? 540 : 640).frame(maxWidth: .infinity)
        .task(id: account.session) {
            await account.loadConversation()
            if recall, let draft = account.mirror.chatDraft, query.isEmpty { query = draft.query }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                if NSApp.isActive { await account.loadConversation() }
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 12) {
            TextField("Message Jotring", text: $query, axis: .vertical)
                .font(.system(size: 14)).lineLimit(1...5).textFieldStyle(.plain)
                .padding(.vertical, 5).focused($composerFocused).onSubmit(ask)
            if account.recalling { ProgressView().controlSize(.small).frame(width: 32, height: 32).accessibilityLabel("Waiting for reply") }
            else {
                let empty = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(action: ask) {
                    Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold))
                        .foregroundStyle(empty ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(nsColor: .windowBackgroundColor)))
                        .frame(width: 30, height: 30).background(empty ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.primary), in: Circle())
                }.buttonStyle(DeskRowStyle()).disabled(empty).accessibilityLabel("Send message").help("Send message")
            }
        }.padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 5)
            .background(DeskStyle.surface, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.primary.opacity(0.12)))
    }

    private var transcript: some View {
        let turns = account.conversation.turns
        return Group {
            if turns.isEmpty {
                VStack(alignment: .leading, spacing: 19) {
                    Text("Ask your notebook").font(.system(size: 28, weight: .semibold)).tracking(-0.8)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(["Summarize today’s notes", "Help me make a packing list"], id: \.self) { prompt in
                            Button { query = prompt; composerFocused = true } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "arrow.up.left").foregroundStyle(.secondary)
                                    Text(prompt)
                                }.padding(.vertical, 6)
                            }.buttonStyle(DeskRowStyle())
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            if let before = account.conversation.older_before {
                                EarlierMessages(automatic: !nearLatestTurn) {
                                    let anchor = turns.first?.id
                                    try await account.earlierMessages(before: before)
                                    if historyStartVisible, let anchor {
                                        await Task.yield()
                                        proxy.scrollTo(anchor, anchor: .top)
                                    }
                                }
                                .onAppear { historyStartVisible = true }
                                .onDisappear { historyStartVisible = false }
                            }
                            ForEach(Array(turns.enumerated()), id: \.element.id) { index, turn in
                                let date = Date(timeIntervalSince1970: Double(turn.created_at) / 1000)
                                if index == 0 || !Calendar.current.isDate(date, inSameDayAs: Date(timeIntervalSince1970: Double(turns[index - 1].created_at) / 1000)) {
                                    Text(dayLabel(date))
                                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity).padding(.top, 7)
                                }
                                chatTurn(turn).id(turn.id)
                            }
                            Color.clear.frame(height: 1).id("end-of-chat")
                                .onAppear { nearLatestTurn = true }.onDisappear { nearLatestTurn = false }
                        }.padding(.horizontal, 2).padding(.vertical, 6)
                    }.scrollIndicators(DeskStyle.readingIndicators).onAppear { proxy.scrollTo("end-of-chat", anchor: .bottom) }
                        .onChange(of: turns.last?.id) { _ in
                            if nearLatestTurn || followNextTurn { proxy.scrollTo("end-of-chat", anchor: .bottom) }
                            followNextTurn = false
                        }
                }
            }
        }
    }

    private func dayLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func chatTurn(_ turn: ChatTurn) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Spacer(minLength: 40)
                Text(turn.question).font(.system(size: 14)).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(DeskStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: 385, alignment: .trailing)
            }
            Text(turn.answer).font(.system(size: 14)).lineSpacing(2)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            let liveItems = (turn.item_changes ?? []).filter { $0.removed != true }.compactMap { change in
                account.conversation.items.first { $0.id == change.id }
            }
            ForEach(liveItems) { item in
                Button { openItem(item) } label: {
                    HStack {
                        Label(item.title, systemImage: item.due_at == nil ? "checklist" : "bell")
                        if let due = item.due_at {
                            Text(Date(timeIntervalSince1970: Double(due) / 1000), format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                        .lineLimit(2)
                }.buttonStyle(.link).deskPointer().help(item.due_at == nil ? "Open in Lists" : "Open in Reminders")
            }
            if !turn.sources.isEmpty { sourceButton(turn) }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Button("Copy reply") { copyReply(turn) }
            Button("Insert in an app…") { previewReply(turn) }
        }
        .accessibilityAction(named: "Copy reply") { copyReply(turn) }
        .accessibilityAction(named: "Insert in an app") { previewReply(turn) }
    }

    private func copyReply(_ turn: ChatTurn) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(turn.answer, forType: .string)
    }

    private func previewReply(_ turn: ChatTurn) {
        _ = inbox.previewRecall(query: turn.question, answer: turn.answer, sources: turn.sources)
    }

    private func sourceButton(_ turn: ChatTurn) -> some View {
        Button { sourcesForTurn = turn.id } label: {
            Label(turn.sources.count == 1 ? "1 source" : "\(turn.sources.count) sources",
                  systemImage: "doc.on.doc")
                .font(.caption.weight(.medium)).padding(.horizontal, 9).padding(.vertical, 4)
                .overlay(Capsule().strokeBorder(.secondary.opacity(0.3)))
        }.buttonStyle(DeskRowStyle()).popover(isPresented: Binding(
            get: { sourcesForTurn == turn.id },
            set: { if !$0 { sourcesForTurn = nil } }
        )) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Source notes").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(turn.sources) { item in
                            Button { openSource(item) } label: {
                                Label(item.text, systemImage: "note.text").lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(DeskRowStyle())
                        }
                    }
                }.frame(maxHeight: min(240, CGFloat(turn.sources.count) * 46))
            }.padding(14).frame(width: 280)
        }
    }

    private func openSource(_ item: RecallSource) {
        sourcesForTurn = nil
        source = item
    }

    private var checklist: some View {
        let reminders = page == .reminders
        let items = account.conversation.items.filter { ($0.due_at != nil) == reminders }
        let groups = Dictionary(grouping: items) { item in
            reminders ? (item.done ? "Completed" : "Scheduled") : item.list
        }
        let sections = reminders ? ["Scheduled", "Completed"].filter { groups[$0] != nil } : groups.keys.sorted()
        return ScrollViewReader { proxy in
            ScrollView {
                if items.isEmpty {
                    if account.lastConversationFetch == .distantPast {
                        if account.conversationLoadError == nil { ProgressView().controlSize(.small) }
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: reminders ? "bell" : "checklist").font(.title).foregroundStyle(.secondary)
                            Text(reminders ? "No reminders yet" : "No list items yet").font(.headline)
                            Button(reminders ? "Add a reminder" : "Add a list item") { addingItem = true }.buttonStyle(.link).deskPointer()
                        }.padding(.top, 50)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(sections, id: \.self) { name in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(name).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 8).padding(.vertical, 6)
                                ForEach((groups[name] ?? []).sorted(by: orderItems)) { item in
                                    Button {
                                        let session = account.session
                                        Task {
                                            do { try await account.complete(item); account.recallError = nil }
                                            catch { if session == account.session { account.recallError = error.localizedDescription } }
                                        }
                                    } label: {
                                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                                            Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(item.done ? IndexStyle.accent : Color.secondary)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(item.title).strikethrough(item.done)
                                                if let due = item.due_at {
                                                    Text(Date(timeIntervalSince1970: Double(due) / 1000), format: .dateTime.month().day().hour().minute())
                                                        .font(.caption).foregroundStyle(.secondary)
                                                }
                                            }
                                        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                            .highlightedRow(selectedItem == item.id)
                                            .contentShape(Rectangle())
                                    }.buttonStyle(DeskRowStyle()).accessibilityValue(item.done ? "Completed" : "Open")
                                        .disabled(account.updatingItems.contains(item.id)).id(item.id)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.task(id: items.contains { $0.id == selectedItem } ? selectedItem : nil) {
                if let selectedItem { proxy.scrollTo(selectedItem, anchor: .center) }
            }
        }
    }

    private func orderItems(_ lhs: ChecklistItem, _ rhs: ChecklistItem) -> Bool {
        if lhs.done != rhs.done { return !lhs.done }
        if lhs.due_at != rhs.due_at { return (lhs.due_at ?? .max) < (rhs.due_at ?? .max) }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    private func ask() {
        let input = query
        guard !account.recalling, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        followNextTurn = true
        Task {
            if await account.send(input) {
                if query == input { query = "" }
            } else { followNextTurn = false }
        }
    }
}

private struct NewChecklistItem: View {
    @ObservedObject var account: DeskAccount
    let reminder: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var list = "Inbox"
    @State private var due = Date().addingTimeInterval(3600)
    @State private var requestID = UUID()
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(reminder ? "New reminder" : "New list item").font(.title2.weight(.semibold))
            TextField(reminder ? "What would you like to remember?" : "Item", text: $title)
                .textFieldStyle(.roundedBorder).focused($focused)
            if reminder { DatePicker("Remind me", selection: $due, in: Date.now...) }
            else {
                HStack {
                    Text("List")
                    TextField("List name", text: $list).textFieldStyle(.roundedBorder)
                    let names = Set(account.conversation.items.filter { $0.due_at == nil }.map(\.list)).sorted()
                    if !names.isEmpty {
                        Menu("Choose list") { ForEach(names, id: \.self) { name in Button(name) { list = name } } }.deskPointer()
                            .fixedSize()
                    }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.deskPointer().keyboardShortcut(.cancelAction)
                Button("Add") { add() }.deskPointer().keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (!reminder && list.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }.padding(24).frame(width: 390).disabled(saving).interactiveDismissDisabled(saving)
            .onAppear { focused = true }
            .onChange(of: title) { _ in resetRetry() }.onChange(of: list) { _ in resetRetry() }
            .onChange(of: due) { _ in resetRetry() }
    }

    private func resetRetry() { requestID = UUID(); error = nil }

    private func add() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await account.createItem(id: requestID, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                             list: reminder ? "Reminders" : list.trimmingCharacters(in: .whitespacesAndNewlines),
                                             due: reminder ? due : nil)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct DeskSignIn: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var account: DeskAccount
    static let defaultServer = (Bundle.main.object(forInfoDictionaryKey: "JotringServerURL") as? String)
        .flatMap { try? DeskAccountAPI.server($0) }
    @AppStorage("JotringAccountServer") private var savedServer = ""
    @State private var serverDraft = ""
    @State private var choosingServer = false
    @State private var appleRequest: (nonce: String, origin: URL)?

    private var server: String { savedServer.isEmpty ? Self.defaultServer?.absoluteString ?? "" : savedServer }
    private var customServer: Bool { !savedServer.isEmpty && (try? DeskAccountAPI.server(savedServer)) != Self.defaultServer }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in to see your notes on this Mac and chat about them.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let entitlements = Bundle.main.object(forInfoDictionaryKey: "JotringAppleSignIn") as? String,
               !entitlements.isEmpty, let origin = try? DeskAccountAPI.server(server), origin == Self.defaultServer {
                SignInWithAppleButton(.continue) { request in
                    do {
                        let nonce = try LoginProof.random()
                        appleRequest = (nonce, origin)
                        request.requestedScopes = [.email, .fullName]
                        request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
                    } catch { appleRequest = nil; account.message = error.localizedDescription }
                } onCompletion: { result in
                    guard let pending = appleRequest else { return }
                    appleRequest = nil
                    do {
                        let authorization = try result.get()
                        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                              let data = credential.identityToken, let token = String(data: data, encoding: .utf8) else {
                            throw AccountError.message("Apple did not return an identity token.")
                        }
                        var identity: [String: Any] = ["token": token, "nonce": pending.nonce]
                        if let name = credential.fullName {
                            identity["user"] = ["name": ["firstName": name.givenName ?? "", "lastName": name.familyName ?? ""]]
                        }
                        let body = try JSONSerialization.data(withJSONObject: ["provider": "apple", "idToken": identity])
                        Task { await account.connectApple(origin: pending.origin, proof: body) }
                    } catch let error as ASAuthorizationError where error.code == .canceled {}
                    catch { account.message = error.localizedDescription }
                }.signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black).deskPointer()
                    .frame(height: 36)
            }
            Button { Task { await account.connectGoogle(url: server) } } label: {
                Text("Continue with Google").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).deskPointer().disabled(server.isEmpty)
            Button(customServer ? "Server · " + (URL(string: server)?.host ?? "Self-hosted") : "Use a self-hosted server") {
                serverDraft = customServer ? server : ""
                choosingServer = true
            }.buttonStyle(.link).deskPointer()
            if account.authenticating { ProgressView().controlSize(.small) }
        }.controlSize(.large).frame(maxWidth: 360, alignment: .leading)
        .disabled(account.authenticating)
        .sheet(isPresented: $choosingServer) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Self-hosted server").font(.headline)
                TextField("Server address", text: $serverDraft, prompt: Text("https://notes.example.com"))
                HStack {
                    if Self.defaultServer != nil && customServer {
                        Button("Use Jotring Cloud") { savedServer = ""; choosingServer = false }.deskPointer()
                    }
                    Spacer()
                    Button("Cancel") { choosingServer = false }.deskPointer().keyboardShortcut(.cancelAction)
                    Button("Use server") {
                        guard let origin = try? DeskAccountAPI.server(serverDraft) else { return }
                        savedServer = origin.absoluteString; choosingServer = false
                    }.deskPointer().keyboardShortcut(.defaultAction).disabled((try? DeskAccountAPI.server(serverDraft)) == nil)
                }
            }.padding(22).frame(minWidth: 380)
        }
    }
}

private struct LinkedNoteActions: View {
    @ObservedObject var account: DeskAccount
    let noteID: String
    @State private var draftTime = Date().addingTimeInterval(3600)
    @State private var answer = ""
    @State private var actions: NoteActions?
    @Environment(\.scenePhase) private var phase
    @State private var revision = 0
    @State private var issue: String?
    @State private var working = false
    @State private var loadIssue: String?
    @State private var editing: ChecklistItem?
    @State private var due = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let draft = actions?.clarification {
                Text(draft.question).font(.headline)
                Text(draft.title).foregroundStyle(.secondary)
                HStack {
                    DatePicker("Remind me", selection: $draftTime, in: Date.now...)
                    Button("Set reminder") {
                        let stamp = Int64(draftTime.timeIntervalSince1970 * 1000)
                        change { try await account.updateLinkedReminder(noteID, title: draft.title, due: stamp) }
                    }.deskPointer().disabled(working || draftTime <= Date.now)
                }.onAppear { draftTime = max(Date().addingTimeInterval(3600), Date(timeIntervalSince1970: Double(draft.suggested_due ?? 0) / 1000)) }
            }
            let items = actions?.items ?? []
            if items.count > 4 {
                ScrollView { VStack(alignment: .leading, spacing: 8) { ForEach(items, content: row) } }
                    .frame(height: 112)
            } else {
                ForEach(items, content: row)
            }
            if let question = actions?.question {
                Text(question).font(.headline)
                HStack {
                    TextField("Your answer", text: $answer)
                    Button("Submit") {
                        let questionID = actions?.question_id
                        let reply = answer
                        change {
                            _ = try await account.noteActions(noteID, retry: true, answer: reply, questionID: questionID)
                            answer = ""
                        }
                    }.deskPointer().disabled(working || answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || answer.utf8.count > 2000)
                }
            } else if actions?.state == .failed {
                HStack {
                    Text(actions?.problem ?? "Couldn’t finish checking this note.")
                    Button("Retry") { change { _ = try await account.noteActions(noteID, retry: true) } }.deskPointer()
                        .disabled(working)
                }.font(.callout)
            } else if actions?.state == .pending {
                Text("Checking for actions…").font(.caption).foregroundStyle(.secondary)
            }
            if let message = issue ?? loadIssue {
                HStack {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Button("Refresh") { issue = nil; revision += 1 }.deskPointer().disabled(working)
                }
            }
        }
        .onChange(of: actions?.question_id) { _ in answer = "" }
        .onChange(of: phase) { _ in revision += 1 }
        .task(id: revision) {
            guard phase == .active else { return }
            do {
                repeat {
                    let result = try await account.noteActions(noteID)
                    try Task.checkCancellation()
                    actions = result
                    loadIssue = nil
                    if result.state == .pending {
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                    } else if result.clarification != nil || !result.items.isEmpty || result.state == .failed {
                        try await Task.sleep(nanoseconds: 20_000_000_000)
                    } else { return }
                } while !Task.isCancelled
            } catch {
                if !Task.isCancelled { loadIssue = error.localizedDescription }
            }
        }
    }

    private func row(_ item: ChecklistItem) -> some View {
        HStack(spacing: 8) {
            Button {
                change { try await account.complete(item) }
            } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
            }
            .buttonStyle(DeskRowStyle()).disabled(working || account.updatingItems.contains(item.id))
            .accessibilityLabel((item.done ? "Reopen " : "Complete ") + item.title)
            Text(item.title).strikethrough(item.done).lineLimit(2)
            Spacer()
            if let stamp = item.due_at {
                let date = Date(timeIntervalSince1970: Double(stamp) / 1000)
                Button {
                    due = date
                    editing = item
                } label: {
                    Text(date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                }.buttonStyle(.link).deskPointer().disabled(working || item.done)
                .help("Change reminder time")
                .popover(isPresented: Binding(get: { editing?.id == item.id }, set: { if !$0 { editing = nil } })) {
                    VStack(alignment: .trailing, spacing: 12) {
                        DatePicker("Remind me", selection: $due)
                        Button("Save time") {
                            let selected = due
                            editing = nil
                            change { try await account.reschedule(item, to: selected) }
                        }.deskPointer().disabled(due <= Date.now)
                    }.padding()
                }
                if !item.done {
                    Button("Undo") { change { try await account.updateLinkedReminder(noteID, title: item.title, due: stamp, item: item.id) } }
                        .buttonStyle(.link).deskPointer().disabled(working).help("Remove this reminder")
                }
            } else {
                Text(item.list).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func change(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        issue = nil
        Task {
            defer { working = false; revision += 1 }
            do { try await operation() }
            catch { issue = error.localizedDescription }
        }
    }
}

private struct AccountNoteEditor: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var account: DeskAccount
    let noteID: String
    @State var text: String
    let original: String
    let existing: Bool
    let remember: (Spelling) -> Void
    let summarize: (String) async throws -> String
    @State private var summary: String?
    @State private var summaryError: String?
    @State private var summarizing = false
    @State private var chosen: Spelling?
    let commit: (String, Bool) -> Bool
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "Edit note" : "New note").font(.title3.weight(.semibold))
            TextEditor(text: $text).font(.body)
            if existing {
                LinkedNoteActions(account: account, noteID: noteID).id(noteID)
                HStack {
                    Button("Summarize") {
                        let snapshot = text
                        summarizing = true
                        summaryError = nil
                        Task {
                            defer { summarizing = false }
                            do {
                                let result = try await summarize(snapshot)
                                if text == snapshot { summary = result }
                            } catch { summaryError = error.localizedDescription }
                        }
                    }.deskPointer().disabled(summarizing || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if summarizing { ProgressView().controlSize(.small) }
                }
                if let summary {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Summary").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(summary, forType: .string)
                            } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(DeskRowStyle()).help("Copy summary").accessibilityLabel("Copy summary")
                        }
                        ScrollView { Text(summary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(maxHeight: 130)
                    }
                }
                if let summaryError { Text(summaryError).font(.callout).foregroundStyle(.secondary) }
            }
            if existing, let suggestion = Spelling.suggestion(before: original, after: text) {
                Toggle("Remember “"+suggestion.heard+"” as “"+suggestion.spelling+"”", isOn: Binding(
                    get: { chosen == suggestion }, set: { chosen = $0 ? suggestion : nil })).deskPointer()
                    .tint(IndexStyle.toggleOn)
            }
            HStack {
                if existing { Button("Delete…", role: .destructive) { confirming = true }.deskPointer() }
                Spacer()
                Button("Cancel") { dismiss() }.deskPointer().keyboardShortcut(.cancelAction)
                Button("Save") {
                    if commit(text,false) {
                        if let chosen, chosen == Spelling.suggestion(before: original, after: text) { remember(chosen) }
                        dismiss()
                    }
                }
                    .deskPointer().keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(minWidth: 360, minHeight: 250)
        .onChange(of: text) { _ in summary = nil; summaryError = nil }
        .alert("Delete this note on all synced devices?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { if commit("",true) { dismiss() } }
        }
    }
}

private extension AccountNote {
    var createdDate: Date { Date(timeIntervalSince1970: Double(created_at) / 1000) }
}
