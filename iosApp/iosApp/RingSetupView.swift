import SwiftUI
import CoreBluetooth

enum RingSetupStep: String {
    case initial, account, calendar, pair, speech, record, finished
}

struct RingSetupView: View {
    @Binding var step: RingSetupStep
    let paired: Bool
    @StateObject private var ring = RingPanelModel()
    @ObservedObject private var speech = RingSpeech.shared
    @ObservedObject private var notebook = Notebook.shared
    @Environment(\.indexCaptureActivity) private var activity
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("jotring.setup.recordAfter") private var recordAfter = 0.0
    @AppStorage("jotring.setup.nextSteps") private var nextSteps = false
    @State private var choosingProvider = false
    @State private var tryingDictation = false
    @State private var requestingSpeech = false

    @State private var goingBack = false
    @State private var sawHold = false
    @State private var previousRecordingID: String?
    @Environment(\.layoutDirection) private var layoutDirection

    private var practiceNote: Capture? {
        guard step == .record, recordAfter > 0 else { return nil }
        let latest = notebook.notes.first {
            $0.fromRing && $0.created.timeIntervalSince1970 >= recordAfter
        }
        return latest?.id == previousRecordingID ? nil : latest
    }

    private var practiceTranscript: String? {
        guard let note = practiceNote, note.audioOnly != true, !note.text.isEmpty else { return nil }
        return note.text
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let forward = (layoutDirection == .leftToRight) != goingBack
        let offset: CGFloat = forward ? 58 : -58
        return .asymmetric(insertion: .offset(x: offset).combined(with: .opacity),
                           removal: .offset(x: -offset).combined(with: .opacity))
    }

