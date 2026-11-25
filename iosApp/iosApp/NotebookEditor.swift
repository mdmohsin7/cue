import SwiftUI
import UserNotifications
import AVFoundation
import ComposeApp

enum NotebookAlerts {
    static let prefix = "indexvoice.notebook."
    static func cancel(_ id: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [prefix + id])
        center.removeDeliveredNotifications(withIdentifiers: [prefix + id])
    }
}

private struct EntryTextView: UIViewControllerRepresentable {
    @Binding var text: String
    let focusOnOpen: Bool

    final class Controller: UIViewController, UITextViewDelegate {
        let editor = UITextView()
        var onChange: (String) -> Void = { _ in }
        var needsInitialFocus = false

        override func loadView() {
            editor.font = .preferredFont(forTextStyle: .title3)
            editor.adjustsFontForContentSizeCategory = true
            editor.backgroundColor = .clear
            editor.accessibilityLabel = "Entry text"
            editor.delegate = self
            view = editor
        }

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            focusIfReady()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            focusIfReady()
        }

        private func focusIfReady() {
            if needsInitialFocus, editor.window != nil, editor.becomeFirstResponder() {
                needsInitialFocus = false
            }
        }

        func textViewDidChange(_ textView: UITextView) { onChange(textView.text) }
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.needsInitialFocus = focusOnOpen
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onChange = { text = $0 }
        if controller.editor.text != text, controller.editor.markedTextRange == nil {
            controller.editor.text = text
        }
    }
}

private final class NoteAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing = false
    @Published var issue: String?
    private var player: AVAudioPlayer?
    var elapsed: TimeInterval { player?.currentTime ?? 0 }

    func toggle(_ url: URL) {
        if playing { stop(); return }
        do {
            let next = try AVAudioPlayer(contentsOf: url)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            player = next
            next.delegate = self
            guard next.play() else { throw CocoaError(.fileReadUnknown) }
            issue = nil
            playing = true
        } catch {
            stop()
            issue = "Couldn’t play this recording."
        }
    }

    func stop() {
        guard let player else { return }
        player.delegate = nil
        player.stop()
        self.player = nil
        playing = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        stop()
        if !flag { issue = "Playback was interrupted." }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        stop()
        issue = "Couldn’t play this recording."
    }
}

private struct NoteRecording: View {
    let id: String
    @State private var url: URL?
    @State private var duration: TimeInterval = 0
    @StateObject private var player = NoteAudioPlayer()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let url {
                Button { player.toggle(url) } label: {
                    HStack(spacing: 14) {
                        Image(systemName: player.playing ? "stop.fill" : "play.fill").foregroundStyle(IndexStyle.accent)
                        TimelineView(.periodic(from: .now, by: player.playing ? 0.5 : 3600)) { _ in
                            HStack(spacing: 12) {
                                ProgressView(value: min(duration, player.elapsed), total: max(duration, 1))
                                    .tint(IndexStyle.accent)
                                let seconds = Int(player.playing ? player.elapsed : duration)
                                Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }.padding(.horizontal, 18).frame(minHeight: 56)
                    .background(IndexStyle.paper, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                }.buttonStyle(.plain)
                .accessibilityLabel(player.playing ? "Stop recording playback" : "Play recording")
            }
            if url == nil && player.issue == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 56)
                    .accessibilityLabel("Loading recording")
            }
            if let issue = player.issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
        }
        .task(id: id) {
            do {
                let path = try await IndexNoteAudio().recordingPath(id: id)
                guard !Task.isCancelled else { return }
                url = path.map { URL(fileURLWithPath: $0) }
                if let url, let audio = try? AVAudioFile(forReading: url), audio.processingFormat.sampleRate > 0 {
                    duration = Double(audio.length) / audio.processingFormat.sampleRate
                }
                if path == nil { player.issue = "Original audio unavailable." }
            } catch {
                if !Task.isCancelled { player.issue = "Couldn’t load the recording." }
            }
        }
        .onDisappear { player.stop() }
        .onChange(of: phase) { if $0 == .background { player.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in player.stop() }
    }
}

private struct NoteShareSheet: UIViewControllerRepresentable {
    let text: String
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct NoteSheetHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct QuickEntryHeight: ViewModifier {
    let height: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(height)]).presentationDragIndicator(.visible)
        } else { content }
    }
}

private struct NoteSheetPresentation: ViewModifier {
    let editing: Bool
    let contentHeight: CGFloat
    let isNew: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isNew {
            content.modifier(QuickEntryHeight(height: 192))
        } else if #available(iOS 16.0, *) {
            // The scroll content is measured without the navigation bar and grabber.
            let readingHeight = max(160, ceil(contentHeight) + 64)
            content
                .presentationDetents(editing ? [.large] : [.height(readingHeight), .large])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}

