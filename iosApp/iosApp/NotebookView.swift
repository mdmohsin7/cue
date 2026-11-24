import SwiftUI

struct NotebookView<Settings: View, Ring: View>: View {
    @ObservedObject var notebook: Notebook
    let ringName: String
    let paired: Bool
    let needsSpeechKey: Bool
    @ViewBuilder let settings: () -> Settings
    @ViewBuilder let ring: () -> Ring

    @Environment(\.indexCaptureActivity) private var captureActivity
    @ObservedObject private var account = JotringAccount.shared
    @State private var sheet: Sheet?
    @State private var search = ""
    @AppStorage("jotring.setup.nextSteps") private var showNextSteps = false
    @Environment(\.dynamicTypeSize) private var typeSize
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
        let sections = groups
        let count = sections.reduce(0) { $0 + $1.entries.count }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { sheet = .ring } label: {
                    HStack(spacing: 7) {
                        Circle().fill(paired ? Color.green : .secondary).frame(width: 6, height: 6)
                        Text(paired ? "Index 01" : "Pair Index 01").font(.subheadline.weight(.medium))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(card, in: Capsule()).frame(minHeight: 44)
                }
                .accessibilityLabel(paired ? (ringName.isEmpty ? "Index 01" : ringName) + ", paired" : "Pair Index 01")
                .accessibilityHint("Opens ring details")
                Spacer(minLength: 0)
                if account.session?.syncing == true {
                    Button { sheet = .recall } label: {
                        Image(systemName: "text.magnifyingglass").frame(width: 44, height: 44)
                    }.accessibilityLabel("Ask Jotring")
                }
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
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !query.isEmpty {
                        Text("\(count) \(count == 1 ? "match" : "matches")")
                            .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    if needsSpeechKey && query.isEmpty {
                        Button { sheet = .transcription } label: { Label("Set up transcription", systemImage: "waveform") }
                            .foregroundStyle(IndexStyle.accent).padding(.vertical, 12)
                    }
                    if let issue = notebook.issue {
                        Text(issue).padding(.top, 10)
                        Button("Dismiss") { notebook.issue = nil }.foregroundStyle(IndexStyle.accent)
                    }
                    if sections.isEmpty { emptyState }
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(sections) { group in
                            Text(group.title).font(.title.weight(.semibold))
                                .padding(.top, group.id == sections.first?.id ? 0 : 18).padding(.bottom, 14).accessibilityAddTraits(.isHeader)
                            ForEach(group.entries) { item in entryRow(item) }
                        }
                    }
                    if showNextSteps && query.isEmpty {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Button("Dictate in other apps") { sheet = .keyboard }
                                Button("Connect a Mac") { sheet = .mac }
                            }.font(.subheadline).buttonStyle(.borderless)
                            Spacer()
                            Button { showNextSteps = false } label: {
                                Image(systemName: "xmark").frame(width: 44, height: 44)
                            }.accessibilityLabel("Dismiss setup suggestions")
                        }.padding(.top, 12)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 22)
                .padding(.bottom, 20)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if captureActivity != .idle {
                    CaptureIndicator(activity: captureActivity)
                }
                HStack(spacing: 10) {
                    searchBar
                    if !searchFocused && search.isEmpty {
                        Button { sheet = .editor(Capture(), true) } label: {
                            Image(systemName: "plus").font(.title3.weight(.medium))
                                .frame(width: 48, height: 48)
                                .foregroundStyle(card).background(IndexStyle.ink, in: Circle())
                        }.accessibilityLabel("New note")
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 7)
            .background(canvas)
        }
        .foregroundStyle(.primary).buttonStyle(.plain)
        .background(canvas.ignoresSafeArea()).tint(IndexStyle.accent)
        .sheet(item: $sheet) { destination in
            Group {
                switch destination {
                case .recall: setupSheet("Ask Jotring") { RecallView() }
                case .keyboard: setupSheet("iPhone keyboard") { KeyboardSettings() }
                case .mac: setupSheet("Mac connection") { Form { PairMacSection() }.indexFormSurface() }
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
        .onReceive(account.$ringPresentation.compactMap { $0 }) { id in
            sheet = .recall
            DispatchQueue.main.async { account.didPresentRingResult(id) }
        }
        .onReceive(notebook.$openedReminder.compactMap { $0 }) { id in
            if let item = notebook.entries.first(where: { $0.id == id }) { sheet = .editor(item, false) }
            notebook.openedReminder = nil
        }
    }

    private var query: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Button { searchFocused = true } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(IndexStyle.muted)
                        .frame(width: 42, height: 44)
                }.accessibilityHidden(true)
                TextField("Search notes", text: $search)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { searchFocused = false }
                    .frame(minHeight: 44)
                if !search.isEmpty {
                    Button {
                        search = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(IndexStyle.muted).frame(width: 44, height: 44)
                    }.accessibilityLabel("Clear search")
                }
            }
            .frame(minHeight: 48)
            .background(card, in: Capsule())
            if searchFocused || !search.isEmpty {
                Button("Cancel") {
                    searchFocused = false
                    search = ""
                }.foregroundStyle(IndexStyle.accent).frame(minHeight: 44)
            }
        }
    }

    private func setupSheet<V: View>(_ title: String, @ViewBuilder content: () -> V) -> some View {
        NavigationView {
            content().navigationTitle(title).navigationBarTitleDisplayMode(.large)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil } } }
        }.navigationViewStyle(.stack)
    }

    private var groups: [SectionGroup] {
        let term = query
        let filtered = term.isEmpty ? notebook.entries : notebook.entries.filter {
            let title = $0.text.isEmpty && $0.fromRing ? "Ring recording" : $0.text
            return title.localizedStandardContains(term)
        }
        let calendar = Calendar.current
        let days = Dictionary(grouping: filtered) { calendar.startOfDay(for: $0.created) }
        return days.keys.sorted(by: >).map { day in
            let title: String
            if calendar.isDateInToday(day) { title = "Today" }
            else if calendar.isDateInYesterday(day) { title = "Yesterday" }
            else if calendar.isDateInTomorrow(day) { title = "Tomorrow" }
            else { title = day.formatted(date: .abbreviated, time: .omitted) }
            return SectionGroup(id: String(day.timeIntervalSince1970), title: title, entries: days[day] ?? [])
        }
    }

    private func entryRow(_ item: Capture) -> some View {
        let time = item.created.formatted(date: .omitted, time: .shortened)
        let text = item.text.isEmpty && item.fromRing ? "Ring recording" : item.text
        return Button { sheet = .editor(item, false) } label: {
            let words = Text(text).font(.body).multilineTextAlignment(.leading)
            let stamp = Text(time).font(.caption).foregroundStyle(.secondary)
            let stacked = VStack(alignment: .leading, spacing: 9) {
                words.lineSpacing(3).lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                stamp
            }
            Group {
                if #available(iOS 16, *), !typeSize.isAccessibilitySize, !text.contains("\n") {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            words.fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 0)
                            stamp.fixedSize()
                        }
                        stacked
                    }
                } else {
                    stacked
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 58)
            .background(card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(text + ", " + time)
        .padding(.bottom, 10)
    }

    private var emptyState: some View {
        VStack(spacing: 9) {
            Image(systemName: query.isEmpty ? "note.text" : "magnifyingglass")
                .font(.title).foregroundStyle(.secondary)
            Text(!query.isEmpty ? "No matching notes" : "Your first note")
                .font(.headline)
            Text(!query.isEmpty ? "Try a different word." : "Hold your ring to capture a thought, or tap + to write.")
                .font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).multilineTextAlignment(.center).padding(.vertical, 42)
    }
}
