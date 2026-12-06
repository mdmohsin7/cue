import SwiftUI
import UserNotifications

private enum ChatStyle {
    static let canvas = IndexStyle.adaptive(0xFBFAF7, 0x191A18)
    static let bubble = IndexStyle.adaptive(0xEEECE5, 0x30312D)
    static let hairline = IndexStyle.adaptive(0xDEDCD5, 0x41413D)
    static let secondary = IndexStyle.adaptive(0x6D6F67, 0xB2B3A9)
}

private struct CueChatMark: View {
    let size: CGFloat
    var body: some View {
        Image("CueIcon").resizable().frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct ChatDay: Identifiable {
    let id: Date
    var turns: [ChatTurn]
    var label: String {
        if Calendar.current.isDateInToday(id) { return "Today" }
        if Calendar.current.isDateInYesterday(id) { return "Yesterday" }
        return id.formatted(date: .abbreviated, time: .omitted)
    }
}

private struct ThreadEnd: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct JotringChatView: View {
    @ObservedObject private var account = JotringAccount.shared
    var body: some View {
        if let session = account.session, !account.needsSignIn {
            Conversation(session: session).id(session.generation)
        } else {
            ScrollView {
                CueAccountPrompt(symbol: "bubble.left.and.bubble.right", title: "Chat with your notebook",
                                 detail: "Sign in to ask questions about your saved notes.") {
                    NavigationLink("Sign in", destination: JotringAccountView())
                }
                .frame(maxWidth: 460).padding(20).frame(maxWidth: .infinity)
            }
            .background(IndexStyle.paper)
        }
    }
}

private struct Conversation: View {
    let session: CloudSession
    @ObservedObject private var account = JotringAccount.shared
    @AppStorage private var draft: String
    @State private var keepLatestDuringKeyboard = false

    init(session: CloudSession) {
        self.session = session
        _draft = AppStorage(wrappedValue: "", "jotring.chat.draft." + session.scope)
    }
    @State private var sent: String?
    @State private var sending = false
    @State private var sendingID: String?
    @State private var message = ""
    @State private var nearBottom = true
    @State private var historyStartVisible = false
    @State private var didPosition = false
    @State private var savedReplies = Set<String>()
    @State private var savingReplies = Set<String>()
    @State private var expandedSources = Set<String>()
    @State private var sourceExcerpt: RecallSource?
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var typing: Bool

    private var retryKey: String { "jotring.chat.outbox." + session.scope }
    private var turns: [ChatTurn] { account.chat.turns }
    var body: some View {
        VStack(spacing: 0) {
            thread
            if let failed = UserDefaults.standard.dictionary(forKey: "jotring.chat.failedRing." + session.scope) as? [String:String],
               let prompt = failed["query"], let id = failed["id"] {
                VStack(alignment: .leading) {
                    Text(account.ringNotice ?? "Ring message pending").font(.footnote)
                    Text(prompt).lineLimit(2)
                    HStack {
                        Button("Retry") { send(prompt: prompt, id: id, ringRetry: true) }.disabled(sending)
                        Button("Dismiss") { account.clearRingIssue() }
                    }
                }.padding(.horizontal)
            }
            if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
            composer
        }
        .background(ChatStyle.canvas.ignoresSafeArea()).tint(IndexStyle.ink)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 5) { CueChatMark(size: 22); Text("Chat").font(.headline) }
                    .accessibilityElement(children: .ignore).accessibilityLabel("Chat").accessibilityAddTraits(.isHeader)
            }
        }
        .sheet(item: $sourceExcerpt) { source in
            if Notebook.shared.cloudScope == session.scope,
               let note = Notebook.shared.entries.first(where: { $0.id == source.id }) {
                NotebookEditor(note, notebook: Notebook.shared, isNew: false)
            } else {
                NavigationView {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(Date(timeIntervalSince1970: Double(source.created_at) / 1000).formatted(date: .long, time: .omitted))
                                .font(.footnote).foregroundStyle(.secondary)
                            Text(source.text).textSelection(.enabled)
                        }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    }.navigationTitle("Source excerpt").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sourceExcerpt = nil } } }
                }.navigationViewStyle(.stack)
            }
        }
        .task {
            if draft.isEmpty, let pending = UserDefaults.standard.dictionary(forKey: retryKey) as? [String:String] { draft = pending["query"] ?? "" }
            await refresh()
            if let saved = UserDefaults.standard.dictionary(forKey: retryKey) as? [String:String],
               account.chat.turns.contains(where: { $0.id == saved["id"] }) {
                UserDefaults.standard.removeObject(forKey: retryKey)
                if draft == saved["query"] { draft = "" }
            }
        }
    }

    private var days: [ChatDay] {
        let grouped = Dictionary(grouping: turns) { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double($0.created_at) / 1000)) }
        return grouped.keys.sorted().map { ChatDay(id: $0, turns: grouped[$0] ?? []) }
    }

    private var thread: some View {
        GeometryReader { viewport in
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let before = account.chat.older_before {
                            EarlierMessages(automatic: didPosition && !nearBottom) {
                                let anchor = turns.first?.id
                                try await account.earlierMessages(before: before)
                                if historyStartVisible, let anchor {
                                    await Task.yield()
                                    scroll.scrollTo(anchor, anchor: .top)
                                }
                            }
                            .onAppear { historyStartVisible = true }
                            .onDisappear { historyStartVisible = false }
                        }
                        if turns.isEmpty && sent == nil { welcome.frame(minHeight: viewport.size.height * 0.86) }
                        ForEach(days) { day in
                            HStack(spacing: 12) {
                                Rectangle().fill(ChatStyle.hairline).frame(height: 0.5)
                                Text(day.label).font(.caption.weight(.medium)).foregroundStyle(ChatStyle.secondary)
                                Rectangle().fill(ChatStyle.hairline).frame(height: 0.5)
                            }.padding(.vertical, 22).accessibilityAddTraits(.isHeader)
                            ForEach(day.turns) { turn in
                                VStack(alignment: .leading, spacing: 17) {
                                    question(turn.question)
                                    Text(turn.answer).textSelection(.enabled).font(.body).lineSpacing(4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if let event = turn.calendar_edit ?? turn.calendar, !event.saved, event.device == CaptureCalendar.device {
                                        Text(event.displayDate).font(.subheadline).foregroundStyle(.secondary)
                                        CalendarPermissionControl(actionTitle: event.originalKey == nil ? "Add to Calendar" : "Move event", addEvent: {
                                            guard !sending else { return }
                                            sending = true
                                            message = ""
                                            Task { @MainActor in
                                                defer { sending = false }
                                                do { try await account.saveChatCalendar(event, turn: turn.id, account: session) }
                                                catch { message = error.localizedDescription }
                                            }
                                        }).disabled(sending)
                                    }
                                    ForEach(turn.item_changes ?? []) { change in
                                        let current = account.chat.items.first { $0.id == change.id }

                                        Button { typing = false; account.openChange(change) } label: {
                                            HStack(spacing: 7) {
                                                Image(systemName: change.section == .reminders ? "bell" : "checklist")
                                                Text(change.removed ? (change.section == .reminders ? "View reminders" : "View lists") : (current?.title ?? change.title))
                                                    .lineLimit(2).multilineTextAlignment(.leading)
                                                if !change.removed, let due = current?.due {
                                                    Text(due, format: .dateTime.month().day().hour().minute()).font(.caption)
                                                }
                                                Image(systemName: "arrow.up.right").imageScale(.small)
                                            }.font(.subheadline.weight(.medium)).padding(.vertical, 6)
                                        }.buttonStyle(.plain).accessibilityHint("Open in " + change.section.rawValue)
                                    }
                                    if turn.id == turns.last?.id && (turn.item_changes ?? []).contains(where: { change in
                                        account.chat.items.contains { $0.id == change.id && !$0.done && $0.isReminder }
                                    }) { ReminderAlertAction() }
                                    VStack(alignment: .leading, spacing: 2) {
                                        if !turn.sources.isEmpty { sources(turn) }
                                        saveButton(turn)
                                    }
                                }.id(turn.id).padding(.bottom, 28)
                            }
                        }
                        if let sent, !account.chat.turns.contains(where: { $0.id == sendingID }) {
                            question(sent)
                            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Thinking…").font(.subheadline).foregroundStyle(ChatStyle.secondary) }
                                .padding(.vertical, 15)
                        }
                        Color.clear.frame(height: 1).id("bottom").background(GeometryReader { marker in
                            Color.clear.preference(key: ThreadEnd.self, value: marker.frame(in: .named("chatThread")).maxY)
                        })
                    }.frame(maxWidth: 580).padding(.horizontal, 20).frame(maxWidth: .infinity)
                }
                .coordinateSpace(name: "chatThread")
                .onPreferenceChange(ThreadEnd.self) { edge in nearBottom = edge > 0 && edge <= viewport.size.height + 75 }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    keepLatestDuringKeyboard = nearBottom
                }
                .onChange(of: viewport.size.height) { _ in
                    if keepLatestDuringKeyboard { scroll.scrollTo("bottom", anchor: .bottom) }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    if keepLatestDuringKeyboard { scroll.scrollTo("bottom", anchor: .bottom) }
                    keepLatestDuringKeyboard = false
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                    keepLatestDuringKeyboard = false
                }
                .refreshable { await refresh() }
                .onAppear { position(scroll) }
                .onChange(of: account.selectedTurn) { id in if id != nil { position(scroll) } }
                .onChange(of: turns.last?.id) { _ in position(scroll) }
                .onChange(of: sent) { text in if text != nil { scroll.scrollTo("bottom", anchor: .bottom) } }
            }
        }
    }

    private func position(_ scroll: ScrollViewProxy) {
        if let id = account.selectedTurn {
            if turns.contains(where: { $0.id == id }) { scroll.scrollTo(id, anchor: .center); account.consumeTurnSelection() }
        } else if !turns.isEmpty && (nearBottom || !didPosition) {
            didPosition = true; scroll.scrollTo("bottom", anchor: .bottom)
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            CueChatMark(size: 42)
            Text("Ask your notebook").font(.largeTitle.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 0) {
                starter("Find a note", icon: "text.magnifyingglass", prompt: "What did I save about ")
                starter("Make a list", icon: "checklist", prompt: "Add coffee to my shopping list")
                starter("Set a reminder", icon: "bell", prompt: "Remind me tomorrow at 9 AM to ")
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
    }

    private func starter(_ label: String, icon: String, prompt: String) -> some View {
        Button { draft = prompt; typing = true } label: {
            HStack(spacing: 11) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(ChatStyle.secondary)
                Text(label); Spacer(); Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(ChatStyle.secondary)
            }.font(.subheadline.weight(.medium)).padding(.vertical, 13).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint("Fills the message field")
    }

    @ViewBuilder private func sources(_ turn: ChatTurn) -> some View {
        if turn.sources.count == 1, let source = turn.sources.first {
            sourceRow(source)
        } else {
            let expanded = expandedSources.contains(turn.id)
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    if expanded { expandedSources.remove(turn.id) } else { expandedSources.insert(turn.id) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.doc")
                        Text("\(turn.sources.count) sources")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                    }.font(.subheadline).foregroundStyle(ChatStyle.secondary).frame(minHeight: 44)
                }.buttonStyle(.plain).accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if expanded { ForEach(turn.sources) { source in sourceRow(source) } }
            }
        }
    }

    private func saveButton(_ turn: ChatTurn) -> some View {
        let saved = savedReplies.contains(turn.id)
        let saving = savingReplies.contains(turn.id)
        let title = saved ? "Saved to Notes" : (saving ? "Saving…" : "Save as note")
        return Button {
            guard savingReplies.insert(turn.id).inserted else { return }
            Task {
                defer { savingReplies.remove(turn.id) }
                do {
                    try await account.saveReply(turn.id, account: session)
                    savedReplies.insert(turn.id)
                } catch { message = error.localizedDescription }
            }
        } label: {
            Label(title, systemImage: saved ? "checkmark" : "bookmark")
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatStyle.secondary)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saved || saving)
        .accessibilityIdentifier("save-reply-" + turn.id)
    }

    private func sourceRow(_ source: RecallSource) -> some View {
        Button {
            typing = false
            sourceExcerpt = source
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "doc.text").foregroundStyle(ChatStyle.secondary)
                Text(source.text).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(ChatStyle.secondary)
            }.font(.subheadline).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44)
                .background(ChatStyle.bubble, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).accessibilityHint("Opens the source")
    }

    private func question(_ text: String) -> some View {
        HStack {
            Spacer(minLength: typeSize.isAccessibilitySize ? 8 : 38)
            Text(text).textSelection(.enabled).font(.body).lineSpacing(1)
                .padding(.horizontal, 15).padding(.vertical, 11)
                .background(ChatStyle.bubble, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
        }
    }

    private var composer: some View {
        let ready = !sending && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 6) {
            Group {
                if #available(iOS 16, *) { TextField("Message Cue", text: $draft, axis: .vertical).lineLimit(1...5) }
                else { TextField("Message Cue", text: $draft) }
            }.focused($typing).padding(.leading, 17).padding(.vertical, 13)
            Button(action: send) {
                Image(systemName: "arrow.up").font(.body.weight(.semibold))
                    .foregroundStyle(ready ? ChatStyle.canvas : ChatStyle.secondary)
                    .frame(width: 34, height: 34)
                    .background(ready ? IndexStyle.ink : ChatStyle.bubble, in: Circle())
                    .frame(width: 44, height: 46)
            }.accessibilityLabel("Send message").disabled(!ready)
        }.padding(.trailing, 3)
            .background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(ChatStyle.hairline))
            .frame(maxWidth: 580).padding(.horizontal, 16).padding(.bottom, 5).padding(.top, 6)
    }

    private func refresh() async { do { try await account.reloadChat() } catch { message = error.localizedDescription } }

    private func send() {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !prompt.isEmpty else { return }
        let stored = UserDefaults.standard.dictionary(forKey: retryKey) as? [String:String]
        let id = (stored?["query"] == prompt ? stored?["id"] : nil) ?? UUID().uuidString
        send(prompt: prompt, id: id, ringRetry: false)
    }

    private func send(prompt: String, id: String, ringRetry: Bool) {
        guard !sending else { return }
        if !ringRetry { UserDefaults.standard.set(["id":id, "query":prompt], forKey: retryKey) }
        if !ringRetry { draft = "" }; typing = false; sendingID = id; sent = prompt; sending = true; message = ""
        Task { @MainActor in
            defer { sending = false; sent = nil; sendingID = nil }
            do {
                let reply = try await account.ask(prompt, id: id)
                if ringRetry { account.clearRingIssue(); account.presentRingAnswer(reply, showChat: false) }
                else { UserDefaults.standard.removeObject(forKey: retryKey) }
            }
            catch { if !ringRetry && draft.isEmpty { draft = prompt }; message = error.localizedDescription }
        }
    }
}


private struct ReminderAlertAction: View {
    @Environment(\.scenePhase) private var phase
    @State private var authorization: UNAuthorizationStatus?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if authorization == .notDetermined || authorization == .denied {
                Button("Enable reminder alerts") {
                    Task {
                        if authorization == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                            await UIApplication.shared.open(url)
                        } else {
                            _ = await ChatAlerts.shared.requestPermission()
                            await refresh()
                            try? await JotringAccount.shared.reloadChat()
                        }
                    }
                }
            }
        }.task(id: phase) { if phase == .active { await refresh() } }
    }
    private func refresh() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}