    private func navigate(to destination: RingSetupStep, back: Bool = false) {
        goingBack = back
        step = destination
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if step == .calendar {
                    Text("Cue").font(.headline).frame(minHeight: 44)
                } else {
                    Button { navigate(to: step == .record ? .speech : (step == .pair ? .calendar : .pair), back: true) } label: {
                        Image(systemName: "chevron.left").font(.body.weight(.medium))
                            .frame(width: 44, height: 44)
                            .background(IndexStyle.surface, in: Circle())
                    }
                    .accessibilityLabel("Back").disabled(requestingSpeech)
                }
                Spacer(minLength: 0)
                if practiceTranscript == nil && step != .calendar {
                    Button { step = .finished } label: {
                        Text("Skip for now")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityHint("Opens your notebook. You can resume setup in Settings.")
                    .disabled(ring.pairing || requestingSpeech)
                }
            }
            .padding(.horizontal, 22).padding(.top, 6)
            GeometryReader { viewport in
                ScrollView {
                    stepContent
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 24)
                        .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                }
                .id(step).transition(pageTransition)
            }.clipped().animation(.timingCurve(0.23, 1, 0.32, 1, duration: reduceMotion ? 0.15 : 0.26), value: step)
        }
        .background(IndexStyle.paper.ignoresSafeArea()).tint(IndexStyle.accent)
        .sheet(isPresented: $choosingProvider) {
            NavigationView {
                TranscriptionSettings()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { choosingProvider = false } } }
            }.navigationViewStyle(.stack)
        }
        .sheet(isPresented: $tryingDictation) {
            DictationSetupGuide {
                tryingDictation = false
                finishCapture()
            }
        }
        .onAppear { resumeCapture() }
        .onChange(of: phase) { if $0 == .active { resumeCapture() } }
        .onChange(of: paired) { if !$0 && (step == .record || step == .speech) { navigate(to: .pair, back: true) } }
        .onChange(of: step) { if $0 != .pair { ring.close() } }
        .onChange(of: activity) { current in
            guard step == .record, current == .recording else { return }
            previousRecordingID = practiceNote?.id ?? previousRecordingID
            sawHold = true
        }
        .onDisappear { ring.close() }
    }

    private var stepContent: some View {
        VStack(spacing: 26) {
            stepProgress
            switch step {
            case .calendar:
                Image(systemName: "calendar").font(.system(size: 48)).accessibilityHidden(true)
                heading("Save events to Calendar", "Ask your ring to schedule something and Cue can add it to your calendar.")
                CalendarPermissionControl(continueSetup: { navigate(to: .pair) })
            case .pair:
                ZStack {
                    Circle().fill(RadialGradient(colors: [IndexStyle.ink.opacity(0.12), .clear],
                                                 center: .center, startRadius: 20, endRadius: 99))
                    Circle().strokeBorder(IndexStyle.ink.opacity(0.09), lineWidth: 1).padding(6)
                    Image("IndexSketch").resizable().scaledToFit().padding(20)
                        .shadow(color: .black.opacity(0.15), radius: 7, y: 5)
                    if paired {
                        Image(systemName: "checkmark").font(.footnote.weight(.bold))
                            .foregroundStyle(IndexStyle.surface).frame(width: 32, height: 32)
                            .background(IndexStyle.ink, in: Circle())
                            .overlay(Circle().stroke(IndexStyle.paper, lineWidth: 3))
                            .offset(x: 63, y: 64)
                    }
                }.frame(width: 184, height: 184).accessibilityHidden(true)
                heading(paired ? "Your ring is ready" : "Pair your Index 01",
                        paired ? nil :
                            "Press the ring button, then scan nearby.")
                if paired {
                    primary("Continue") { navigate(to: .speech) }
                } else {
                    RingPairingActions(reading: ring.reading, searching: ring.searched,
                                       pairing: ring.pairing, scan: ring.scan, pair: ring.pair, alignment: .center)
                        .frame(maxWidth: 330)
                    if let message = ring.message {
                        Text(message).font(.callout)
                        if CBManager.authorization == .denied,
                           let url = URL(string: UIApplication.openSettingsURLString) {
                            Link("Open iPhone Settings", destination: url)
                        }
                    }
                }
            case .speech:
                heading("Choose transcription")
                if let provider = suggestedProvider {
                    Button { choosingProvider = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: provider.isLocal ? "iphone" : "cloud")
                                .font(.title2).frame(width: 40, height: 48).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(provider.name).font(.headline)
                                Text(provider.isLocal ? "Audio stays on this iPhone" : "Audio sent to " + provider.name)
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }.multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.medium))
                                .foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .padding(18).frame(maxWidth: .infinity)
                        .background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .buttonStyle(.plain).accessibilityHint("Choose another transcription provider")
                    .accessibilityIdentifier("setup.provider")
                    .frame(maxWidth: 350)
                    primary(speech.isConfigured ? "Continue" : "Use Apple Speech") {
                        if speech.isConfigured { beginCapture() }
                        else { enableAppleSpeech() }
                    }.disabled(requestingSpeech)
                } else {
                    Text(AppleSpeech.access.explanation).font(.callout).foregroundStyle(.secondary)
                    primary("Choose a provider") { choosingProvider = true }
                }
            case .record:
                heading("Your first note", practiceTranscript == nil
                        ? "Hold the button, speak, then release."
                        : nil)
                VStack(alignment: .leading, spacing: 17) {
                    practiceStatus
                    Text(practiceTranscript ?? "“That little café is worth another visit.”")
                        .font(.title2).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("setup.practice.words")
                }
                .multilineTextAlignment(.leading)
                .padding(24).padding(.trailing, 6)
                .frame(maxWidth: 350, minHeight: 135, alignment: .leading)
                .background(NotePaper().fill(IndexStyle.surface))
                .overlay(alignment: .topTrailing) {
                    Path { path in
                        path.move(to: .zero); path.addLine(to: CGPoint(x: 24, y: 24))
                        path.addLine(to: CGPoint(x: 4, y: 24))
                        path.addQuadCurve(to: CGPoint(x: 0, y: 20), control: CGPoint(x: 0, y: 24))
                        path.closeSubpath()
                    }.fill(IndexStyle.ink.opacity(0.14)).frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                }
                .shadow(color: .black.opacity(0.05), radius: 9, y: 4)
                if let issue = notebook.issue ?? speech.issue, practiceTranscript == nil {
                    Text(issue).font(.callout)
                }
                if practiceTranscript != nil {
                    VStack(spacing: 6) {
                        primary("Try dictation") { tryingDictation = true }
                        Button("Open notebook", action: finishCapture).frame(minHeight: 44)
                    }
                } else if let note = practiceNote, activity == .idle,
                          UserDefaults.standard.string(forKey: "voice.audioOutcome." + note.id) != nil {
                    Text("Recording saved. Hold to try again.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Open notebook") { step = .finished }
                }
            case .initial, .account, .finished:
                EmptyView()
            }
        }
    }

    @ViewBuilder private var practiceStatus: some View {
        HStack(spacing: 9) {
            if practiceTranscript != nil {
                Label("Saved to notebook", systemImage: "checkmark.circle.fill")
            } else if activity == .recording {
                RecordingPulse(reduceMotion: reduceMotion)
                Text(activity.label)
            } else if activity == .receiving {
                Label(activity.label, systemImage: "waveform")
            } else if let note = practiceNote {
                if speech.isTranscribing && speech.transcribingID == note.id {
                    ProgressView().controlSize(.small)
                    Text("Transcribing…")
                } else if UserDefaults.standard.string(forKey: "voice.audioOutcome." + note.id) == "noSpeech" {
                    Label("No clear speech detected", systemImage: "waveform")
                } else {
                    Label("Audio saved", systemImage: "waveform")
                }
            } else if sawHold {
                Label("Waiting for recording", systemImage: "arrow.down.circle")
            } else {
                Label("Try saying", systemImage: "quote.opening")
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
        .frame(minHeight: 22, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var suggestedProvider: TranscriptionProvider? {
        if speech.isConfigured { return speech.provider }
        let access = AppleSpeech.access
        return access == .ready || access == .needsPermission ? .appleSpeech : nil
    }

    private func enableAppleSpeech() {
        requestingSpeech = true
        AppleSpeech.requestPermission {
            requestingSpeech = false
            if AppleSpeech.access == .ready {
                speech.provider = .appleSpeech
                speech.drain()
                beginCapture()
            }
        }
    }

    private var stepProgress: some View {
        let steps: [RingSetupStep] = [.calendar, .pair, .speech, .record]
        let current = steps.firstIndex(of: step) ?? 0
        return HStack(spacing: 5) {
            ForEach(steps.indices, id: \.self) { index in
                Capsule().fill(IndexStyle.ink.opacity(index <= current ? 0.8 : 0.15))
                    .frame(width: index == current ? 24 : 9, height: 4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setup step \(current + 1) of \(steps.count)")
    }

    private func heading(_ title: String, _ description: String? = nil) -> some View {
        VStack(spacing: 10) {
            Text(title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let description {
                Text(description).font(.body).foregroundStyle(.secondary).frame(maxWidth: 310)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func beginCapture() {
        guard paired else { step = .pair; return }
        guard speech.isConfigured else { return }
        recordAfter = Date().timeIntervalSince1970
        sawHold = activity == .recording
        previousRecordingID = nil
        navigate(to: .record)
    }

    private func resumeCapture() {
        guard step == .record else { return }
        if !paired { step = .pair }
        else if !speech.isConfigured { step = .speech }

    }

    private func finishCapture() {
        nextSteps = true
        step = .finished
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
        }.buttonStyle(CuePrimaryActionStyle()).frame(maxWidth: 330)
    }
}


private struct RecordingPulse: View {
    let reduceMotion: Bool
    @State private var expanded = false

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle().stroke(Color.red, lineWidth: 1.5)
                    .scaleEffect(expanded ? 1 : 0.55)
                    .opacity(expanded ? 0 : 0.75)
                    .onAppear {
                        withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) {
                            expanded = true
                        }
                    }
            }
            Circle().fill(Color.red).frame(width: 8, height: 8)
        }
        .frame(width: 18, height: 18).accessibilityHidden(true)
    }
}

private struct NotePaper: Shape {
    func path(in rect: CGRect) -> Path {
        let r: CGFloat = 18
        let w = rect.width, h = rect.height
        return Path { path in
            path.move(to: CGPoint(x: r, y: 0))
            path.addLine(to: CGPoint(x: w - 24, y: 0))
            path.addLine(to: CGPoint(x: w, y: 24))
            path.addLine(to: CGPoint(x: w, y: h - r))
            path.addQuadCurve(to: CGPoint(x: w - r, y: h), control: CGPoint(x: w, y: h))
            path.addLine(to: CGPoint(x: r, y: h))
            path.addQuadCurve(to: CGPoint(x: 0, y: h - r), control: CGPoint(x: 0, y: h))
            path.addLine(to: CGPoint(x: 0, y: r))
            path.addQuadCurve(to: CGPoint(x: r, y: 0), control: .zero)
            path.closeSubpath()
        }
    }
}
