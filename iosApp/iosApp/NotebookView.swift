import SwiftUI
import AVFoundation
import ComposeApp

struct NotebookView<Settings: View, Ring: View>: View {
    @ObservedObject var notebook: Notebook
    let ringName: String
    let paired: Bool
    let needsTranscriptionSetup: Bool
    @ViewBuilder let settings: () -> Settings
    @ViewBuilder let ring: () -> Ring

    @Environment(\.indexCaptureActivity) private var captureActivity
    @ObservedObject private var account = JotringAccount.shared
    @ObservedObject private var speech = RingSpeech.shared
    @State private var sheet: Sheet?
    @State private var section = NotebookSection.notes
    @State private var target: CollectionDestination?
    @State private var openList: String?
    @State private var creatingIn: NotebookSection?
    @State private var visited: Set<NotebookSection> = [.notes]
    @Namespace private var tabSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var navigationMotion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.16) }
    @State private var search = ""
    @State private var recordingLengths: [String: String] = [:]
    @State private var searchRefresh = 0
    @State private var foundItem: ChatItem?
    @State private var searching = false
    @AppStorage("jotring.setup.nextSteps") private var showNextSteps = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private let canvas = IndexStyle.paper
    private let card = IndexStyle.surface
    @FocusState private var searchFocused: Bool

    private enum Sheet: Identifiable {
        case settings, transcription, ring, keyboard, mac, recall, editor(Capture, Bool)
        var id: String {
            switch self { case .recall: return "recall"; case .keyboard: return "keyboard"; case .mac: return "mac"; case .transcription: return "transcription"; case .settings: return "settings"; case .ring: return "ring"
            case let .editor(entry, _): return "edit." + entry.id }
        }
    }
    private struct SectionGroup: Identifiable {
        let id: String
        let title: String
        let entries: [Capture]
    }

    var body: some View {
        VStack(spacing: 0) {
            if section != .lists || openList == nil { ringControls }
            ZStack {
                VStack(spacing: 0) {
                    searchField
                    ZStack {
                        notesPage
                            .opacity(searching ? 0 : 1)
                            .allowsHitTesting(!searching)
                            .accessibilityHidden(searching)
                        if searching { searchResults.transition(.opacity) }
                    }
                }
                .modifier(LibraryPageVisibility(selected: section == .notes))

                ForEach([NotebookSection.lists, .reminders]) { page in
                    if visited.contains(page) || section == page {
                        NotebookCollections(section: page, active: section == page, destination: target,
                            openList: page == .lists ? $openList : .constant(nil),
                            adding: Binding(get: { creatingIn == page }, set: { creatingIn = $0 ? page : nil }))
                            .id(page.rawValue + (account.session?.generation ?? "guest"))
                            .modifier(LibraryPageVisibility(selected: section == page))
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !searching {
                VStack(alignment: .leading, spacing: 8) {
                    if captureActivity != .idle {
                        CaptureIndicator(activity: captureActivity)
                    }
                    libraryBar
                }
                .padding(.horizontal, 20).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(.primary).buttonStyle(.plain)
        .background(canvas.ignoresSafeArea()).tint(IndexStyle.accent)
        .sheet(item: $sheet) { destination in
            Group {
                switch destination {
                case .recall:
                    NavigationView {
                        JotringChatView().navigationTitle("Chat").navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button { sheet = nil } label: { Image(systemName: "xmark").font(.subheadline.weight(.medium)).frame(minWidth: 32, minHeight: 36) }
                                        .accessibilityLabel("Close chat")
                                }
                            }
                    }.navigationViewStyle(.stack).tint(IndexStyle.ink)
                case .keyboard: setupSheet("iPhone keyboard") { KeyboardSettings() }
                case .mac: setupSheet("Mac connection", displayMode: .inline) { MacConnectionView() }
                case .ring: ring()
                case .transcription: setupSheet("Transcription") { TranscriptionSettings() }
                case .settings: setupSheet("Settings") { settings() }
                case let .editor(entry, fresh): NotebookEditor(entry, notebook: notebook, isNew: fresh)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if captureActivity != .idle {
                    CaptureIndicator(activity: captureActivity)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20)
                        .padding(.vertical, 8).background(IndexStyle.paper)
                }
            }.tint(IndexStyle.accent)
        }
        .onChange(of: section) { tab in
            visited.insert(tab)
            if target?.section != tab { target = nil }
            closeSearch()
        }
        .onReceive(account.$collectionDestination.compactMap { $0 }) { route in
            sheet = nil
            section = route.section
            target = route
            DispatchQueue.main.async { account.consumeCollection(route.id) }
        }
        .onChange(of: account.session?.generation) { _ in target = nil }
        .onReceive(account.$ringPresentation.compactMap { $0 }) { id in
            sheet = .recall
            DispatchQueue.main.async { account.didPresentRingResult(id) }
        }
        .onReceive(notebook.$openedReminder.compactMap { $0 }) { id in
            if let item = notebook.notes.first(where: { $0.id == id }) { sheet = .editor(item, false) }
            notebook.openedReminder = nil
        }
    }

    private struct LibraryPageVisibility: ViewModifier {
        let selected: Bool
        func body(content: Content) -> some View {
            content.opacity(selected ? 1 : 0)
                .allowsHitTesting(selected).accessibilityHidden(!selected)
                .zIndex(selected ? 1 : 0)
        }
    }

    private var notesPage: some View {
        let sections = groups
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(sections.first?.title ?? "Notes")
                    .font(.largeTitle.weight(.bold)).tracking(-1)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 22).padding(.bottom, 18)
                if needsTranscriptionSetup {
                    Button { sheet = .transcription } label: { Label("Set up transcription", systemImage: "waveform") }
                        .foregroundStyle(IndexStyle.accent).padding(.vertical, 12)
                }
                if let issue = notebook.issue {
                    Text(issue).padding(.top, 10)
                    Button("Dismiss") { notebook.issue = nil }.foregroundStyle(IndexStyle.accent)
                }
                if sections.isEmpty { emptyState(noMatches: false) }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(sections) { group in
                        if group.id != sections.first?.id {
                            Text(group.title).font(.title3.weight(.semibold))
                                .padding(.top, 18).padding(.bottom, 12).accessibilityAddTraits(.isHeader)
                        }
                        ForEach(group.entries) { item in entryRow(item) }
                    }
                }
                if showNextSteps {
                    VStack(spacing: 0) {
                        HStack {
                            Text("Dictation setup").font(.headline)
                            Spacer()
                            Button { showNextSteps = false } label: {
                                Image(systemName: "xmark").font(.footnote.weight(.medium))
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }.accessibilityLabel("Dismiss setup suggestions")
                        }
                        setupRow("Dictate in other apps", icon: "keyboard", destination: .keyboard)
                        Divider()
                        setupRow("Connect a Mac", icon: "laptopcomputer", destination: .mac)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 4)
                    .background(card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.top, 12)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
    }

    private var query: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func setupRow(_ title: String, icon: String, destination: Sheet) -> some View {
        Button { sheet = destination } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 24).accessibilityHidden(true)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(IndexStyle.muted)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }
    }

    private var ringControls: some View {
        HStack(spacing: 8) {
            Button { sheet = .ring } label: {
                HStack(spacing: 7) {
                    Circle().fill(paired ? IndexStyle.connected : .secondary).frame(width: 6, height: 6)
                    Text(paired ? "Index 01" : "Pair Index 01").font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(card, in: Capsule()).frame(minHeight: 44)
            }
            .accessibilityLabel(paired ? (ringName.isEmpty ? "Index 01" : ringName) + ", paired" : "Pair Index 01")
            .accessibilityHint("Opens ring details")
            Spacer(minLength: 0)
            Button { sheet = .recall } label: {
                Label("Chat", systemImage: "bubble.left.and.bubble.right")
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
            }.accessibilityHint("Open your conversation")
            Button { sheet = .settings } label: {
                Image(systemName: "gearshape")
                    .font(.title3.weight(.regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }.accessibilityLabel("Settings")
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private struct SearchSurface: ViewModifier {
        func body(content: Content) -> some View {
            content.font(.body)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: 50)
                .background(Color(uiColor: .tertiarySystemFill),
                            in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .contentShape(Rectangle())
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                searchIcon
                TextField("Search library", text: $search)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search)
                if !search.isEmpty {
                    Button {
                        search = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }.accessibilityLabel("Clear search")
                    .padding(.trailing, -10)
                }
            }.modifier(SearchSurface())
            if searching {
                Button("Cancel", action: closeSearch).frame(minHeight: 44).transition(.opacity)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
        .onChange(of: searchFocused) { focused in
            if focused && !searching { withAnimation(navigationMotion) { searching = true } }
        }
    }

    private var searchResults: some View {
        let matches = query.isEmpty ? notebook.notes : notebook.notes.filter {
            displayText($0).localizedStandardContains(query) || $0.imageDescription?.localizedStandardContains(query) == true
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !matches.isEmpty {
                    if !query.isEmpty {
                        Text("Notes").font(.headline).padding(.top, 12)
                    }
                    ForEach(grouped(matches)) { day in
                        Text(day.title).font(.headline).padding(.vertical, 12).accessibilityAddTraits(.isHeader)
                        ForEach(day.entries) { item in entryRow(item, inSearch: true) }
                    }
                } else if query.isEmpty || account.session == nil { emptyState(noMatches: !query.isEmpty) }
                if !query.isEmpty, let active = account.session {
                    LibraryMatches(query: query, cached: account.chat.items, search: account.searchItems,
                                   open: { searchFocused = false; foundItem = $0 }, hasNotes: !matches.isEmpty)
                        .id(active.generation + String(searchRefresh))
                }
            }.padding(.horizontal, 20)
        }
        .background(canvas)
        .sheet(item: $foundItem, onDismiss: { searchRefresh += 1 }) { item in
            NewCollectionItem(reminder: item.isReminder, initialList: item.list, names: account.chat.listNames, existing: item) { _ in foundItem = nil }
        }
    }

    private func closeSearch() {
        searchFocused = false
        withAnimation(navigationMotion) { searching = false }
        search = ""
    }

    private var searchIcon: some View {
        Group {
            switch searching ? captureActivity : .idle {
            case .idle: Image(systemName: "magnifyingglass").accessibilityHidden(true)
            case .recording: Image(systemName: "waveform").foregroundStyle(IndexStyle.accent)
            case .receiving, .transcribing: ProgressView().controlSize(.small)
            }
        }
        .foregroundStyle(.secondary)
        .frame(width: 22, height: 22)
        .accessibilityLabel(captureActivity.label)
        .accessibilityHidden(!searching || captureActivity == .idle)
    }

    private var libraryBar: some View {
        let shape = RoundedRectangle(cornerRadius: 25, style: .continuous)
        return HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 0) {
                ForEach(NotebookSection.allCases) { destination in
                    let selected = section == destination
                    Button {
                        guard destination != section else {
                            if destination == .lists { openList = nil }
                            return
                        }
                        withAnimation(navigationMotion) { section = destination }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: symbol(for: destination, selected: selected))
                                .font(.system(size: 18, weight: selected ? .semibold : .regular))
                            Text(destination.rawValue).font(.caption2.weight(selected ? .bold : .medium))
                        }.foregroundStyle(selected ? IndexStyle.ink : IndexStyle.muted)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background {
                                if selected {
                                    Capsule().fill(IndexStyle.ink.opacity(0.08))
                                        .matchedGeometryEffect(id: "selectedTab", in: tabSelection)
                                }
                            }.contentShape(Rectangle())
                    }.accessibilityLabel(destination.rawValue)
                        .accessibilityIdentifier("library.tab." + destination.rawValue)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.padding(.horizontal, 8).padding(.vertical, 3)
                .background(reduceTransparency ? AnyShapeStyle(card) : AnyShapeStyle(.thinMaterial), in: shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.08), radius: 9, y: 3)
            if section == .notes || (account.session != nil && !account.needsSignIn) {
                Button {
                    if section == .notes { sheet = .editor(Capture(), true) }
                    else { creatingIn = section }
                } label: {
                    Image(systemName: "plus").font(.title2.weight(.medium))
                        .foregroundStyle(card).frame(width: 54, height: 54)
                        .background(IndexStyle.ink, in: Circle())
                }.accessibilityLabel(section == .notes ? "New note" : section == .lists ? (openList == nil ? "New list" : "Add item") : "New reminder")
            }
        }
    }

    private func symbol(for destination: NotebookSection, selected: Bool) -> String {
        switch destination {
        case .notes: return selected ? "book.closed.fill" : "book.closed"
        case .lists: return "checklist"
        case .reminders: return selected ? "bell.fill" : "bell"
        }
    }

    private func setupSheet<V: View>(_ title: String, displayMode: NavigationBarItem.TitleDisplayMode = .large, @ViewBuilder content: () -> V) -> some View {
        NavigationView {
            content().navigationTitle(title).navigationBarTitleDisplayMode(displayMode)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil } } }
        }.navigationViewStyle(.stack)
    }

    private var groups: [SectionGroup] { grouped(notebook.notes) }

    private func grouped(_ entries: [Capture]) -> [SectionGroup] {
        let calendar = Calendar.current
        let days = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.created) }
        return days.keys.sorted(by: >).map { day in
            let title: String
            if calendar.isDateInToday(day) { title = "Today" }
            else if calendar.isDateInYesterday(day) { title = "Yesterday" }
            else if calendar.isDateInTomorrow(day) { title = "Tomorrow" }
            else { title = day.formatted(date: .abbreviated, time: .omitted) }
            return SectionGroup(id: String(day.timeIntervalSince1970), title: title, entries: days[day] ?? [])
        }
    }

    private func displayText(_ item: Capture) -> String {
        item.text.isEmpty && item.fromRing ? "Voice note" : item.text
    }

    private func preview(_ text: String, matching term: String) -> Text {
        guard !term.isEmpty, let match = text.localizedStandardRange(of: term) else { return Text(text) }
        let before = text[..<match.lowerBound]
        let lineStart = before.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let start = text.index(match.lowerBound, offsetBy: -32, limitedBy: lineStart) ?? lineStart
        let prefix = (start > lineStart ? "…" : "") + text[start..<match.lowerBound]
        let rest = text[match.upperBound...].prefix { !$0.isNewline }
        var excerpt = AttributedString(prefix)
        var hit = AttributedString(String(text[match]))
        hit.inlinePresentationIntent = .stronglyEmphasized
        excerpt += hit
        excerpt += AttributedString(String(rest))
        return Text(excerpt)
    }

    private func entryRow(_ item: Capture, inSearch: Bool = false) -> some View {
        let time = item.created.formatted(date: .omitted, time: .shortened)
        let audioOnly = item.fromRing && item.text.isEmpty
        let length = audioOnly ? recordingLengths[item.id] : nil
        let text = displayText(item)
        let match = inSearch && item.id.hasPrefix("saved-image-") ? ScreenshotSearchMatch(text: text, description: item.imageDescription, query: query) : nil
        return VStack(alignment: .leading, spacing: 0) {
            Button { sheet = .editor(item, false) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(time)
                        if let length { Spacer(); Label(length, systemImage: "waveform").monospacedDigit() }
                    }.font(.caption.weight(.medium)).foregroundStyle(IndexStyle.muted)
                    if let match, let session = account.session, notebook.cloudScope == session.scope {
                        ScreenshotSearchResult(match: match, cacheKey: session.generation + "/" + item.id) {
                            try await WindowImageTransfer.read(id: item.id, origin: session.origin, token: session.token, session: CloudTransport.shared.session)
                        }.id(session.generation + item.id)
                    } else if item.id.hasPrefix("saved-image-"), let session = account.session, notebook.cloudScope == session.scope {
                        HStack(spacing: 12) {
                            if let capture = SavedCaptureNote(id: item.id, text: text) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(capture.title).font(.headline).lineLimit(2)
                                    Text(capture.annotation.isEmpty ? capture.source : capture.annotation)
                                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                }
                                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                preview(text, matching: inSearch ? query : "").lineLimit(4)
                                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ScreenshotThumbnail(cacheKey: session.generation + "/" + item.id, size: CGSize(width: 80, height: 60)) {
                                try await WindowImageTransfer.read(id: item.id, origin: session.origin, token: session.token, session: CloudTransport.shared.session)
                            }.id(session.generation + item.id)
                        }
                    } else {
                        preview(text, matching: inSearch ? query : "").font(.body).lineSpacing(3).multilineTextAlignment(.leading)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 15)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.035), radius: 6, y: 3)
                .contentShape(Rectangle())
            }
            .accessibilityLabel([item.id.hasPrefix("saved-image-") ? "Screenshot" : nil, match?.title, match?.phrase ?? text, time, length].compactMap { $0 }.joined(separator: ", "))
            .task(id: audioOnly ? item.id : "") {
                guard audioOnly, recordingLengths[item.id] == nil,
                      let path = try? await IndexNoteAudio().recordingPath(id: item.id),
                      let duration = try? await AVURLAsset(url: URL(fileURLWithPath: path)).load(.duration),
                      duration.seconds.isFinite, duration.seconds > 0, !Task.isCancelled else { return }
                let seconds = max(1, Int(duration.seconds.rounded()))
                recordingLengths[item.id] = String(format: "%d:%02d", seconds / 60, seconds % 60)
            }
            if audioOnly, length != nil, speech.needsNotebookRetry(item) {
                Button(speech.isConfigured ? "Recording saved · Retry" : "Set up transcription") {
                    if speech.isConfigured { speech.retryNotebook(item) } else { sheet = .transcription }
                }.frame(minHeight: 44).padding(.leading, 18)
            } else if let session = account.session, session.scope == notebook.cloudScope,
                      let question = account.chat.attention?.first(where: { $0.id == item.id })?.question {
                Button(question) { sheet = .editor(item, false) }.frame(minHeight: 44).padding(.leading, 18)
            }
        }
        .padding(.bottom, 10)
    }

    private func emptyState(noMatches: Bool) -> some View {
        VStack(spacing: 9) {
            Image(systemName: noMatches ? "magnifyingglass" : "note.text")
                .font(.title).foregroundStyle(.secondary)
            Text(noMatches ? "No matching notes" : "Your first note")
                .font(.headline)
            Text(noMatches ? "Try a different word." : "Hold your ring to capture a thought.")
                .font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).multilineTextAlignment(.center).padding(.vertical, 42)
    }
}

extension ChatItem: SearchableLibraryItem {}