struct NotebookEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var notebook: Notebook
    @State private var entry: Capture
    @State private var summary: String?
    @State private var summarizing = false
    @ObservedObject private var account = JotringAccount.shared
    @State private var confirmDelete = false
    @State private var sharing = false
    @State private var webhookConfigured = false
    @State private var sending = false
    @State private var deliveryStatus = ""
    @ObservedObject private var dispatch = VoiceDispatch.shared
    @State private var recognition: Task<Void, Never>?
    @ObservedObject private var speech = RingSpeech.shared
    @State private var issue: String?
    @State private var noSpeech: Bool
    @State private var choosingProvider = false
    @State private var editing: Bool
    @State private var contentHeight: CGFloat = 160
    @State private var editBaseline = ""
    @State private var rememberSpelling: Spelling?
    let isNew: Bool

    init(_ entry: Capture, notebook: Notebook, isNew: Bool) {
        self.notebook = notebook
        self.isNew = isNew
        _editing = State(initialValue: isNew)
        _entry = State(initialValue: entry)
        _noSpeech = State(initialValue: UserDefaults.standard.string(forKey: "voice.audioOutcome." + entry.id) == "noSpeech")
    }

    private var audioOnlyView: Bool { entry.fromRing && entry.text.isEmpty && !editing }

    private var recordingDetail: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Voice note").font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(entry.created.formatted(date: .long, time: .shortened))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            NoteRecording(id: entry.id)
            VStack(alignment: .leading, spacing: 8) {
                if recognition != nil {
                    ProgressView("Transcribing…").font(.subheadline).frame(minHeight: 44)
                } else {
                    if noSpeech {
                        Text("No clear speech detected.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button {
                        if speech.isConfigured { transcribe() }
                        else { choosingProvider = true }
                    } label: {
                        Label(speech.isConfigured ? (noSpeech ? "Retry transcription" : "Transcribe") : "Set up transcription",
                              systemImage: noSpeech && speech.isConfigured ? "arrow.clockwise" : "text.bubble")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16).frame(minHeight: 44)
                            .overlay(Capsule().strokeBorder(IndexStyle.rule))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if audioOnlyView {
                        recordingDetail
                    } else if editing && !isNew {
                        Text(entry.created.formatted(date: .long, time: .shortened))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if editing {
                        ZStack(alignment: .topLeading) {
                            EntryTextView(text: $entry.text, focusOnOpen: true).frame(height: isNew ? 106 : 175)
                            if entry.text.isEmpty {
                                Text("Write a note…").font(.title3).foregroundStyle(.secondary)
                                    .padding(.top, 8).padding(.leading, 5)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        if !isNew, let candidate = Spelling.suggestion(before: editBaseline, after: entry.text) {
                            Toggle("Remember “"+candidate.heard+"” as “"+candidate.spelling+"”", isOn: Binding(
                                get: { rememberSpelling == candidate }, set: { rememberSpelling = $0 ? candidate : nil }))
                                .font(.subheadline)
                        }
                    } else if !entry.text.isEmpty {
                        NoteLinkedActions(noteID: entry.id, scope: notebook.cloudScope,
                                          pendingSync: notebook.cloudJournal?.pending[entry.id] != nil) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(entry.created.formatted(date: .long, time: .shortened))
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Text(entry.text).font(.title2).lineSpacing(3)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                        if entry.fromRing { NoteRecording(id: entry.id) }
                        if summarizing { ProgressView("Summarizing…") }
                        if let summary {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("Summary", systemImage: "text.alignleft").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Text(summary).font(.body).textSelection(.enabled)
                                Button("Copy summary") { UIPasteboard.general.string = summary }.font(.footnote)
                            }.padding().frame(maxWidth: .infinity, alignment: .leading)
                                .background(IndexStyle.paper, in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                    if recognition != nil && !audioOnlyView {
                        ProgressView("Transcribing…").font(.subheadline)
                    }
                    if sending { ProgressView("Sending…").font(.subheadline) }
                    else if !deliveryStatus.isEmpty { Text(deliveryStatus).font(.caption).foregroundStyle(.secondary) }
                    if let issue { Text(issue).font(.callout).foregroundStyle(.red) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 16)
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: NoteSheetHeight.self, value: geometry.size.height)
                })
            }
            .background(IndexStyle.surface.ignoresSafeArea())
            .navigationTitle(isNew ? "New note" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing ? "Cancel" : "Done") {
                        if editing && !isNew {
                            recognition?.cancel()
                            if let saved = notebook.entries.first(where: { $0.id == entry.id }) { entry = saved }
                            editing = false
                            issue = nil
                        } else { dismiss() }
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if editing {
                        Button("Save", action: save).disabled(entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("Edit") { editBaseline = entry.text; rememberSpelling = nil; editing = true }
                        Menu {
                            if !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                if account.session != nil {
                                    Button {
                                        let original = entry.text
                                        summarizing = true
                                        Task { @MainActor in
                                            defer { summarizing = false }
                                            do { let result = try await account.summary(original); if entry.text == original { summary = result } }
                                            catch { issue = error.localizedDescription }
                                        }
                                    } label: { Label("Summarize", systemImage: "text.alignleft") }.disabled(summarizing)
                                }
                                Button { sharing = true } label: { Label("Share text", systemImage: "square.and.arrow.up") }
                                if webhookConfigured {
                                    Button(action: sendToWebhook) { Label("Send to webhook", systemImage: "paperplane") }
                                        .disabled(sending)
                                }
                            }
                            if entry.fromRing && speech.isConfigured && !entry.text.isEmpty {
                                Button(action: transcribe) { Label("Transcribe again", systemImage: "waveform") }
                                    .disabled(recognition != nil)
                            }
                            Divider()
                            Button(role: .destructive) { confirmDelete = true } label: {
                                Label("Delete note", systemImage: "trash")
                            }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("More actions")
                    }
                }
            }
            .onChange(of: entry.text) { _ in summary = nil }
            .onChange(of: account.session?.generation) { _ in summary = nil }
            .sheet(isPresented: $sharing) { NoteShareSheet(text: entry.text) }
            .sheet(isPresented: $choosingProvider) {
                NavigationView {
                    TranscriptionSettings().toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { choosingProvider = false } }
                    }
                }.navigationViewStyle(.stack)
            }
            .confirmationDialog("Delete this entry?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    do { try notebook.delete(entry); NotebookAlerts.cancel(entry.id); dismiss() }
                    catch { issue = "Couldn’t delete this entry. Try again." }
                }
            }
        }.navigationViewStyle(.stack).tint(IndexStyle.accent)
        .onPreferenceChange(NoteSheetHeight.self) { if !editing && $0 > 0 { contentHeight = $0 } }
        .modifier(NoteSheetPresentation(editing: editing, contentHeight: contentHeight, isNew: isNew))
        .task(id: entry.id) {
            guard !isNew else { return }
            webhookConfigured = !((try? await IndexAgent().title()) ?? "").isEmpty
            deliveryStatus = IndexAgent().status(id: entry.id)
        }
        .onReceive(dispatch.$status) { _ in
            if !isNew { deliveryStatus = IndexAgent().status(id: entry.id) }
        }
        .onDisappear { recognition?.cancel() }
        .onReceive(notebook.$entries) { items in
            guard entry.audioOnly == true, let saved = items.first(where: { $0.id == entry.id }),
                  saved.audioOnly != true else { return }
            if entry.text.isEmpty { entry.text = saved.text }
            entry.audioOnly = nil
        }
    }

    @MainActor private func sendToWebhook() {
        guard !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            deliveryStatus = (try? await IndexAgent().send(id: entry.id, text: entry.text, target: nil))
                ?? "Delivery unconfirmed. Review this note and retry."
        }
    }

    @MainActor private func transcribe() {
        guard recognition == nil else { return }
        issue = nil
        let original = entry.text
        recognition = Task {
            defer { recognition = nil }
            do {
                let words = try await speech.transcriptForReview(id: entry.id)
                guard !Task.isCancelled else { return }
                guard entry.text == original else {
                    issue = "Text changed during transcription. Tap Transcribe again to retry."
                    return
                }
                editing = true
                editBaseline = words
                rememberSpelling = nil
                entry.text = words
                entry.audioOnly = nil
            } catch {
                if !Task.isCancelled {
                    if error as? TranscriptionFailure == .noSpeech, audioOnlyView {
                        noSpeech = true
                    } else {
                        noSpeech = false
                        issue = (error as? TranscriptionFailure)?.message ?? "Couldn’t transcribe this recording. Try again."
                    }
                }
            }
        }
    }

    @MainActor private func save() {
        var value = entry
        value.text = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.text.isEmpty else { return }
        do { try notebook.save(value) } catch { issue = "Couldn’t save your changes. Try again."; return }
        if let rule = rememberSpelling, rule == Spelling.suggestion(before: editBaseline, after: value.text) {
            Vocabulary.remember(rule, scope: notebook.cloudScope)
            Task { await JotringAccount.shared.refresh() }
        }
        if isNew { dismiss() }
        else { entry = value; editing = false; issue = nil }
    }
}
