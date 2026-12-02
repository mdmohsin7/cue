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

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let preferred = uiViewController.editor.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: max(44, min(240, ceil(preferred))))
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
    @Published private var offset: TimeInterval = 0
    var elapsed: TimeInterval { player?.currentTime ?? offset }

    func seek(to time: TimeInterval) {
        offset = time
        player?.currentTime = time
    }

    func toggle(_ url: URL) {
        if playing {
            player?.pause()
            offset = player?.currentTime ?? 0
            playing = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            return
        }
        do {
            let next = try player ?? AVAudioPlayer(contentsOf: url)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            player = next
            next.delegate = self
            next.currentTime = offset
            guard next.play() else { throw CocoaError(.fileReadUnknown) }
            issue = nil
            playing = true
        } catch {
            stop()
            issue = "Couldn’t play this recording."
        }
    }

    func stop() {
        offset = 0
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

private struct RecordingScrubber: UIViewRepresentable {
    var elapsed: TimeInterval
    var duration: TimeInterval
    var seek: (TimeInterval) -> Void

    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider()
        let size = CGSize(width: 14, height: 14)
        let thumb = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
        }.withRenderingMode(.alwaysTemplate)
        slider.setThumbImage(thumb, for: .normal)
        slider.tintColor = .label
        slider.maximumTrackTintColor = .tertiaryLabel
        slider.accessibilityLabel = "Recording position"
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return slider
    }

    final class Coordinator: NSObject {
        var seek: (TimeInterval) -> Void
        init(seek: @escaping (TimeInterval) -> Void) { self.seek = seek }
        @objc func changed(_ slider: UISlider) { seek(TimeInterval(slider.value)) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(seek: seek) }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.seek = seek
        slider.maximumValue = Float(max(duration, 0.01))
        slider.isEnabled = duration > 0
        if !slider.isTracking { slider.value = Float(min(duration, elapsed)) }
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
                TimelineView(.periodic(from: .now, by: player.playing ? 0.25 : 3600)) { _ in
                    HStack(spacing: 10) {
                        Button { player.toggle(url) } label: {
                            Image(systemName: player.playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .offset(x: player.playing ? 0 : 1)
                                .frame(width: 34, height: 34)
                                .background(IndexStyle.surface, in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(player.playing ? "Pause recording" : "Play recording")
                        RecordingScrubber(elapsed: player.elapsed, duration: duration, seek: player.seek)
                            .frame(maxWidth: .infinity).frame(height: 44)
                        let remaining = max(0, Int((duration - player.elapsed).rounded()))
                        Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                            .accessibilityLabel("Time remaining")
                    }
                    .padding(.leading, 6).padding(.trailing, 14).frame(minHeight: 54)
                    .background(IndexStyle.paper, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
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
    @Environment(\.dynamicTypeSize) private var typeSize
    let contentHeight: CGFloat
    let isNew: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isNew {
            content.modifier(QuickEntryHeight(height: 192))
        } else if #available(iOS 16.0, *) {
            // A keyboard-presented sheet already reserves its lower safe area.
            let fittedHeight = max(160, ceil(contentHeight) + (editing ? 30 : 64))
            content
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : (editing ? [.height(fittedHeight)] : [.height(fittedHeight), .large]))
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
    @State private var conversion: NotebookSection?
    @State private var actionRevision = 0
    @State private var selectedPassage = ""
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
    private let draftKey: String
    @State private var confirmDiscard = false
    private var hasEdits: Bool {
        editing && !isNew && entry.text != notebook.entries.first(where: { $0.id == entry.id })?.text
    }
    private func cancelEditing() {
        recognition?.cancel()
        if let saved = notebook.entries.first(where: { $0.id == entry.id }) { entry = saved }
        editing = false
        issue = nil
    }

    init(_ entry: Capture, notebook: Notebook, isNew: Bool) {
        self.notebook = notebook
        self.isNew = isNew
        _editing = State(initialValue: isNew)
        draftKey = "editor.new." + (notebook.cloudScope ?? "local")
        var initial = entry
        if isNew, let saved = UserDefaults.standard.string(forKey: draftKey) { initial.text = saved }
        _entry = State(initialValue: initial)
        _noSpeech = State(initialValue: UserDefaults.standard.string(forKey: "voice.audioOutcome." + entry.id) == "noSpeech")
    }

    private var audioOnlyView: Bool { entry.fromRing && entry.text.isEmpty && !editing }

    @ViewBuilder private var transcriptionAction: some View {
        if recognition != nil {
            ProgressView("Transcribing…").font(.subheadline).frame(minHeight: 44)
        } else {
            HStack(spacing: 12) {
                if noSpeech {
                    Text("No clear speech detected.").font(.subheadline).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                Button {
                    if speech.isConfigured { transcribe() } else { choosingProvider = true }
                } label: {
                    Text(speech.isConfigured ? (noSpeech ? "Retry" : "Transcribe") : "Set up transcription")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44, alignment: noSpeech ? .trailing : .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                .accessibilityLabel(speech.isConfigured && noSpeech ? "Retry transcription" : (speech.isConfigured ? "Transcribe" : "Set up transcription"))
            }
        }
    }

    private func startEditing() {
        editBaseline = entry.text
        rememberSpelling = nil
        editing = true
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: audioOnlyView ? 8 : 16) {
                    if audioOnlyView || (editing && !isNew) {
                        Text(entry.created.formatted(date: .long, time: .shortened))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if editing {
                        ZStack(alignment: .topLeading) {
                            if #available(iOS 16.0, *), !isNew {
                                EntryTextView(text: $entry.text, focusOnOpen: true).fixedSize(horizontal: false, vertical: true)
                            } else {
                                EntryTextView(text: $entry.text, focusOnOpen: true).frame(height: isNew ? 106 : 128)
                            }
                            if entry.text.isEmpty {
                                Text("Write a note…").font(.title3).foregroundStyle(.secondary)
                                    .padding(.top, 8).padding(.leading, 5)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        if !isNew, let candidate = Spelling.suggestion(before: editBaseline, after: entry.text) {
                            Toggle("Remember “"+candidate.heard+"” as “"+candidate.spelling+"”", isOn: Binding(
                                get: { rememberSpelling == candidate }, set: { rememberSpelling = $0 ? candidate : nil }))
                                .tint(IndexStyle.toggleOn)
                                .font(.subheadline)
                        }
                    } else if !entry.text.isEmpty {
                        NoteLinkedActions(noteID: entry.id, scope: notebook.cloudScope,
                                          pendingSync: notebook.cloudJournal?.pending[entry.id] != nil) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(entry.created.formatted(date: .long, time: .shortened))
                                    .font(.subheadline).foregroundStyle(.secondary)
                                if entry.id.hasPrefix("saved-image-"), let session = account.session, notebook.cloudScope == session.scope {
                                    WindowImagePreview {
                                        try await WindowImageTransfer.read(id: entry.id, origin: session.origin, token: session.token, session: CloudTransport.shared.session)
                                    }.id(session.generation + entry.id)
                                }
                                if let capture = SavedCaptureNote(id: entry.id, text: entry.text) {
                                    SavedCaptureDetail(note: capture)
                                } else {
                                    SelectableNoteText(text: entry.text, selection: $selectedPassage)
                                }
                            }
                        }
                        .id(actionRevision)
                        if let active = account.session, notebook.cloudScope == active.scope, !entry.isDictation, !entry.text.isEmpty {
                            NoteSummaryPanel(text: entry.text, cached: entry.savedSummary) { generate in
                                try await account.noteSummary(entry.id, entry.text, generate: generate)
                            }.id(active.generation + entry.id)
                        }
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
                    if entry.fromRing { NoteRecording(id: entry.id) }
                    if audioOnlyView { transcriptionAction }
                    if recognition != nil && !audioOnlyView {
                        ProgressView("Transcribing…").font(.subheadline)
                    }
                    if sending { ProgressView("Sending…").font(.subheadline) }
                    else if !deliveryStatus.isEmpty {
                        if deliveryStatus == "Sent to Claude Code", let raw = IndexAgent().sessionUrl(id: entry.id), let url = URL(string: raw) {
                            Link("Open Claude Code session", destination: url).font(.subheadline)
                        } else { Text(deliveryStatus).font(.caption).foregroundStyle(.secondary) }
                    }
                    if let issue { Text(issue).font(.callout).foregroundStyle(.red) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 16)
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: NoteSheetHeight.self, value: geometry.size.height)
                })
            }
            .background(IndexStyle.surface.ignoresSafeArea())
            .navigationTitle(isNew ? "New note" : (entry.isDictation ? "Dictation" : (audioOnlyView ? "Voice note" : "")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing && !isNew ? "Cancel" : (isNew ? "Close" : "Done")) {
                        if editing && !isNew {
                            if hasEdits { confirmDiscard = true } else { cancelEditing() }
                        } else { dismiss() }
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if editing {
                        Button("Save", action: save).disabled(entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        if !audioOnlyView { Button("Edit", action: startEditing) }
                        Menu {
                            if audioOnlyView { Button(action: startEditing) { Label("Add text", systemImage: "pencil") } }
                            if !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                if let active = account.session, notebook.cloudScope == active.scope, !entry.isDictation {
                                    Button { conversion = .reminders } label: { Label("Remind me", systemImage: "bell") }
                                    Button { conversion = .lists } label: { Label("Add to list", systemImage: "checklist") }
                                }
                                if account.session != nil && (entry.isDictation || notebook.cloudScope != account.session?.scope) {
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
                                if UIApplication.shared.canOpenURL(URL(string: "grokbot://app/v1/prompt")!) {
                                    Button {
                                        guard let raw = IndexAgent().grokDraftUrl(text: entry.text), let url = URL(string: raw) else {
                                            issue = "Grok Bot accepts drafts up to 1,000 characters."
                                            return
                                        }
                                        UIApplication.shared.open(url) { opened in
                                            if !opened { issue = "Couldn’t open Grok Bot." }
                                        }
                                    } label: { Label("Draft in Grok Bot", systemImage: "bubble.left") }
                                }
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
                                Label(entry.isDictation ? "Delete dictation" : "Delete note", systemImage: "trash")
                            }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("More actions")
                    }
                }
            }
            .onChange(of: entry.text) { _ in summary = nil }
            .onChange(of: account.session?.generation) { _ in summary = nil; conversion = nil; selectedPassage = "" }
            .sheet(item: $conversion) { destination in
                NewCollectionItem(reminder: destination == .reminders, initialList: nil, names: account.chat.listNames,
                                  sourceNote: entry.id, initialTitle: selectedPassage.isEmpty ? entry.text : selectedPassage) { _ in
                    conversion = nil
                    actionRevision += 1
                }
            }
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
        .onPreferenceChange(NoteSheetHeight.self) { if $0 > 0 { contentHeight = $0 } }
        .modifier(NoteSheetPresentation(editing: editing, contentHeight: contentHeight, isNew: isNew))
        .task(id: entry.id) {
            guard !isNew else { return }
            webhookConfigured = !((try? await IndexAgent().title()) ?? "").isEmpty
            deliveryStatus = IndexAgent().status(id: entry.id)
        }
        .onReceive(dispatch.$status) { _ in
            if !isNew { deliveryStatus = IndexAgent().status(id: entry.id) }
        }
        .interactiveDismissDisabled(hasEdits)
        .confirmationDialog("Discard your edits?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive, action: cancelEditing)
            Button("Keep editing", role: .cancel) {}
        }
        .onChange(of: entry.text) { text in
            if isNew { UserDefaults.standard.set(text, forKey: draftKey) }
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
        if isNew { UserDefaults.standard.removeObject(forKey: draftKey); dismiss() }
        else { entry = value; editing = false; issue = nil }
    }
}

private struct SelectableNoteText: UIViewRepresentable {
    let text: String
    @Binding var selection: String

    final class Coordinator: NSObject, UITextViewDelegate {
        var selection: Binding<String>
        init(_ selection: Binding<String>) { self.selection = selection }
        func textViewDidChangeSelection(_ view: UITextView) {
            if let range = view.selectedTextRange { selection.wrappedValue = view.text(in: range) ?? "" }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selection) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.font = .preferredFont(forTextStyle: .title2)
        view.adjustsFontForContentSizeCategory = true
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}
