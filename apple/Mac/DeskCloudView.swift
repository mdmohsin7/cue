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
    var initialNote: String?
    var openOriginal: (String) -> Void = { _ in }
    var openItem: (ChecklistItem) -> Void = { _ in }
    @State private var renaming: String?
    @State private var listIssue: String?
    @State private var showArchived = false
    @State private var filter = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private struct Draft: Identifiable { let id: String; let text: String; let existing: Bool }
    @State private var draft: Draft?
    @State private var reading: String?
    private struct ItemEditor: Identifiable {
        let id = UUID()
        var reminder = false
        var newList = false
        var list = "Inbox"
        var title = ""
        var sourceNote: String?
        var item: ChecklistItem?
    }
    @State private var itemEditor: ItemEditor?
    @State private var actionRevision = 0
    @State private var selectedPassage = ""
    @State private var showsCompleted = false
    @FocusState private var composerFocused: Bool
    @State private var source: RecallSource?
    @State private var showAccount = false
    @State private var saveReplyStatus: (String, String)?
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
                    if page == .notes, searchingNotes {
                        TextField("Search library", text: $filter).textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 240).focused($searchFocused).onAppear { searchFocused = true }
                            .onExitCommand { searchingNotes = false }
                            .transition(.opacity)
                    }
                    if page == .notes || isCollection {
                        let label = page == .notes ? "New note" : page == .lists ? "New list" : "Add reminder"
                        Button {
                            if page == .notes { draft = Draft(id: UUID().uuidString, text: "", existing: false) }
                            else { itemEditor = ItemEditor(reminder: page == .reminders, newList: page == .lists) }
                        } label: { Image(systemName: "plus") }
                            .buttonStyle(DeskActionButton(prominent: true)).help(label).accessibilityLabel(label)
                    }
                    if page == .notes {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { searchingNotes.toggle() }
                        } label: { Image(systemName: searchingNotes ? "xmark" : "magnifyingglass") }
                            .buttonStyle(DeskActionButton()).help(searchingNotes ? "Close search" : "Search library")
                            .accessibilityLabel(searchingNotes ? "Close search" : "Search library")
                    }
                    Button { showAccount.toggle() } label: { Image(systemName: "person.crop.circle").frame(width: 28, height: 28) }
                        .buttonStyle(DeskRowStyle()).font(.system(size: 16)).foregroundStyle(.secondary)
                        .accessibilityLabel("Account").popover(isPresented: $showAccount) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(account.session?.email ?? "").font(.headline)
                                if let server = account.session?.server, server != DeskSignIn.defaultServer {
                                    Text(server.host ?? "Self-hosted").foregroundStyle(.secondary)
                                }
                                if !account.mirror.pending.isEmpty { Text("Saved on this Mac. Sync pending.") }
                                Button("Sign out") { showAccount = false; Task { await account.signOut() } }.deskPointer()
                            }.padding()
                        }
                }
            }
            if account.session == nil { DeskSignIn(account: account) }
            else if isCollection || recall { conversationView }
            else {
                let query = searchingNotes ? filter.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let notes = query.isEmpty ? account.notes : account.notes.filter { $0.text.localizedStandardContains(query) || $0.image_description?.localizedStandardContains(query) == true }
                if notes.isEmpty && query.isEmpty {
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
                            Menu {
                                Button("Remind me") { itemEditor = ItemEditor(reminder: true, title: selectedPassage.isEmpty ? note.text : selectedPassage, sourceNote: note.id) }
                                Button("Add to list") { itemEditor = ItemEditor(title: selectedPassage.isEmpty ? note.text : selectedPassage, sourceNote: note.id) }
                            } label: { Image(systemName: "ellipsis.circle") }.help("Note actions").accessibilityLabel("Note actions")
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
                                         account.mirror.imageRetries?[note.id] != nil ? "Screenshot saved locally. Upload will retry." : "Saved on this Mac. Syncing screenshot…")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if note.id.hasPrefix("saved-image-"), account.windowImage(for: note.id) == nil {
                                    WindowImagePreview { try await account.fetchWindowImage(note.id) }.id(note.id)
                                }
                                if let capture = SavedCaptureNote(id: note.id, text: note.text) {
                                    SavedCaptureDetail(note: capture)
                                } else {
                                    DeskSelectableNote(text: note.text, selection: $selectedPassage)
                                }
                                NoteSummaryPanel(text: note.text, cached: note.savedSummary) { generate in
                                    try await account.noteSummary(note.id, note.text, generate: generate)
                                }.id(note.id)
                                LinkedNoteActions(account: account, noteID: note.id).id(note.id + String(actionRevision))
                            }
                        }
                    } else {
                        let grouped = Dictionary(grouping: notes) { Calendar.current.startOfDay(for: $0.createdDate) }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                if !query.isEmpty && !notes.isEmpty { Text("Notes").font(.headline) }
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
                                                    VStack(alignment: .leading, spacing: 4) {
                                                        Text(note.text).font(.system(size: 15)).lineSpacing(2).lineLimit(2)
                                                        if let question = account.conversation.attention?.first(where: { $0.id == note.id })?.question {
                                                            Text(question).font(.callout).foregroundStyle(.secondary)
                                                        }
                                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                                Text(note.createdDate, format: .dateTime.hour().minute())
                                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                            }.padding(.horizontal, 8).padding(.vertical, 12).contentShape(Rectangle())
                                        }.buttonStyle(DeskRowStyle())
                                    }
                                }
                                if !query.isEmpty {
                                    LibraryMatches(query: query, cached: account.conversation.items, search: account.searchItems, open: { item in
                                        itemEditor = ItemEditor(reminder: item.due_at != nil, list: item.list, title: item.title, item: item)
                                    }, hasNotes: !notes.isEmpty).id(actionRevision)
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
            AccountNoteEditor(account: account, noteID: value.id, text: value.text, original: value.text, existing: value.existing, remember: account.remember) { text, deleted in
                account.save(id: value.id, text: text, deleted: deleted)
            }
        }
        .task(id: account.session) {
            guard account.session != nil, page == .notes || isCollection || recall else { return }
            await account.loadConversation()
            if recall, !account.recalling, let draft = account.mirror.chatDraft, !account.conversation.turns.contains(where: { $0.id == draft.id }), query.isEmpty { query = draft.query }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                if NSApp.isActive { await account.loadConversation() }
            }
        }
        .onAppear { if let initialNote { reading = initialNote } }
        .onChange(of: reading) { _ in selectedPassage = "" }
        .sheet(isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            if let name = renaming { RenameLibraryList(name: name) { try await account.manageList(name, "rename", newName: $0) } }
        }
        .sheet(item: $itemEditor) { editor in
            NewChecklistItem(account: account, reminder: editor.reminder, newList: editor.newList, original: editor.item,
                             sourceNote: editor.sourceNote, initialTitle: editor.title, initialList: editor.list,
                             openOriginal: { id in
                                 if page == .notes {
                                     searchingNotes = false
                                     filter = ""
                                     reading = id
                                 } else { openOriginal(id) }
                             }) { actionRevision += 1 }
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
        .onChange(of: filter) { _ in if searchingNotes { reading = nil } }
        .onChange(of: account.session?.user) { _ in reading = nil; draft = nil; source = nil; query = ""; itemEditor = nil }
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

    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 12) {
            TextField("Message Cue", text: $query, axis: .vertical)
                .font(.system(size: 14)).lineLimit(1...5).textFieldStyle(.plain)
                .padding(.vertical, 5).focused($composerFocused).onSubmit(ask)
            Group {
                let empty = account.recalling || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        let pending = account.mirror.chatDraft.flatMap { draft in
            account.recalling && !turns.contains(where: { $0.id == draft.id }) ? draft : nil
        }
        return Group {
            if turns.isEmpty && pending == nil {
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
                            if let pending {
                                questionBubble(pending.query)
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Thinking…").font(.callout).foregroundStyle(.secondary)
                                }
                            }
                            Color.clear.frame(height: 1).id("end-of-chat")
                                .onAppear { nearLatestTurn = true }.onDisappear { nearLatestTurn = false }
                        }.padding(.horizontal, 2).padding(.vertical, 6)
                    }.scrollIndicators(DeskStyle.readingIndicators).onAppear { proxy.scrollTo("end-of-chat", anchor: .bottom) }
                        .onChange(of: pending?.id) { id in
                            if id != nil { proxy.scrollTo("end-of-chat", anchor: .bottom) }
                        }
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

    private func questionBubble(_ text: String) -> some View {
        HStack {
            Spacer(minLength: 40)
            Text(text).font(.system(size: 14)).textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(DeskStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: 385, alignment: .trailing)
        }
    }

    private func chatTurn(_ turn: ChatTurn) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            questionBubble(turn.question)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(turn.answer).font(.system(size: 14)).lineSpacing(2)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Menu {
                    replyActions(turn)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .foregroundStyle(.secondary)
                .accessibilityLabel("Reply actions").accessibilityIdentifier("actions-" + turn.id)
                .help("Reply actions").deskPointer()
            }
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
            if saveReplyStatus?.0 == turn.id, let text = saveReplyStatus?.1 { Text(text).font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { replyActions(turn) }
        .accessibilityAction(named: "Save as note") { saveReply(turn) }
        .accessibilityAction(named: "Copy reply") { copyReply(turn) }
        .accessibilityAction(named: "Insert in an app") { previewReply(turn) }
    }

    @ViewBuilder private func replyActions(_ turn: ChatTurn) -> some View {
        Button("Save as note") { saveReply(turn) }
        Button("Copy reply") { copyReply(turn) }
        Button("Insert in an app…") { previewReply(turn) }
    }

    private func saveReply(_ turn: ChatTurn) {
        Task {
            do { try await account.saveReply(turn.id); saveReplyStatus = (turn.id, "Saved to Notes") }
            catch { saveReplyStatus = (turn.id, error.localizedDescription) }
        }
    }

    private func copyReply(_ turn: ChatTurn) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(turn.answer, forType: .string)
    }

    private func previewReply(_ turn: ChatTurn) {
        _ = inbox.previewRecall(query: turn.question, answer: turn.answer, sources: turn.sources)
    }

    @ViewBuilder private func sourceButton(_ turn: ChatTurn) -> some View {
        if turn.sources.count == 1, let item = turn.sources.first {
            Button { openSource(item) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                    Text(item.text).lineLimit(2).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.right").font(.caption2)
                }.font(.callout).padding(.horizontal, 10).padding(.vertical, 7)
                    .background(DeskStyle.surface, in: RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(DeskRowStyle()).help("Open source")
        } else {
            sourceListButton(turn)
        }
    }

    private func sourceListButton(_ turn: ChatTurn) -> some View {
        Button { sourcesForTurn = turn.id } label: {
            Label("\(turn.sources.count) sources",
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
        TimelineView(.periodic(from: .now, by: 60)) { tick in
            collection(at: tick.date)
        }
    }

    private func collection(at now: Date) -> some View {
        let reminders = page == .reminders
        let items = account.conversation.items.filter { ($0.due_at != nil) == reminders }
        let calendar = Calendar.current
        let groups = Dictionary(grouping: items) { item -> String in
            guard reminders, let stamp = item.due_at else { return item.list }
            if item.done { return "Completed" }
            let due = Date(timeIntervalSince1970: Double(stamp) / 1000)
            if due < now { return "Overdue" }
            if calendar.isDate(due, inSameDayAs: now) { return "Today" }
            if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(due, inSameDayAs: tomorrow) { return "Tomorrow" }
            return "Later"
        }
        let sections = reminders ? ["Overdue", "Today", "Tomorrow", "Later", "Completed"].filter { groups[$0] != nil } : account.conversation.listNames
        return ScrollViewReader { proxy in
            ScrollView {
                if let listIssue { Text(listIssue).foregroundStyle(.secondary) }
                if !reminders, let archived = account.conversation.archivedLists, !archived.isEmpty {
                    DisclosureGroup("Archived lists", isExpanded: $showArchived) {
                        ForEach(archived.sorted(), id: \.self) { name in
                            HStack { Text(name); Spacer(); Button("Restore") { manage(name, "restore") }.deskPointer() }
                        }
                    }.padding(.horizontal, 8)
                }
                if sections.isEmpty {
                    if account.lastConversationFetch == .distantPast {
                        if account.conversationLoadError == nil { ProgressView().controlSize(.small) }
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: reminders ? "bell" : "checklist").font(.title).foregroundStyle(.secondary)
                            Text(reminders ? "No reminders yet" : "No lists yet").font(.headline)
                        }.padding(.top, 50)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(sections, id: \.self) { name in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    if reminders && name == "Completed" {
                                        Button { showsCompleted.toggle() } label: {
                                            Label("Completed (\(groups[name]?.count ?? 0))", systemImage: showsCompleted ? "chevron.down" : "chevron.right")
                                        }.buttonStyle(DeskRowStyle())
                                    } else { Text(name).font(.headline) }
                                    Spacer()
                                    if !reminders {
                                        Menu {
                                            Button("Rename list") { renaming = name }
                                            Button("Archive list") { manage(name, "archive") }
                                        } label: { Image(systemName: "ellipsis.circle") }.fixedSize().accessibilityLabel("List actions")
                                        Button { itemEditor = ItemEditor(list: name) } label: {
                                            Image(systemName: "plus").frame(width: 24, height: 24)
                                        }.buttonStyle(DeskRowStyle()).help("Add item").accessibilityLabel("Add item to " + name)
                                    }
                                }.padding(.horizontal, 8).padding(.vertical, 6)
                                if !reminders || name != "Completed" || showsCompleted {
                                    ForEach((groups[name] ?? []).sorted(by: orderItems)) { item in
                                        HStack(spacing: 6) {
                                            Button {
                                                Task {
                                                    do { try await account.complete(item) }
                                                    catch { account.recallError = error.localizedDescription }
                                                }
                                            } label: {
                                                Image(systemName: item.done ? "checkmark.circle.fill" : "circle").frame(width: 28, height: 30)
                                            }.buttonStyle(DeskRowStyle()).accessibilityLabel((item.done ? "Reopen " : "Complete ") + item.title)
                                            Button { itemEditor = ItemEditor(reminder: reminders, list: item.list, title: item.title, item: item) } label: {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(item.title).strikethrough(item.done)
                                                    if let due = item.due_at {
                                                        Text(Date(timeIntervalSince1970: Double(due) / 1000).formatted(date: name == "Today" || name == "Tomorrow" ? .omitted : .abbreviated, time: .shortened))
                                                            .font(.caption).foregroundStyle(.secondary)
                                                    }
                                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).contentShape(Rectangle())
                                            }.buttonStyle(DeskRowStyle()).help(reminders ? "Edit reminder" : "Edit item")
                                        }.padding(.horizontal, 6).highlightedRow(selectedItem == item.id)
                                            .disabled(account.updatingItems.contains(item.id)).id(item.id)
                                    }
                                }
                            }
                        }
                    }
                }
            }.task(id: items.first { $0.id == selectedItem }?.id) {
                if let item = items.first(where: { $0.id == selectedItem }) {
                    if item.done { showsCompleted = true; await Task.yield() }
                    proxy.scrollTo(item.id, anchor: .center)
                }
            }
        }
    }

    private func manage(_ name: String, _ action: String) {
        listIssue = nil
        Task {
            do { try await account.manageList(name, action) }
            catch { listIssue = error.localizedDescription }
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
        let session = account.session
        query = ""
        followNextTurn = true
        Task {
            if await !account.send(input), account.session == session {
                if query.isEmpty { query = input }
                followNextTurn = false
            }
        }
    }
}

private struct NewChecklistItem: View {
    @ObservedObject var account: DeskAccount
    let reminder: Bool
    let newList: Bool
    let original: ChecklistItem?
    let sourceNote: String?
    let openOriginal: ((String) -> Void)?
    let saved: () -> Void
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var list = "Inbox"
    @State private var due = Date().addingTimeInterval(3600)
    @State private var requestID = UUID()
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    init(account: DeskAccount, reminder: Bool, newList: Bool, original: ChecklistItem?, sourceNote: String?, initialTitle: String,
         initialList: String, openOriginal: ((String) -> Void)?, saved: @escaping () -> Void) {
        self.account = account
        self.reminder = reminder
        self.newList = newList
        self.original = original
        self.sourceNote = sourceNote
        self.openOriginal = openOriginal
        self.saved = saved
        _title = State(initialValue: initialTitle)
        _list = State(initialValue: newList ? "" : initialList)
        if let stamp = original?.due_at { _due = State(initialValue: Date(timeIntervalSince1970: Double(stamp) / 1000)) }
    }

    private var titles: [String] { title.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    private var heading: String {
        if newList { return "New list" }
        if original != nil { return reminder ? "Edit reminder" : "Edit item" }
        return reminder ? "New reminder" : "Add item"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(heading).font(.title2.weight(.semibold))
            if newList {
                TextField("List name", text: $list).textFieldStyle(.roundedBorder).focused($focused)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Items, one per line (optional)").font(.callout).foregroundStyle(.secondary)
                    TextEditor(text: $title).font(.body).frame(height: 74)
                        .border(Color.secondary.opacity(0.3))
                }
            } else {
                TextField(reminder ? "What would you like to remember?" : "Item", text: $title)
                    .textFieldStyle(.roundedBorder).focused($focused)
            }
            if reminder { DatePicker("Remind me", selection: $due, in: min(Date.now, original?.due_at.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date.now)...) }
            else if !newList {
                HStack {
                    Text("List")
                    TextField("List name", text: $list).textFieldStyle(.roundedBorder)
                    let names = account.conversation.listNames
                    if !names.isEmpty {
                        Menu("Choose list") { ForEach(names, id: \.self) { name in Button(name) { list = name } } }.deskPointer()
                            .fixedSize()
                    }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.secondary) }
            HStack {
                if let original {
                    if !reminder { Button("Delete item", role: .destructive) { confirmDelete = true }.deskPointer() }
                    if let openOriginal, let id = original.sourceNote, account.notes.contains(where: { $0.id == id }) {
                        Button("Original note") { dismiss(); openOriginal(id) }.deskPointer()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.deskPointer().keyboardShortcut(.cancelAction)
                Button(newList ? "Create list" : original == nil ? "Add" : "Save") { add() }.deskPointer().keyboardShortcut(.defaultAction)
                    .disabled((newList ? titles.count > 100 || titles.contains { $0.utf16.count > 240 } :
                                title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.utf16.count > 240) ||
                                (!reminder && (list.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || list.utf16.count > 80)))
            }
        }.alert("Delete this item?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                guard let original else { return }
                saving = true
                Task {
                    defer { saving = false }
                    do { try await account.changeListItem(original, change: nil); saved(); dismiss() }
                    catch { self.error = error.localizedDescription }
                }
            }
        }.padding(24).frame(width: 430).disabled(saving).interactiveDismissDisabled(saving)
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
                let name = list.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if newList { try await account.createList(id: requestID, name: name, titles: titles) }
                else if let original {
                    if reminder { try await account.reschedule(original, to: due, title: text) }
                    else { try await account.changeListItem(original, change: ["title": text, "list": name]) }
                } else {
                    try await account.createItem(id: requestID, title: text, list: reminder ? "Reminders" : name,
                                                 due: reminder ? due : nil, sourceNote: sourceNote)
                }
                saved()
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
            Text("Sign in to sync your notes and chat.")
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
                            throw AccountError.message("Apple sign-in didn’t finish. Try again.")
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
                        Button("Use Cue Cloud") { savedServer = ""; choosingServer = false }.deskPointer()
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sources = actions?.sources, !sources.isEmpty {
                Text("Sources").font(.caption).foregroundStyle(.secondary)
                ForEach(sources) { source in
                    DisclosureGroup {
                        Text(account.notes.first { $0.id == source.id }?.text ?? source.text).textSelection(.enabled)
                    } label: { Text(source.text).lineLimit(1) }
                }
            }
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
        .sheet(item: $editing) { item in
            NewChecklistItem(account: account, reminder: item.due_at != nil, newList: false, original: item,
                             sourceNote: nil, initialTitle: item.title, initialList: item.list, openOriginal: nil) { revision += 1 }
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
            Button { editing = item } label: {
                Text(item.title).strikethrough(item.done).lineLimit(2)
            }.buttonStyle(DeskRowStyle()).help(item.due_at == nil ? "Edit item" : "Edit reminder")
            Spacer()
            if let stamp = item.due_at {
                let date = Date(timeIntervalSince1970: Double(stamp) / 1000)
                Button { editing = item } label: {
                    Text(date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                }.buttonStyle(.link).deskPointer().disabled(working)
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
    @State private var chosen: Spelling?
    let commit: (String, Bool) -> Bool
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "Edit note" : "New note").font(.title3.weight(.semibold))
            TextEditor(text: $text).font(.body)
            if existing {
                LinkedNoteActions(account: account, noteID: noteID).id(noteID)
                if text == original {
                    NoteSummaryPanel(text: original, cached: account.mirror.notes[noteID]?.savedSummary) { generate in
                        try await account.noteSummary(noteID, original, generate: generate)
                    }.id(noteID)
                }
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
        .alert("Delete this note on all synced devices?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { if commit("",true) { dismiss() } }
        }
    }
}

private extension AccountNote {
    var createdDate: Date { Date(timeIntervalSince1970: Double(created_at) / 1000) }
}

private struct DeskSelectableNote: NSViewRepresentable {
    let text: String
    @Binding var selection: String
    final class Coordinator: NSObject, NSTextViewDelegate {
        var selection: Binding<String>
        init(_ selection: Binding<String>) { self.selection = selection }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            selection.wrappedValue = (view.string as NSString).substring(with: view.selectedRange())
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator($selection) }
    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView()
        view.isEditable = false
        view.drawsBackground = false
        view.font = .preferredFont(forTextStyle: .body)
        view.textColor = .labelColor
        view.textContainer?.lineFragmentPadding = 0
        view.delegate = context.coordinator
        return view
    }
    func updateNSView(_ view: NSTextView, context: Context) {
        if view.string != text { view.string = text }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }
}

extension ChecklistItem: SearchableLibraryItem {}
