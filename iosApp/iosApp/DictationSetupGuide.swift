import SwiftUI

struct DictationSetupGuide: View {
    let finish: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        Text("Where would you like to dictate?")
                            .font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        Text("Keep the ring paired to this iPhone. Your words can appear wherever you’re typing.")
                            .foregroundStyle(.secondary)
                        VStack(spacing: 10) {
                            NavigationLink(destination: PhoneDictationPractice(finish: finish)) {
                                destination("On this iPhone", symbol: "iphone", detail: "Use the Jotring keyboard")
                            }
                            NavigationLink(destination: MacDictationPractice(finish: finish)) {
                                destination("On my Mac", symbol: "laptopcomputer", detail: "Dictate into a Mac app")
                            }
                        }
                    }
                    .frame(maxWidth: 450).padding(24)
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                }
            }
            .background(IndexStyle.paper.ignoresSafeArea())
            .navigationTitle("Universal dictation").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .navigationViewStyle(.stack).tint(IndexStyle.accent)
    }

    private func destination(_ name: String, symbol: String, detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title2).frame(width: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(18)
        .background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

private struct PhoneDictationPractice: View {
    let finish: () -> Void
    @ObservedObject private var notebook = Notebook.shared
    @Environment(\.indexCaptureActivity) private var activity
    @State private var started = Date()
    @State private var text = ""
    @FocusState private var focused: Bool

    private var inserted: Bool {
        notebook.entries.contains {
            $0.fromRing && $0.created >= started && !$0.text.isEmpty && text.contains($0.text)
        }
    }

    var body: some View {
        Form {
            Section {
                Text("Tap the field, hold the globe key, and select Jotring. Hold the ring, say a sentence, then release.")
                TextField("Your words go here", text: $text)
                    .font(.title3).focused($focused).frame(minHeight: 48)
                    .accessibilityIdentifier("dictation.practice.field")
                if inserted {
                    Label("Dictated into this field", systemImage: "checkmark.circle")
                    Button("Finish setup", action: finish)
                } else if activity != .idle {
                    CaptureIndicator(activity: activity)
                }
            } header: { Text("Try the keyboard") }
            Section {
                DisclosureGroup("Set up the Jotring keyboard") {
                    Text("In iPhone Settings, open General → Keyboard → Keyboards → Add New Keyboard and choose Jotring.")
                    Text("Tap Jotring and enable Allow Full Access so the keyboard can receive your ring’s transcripts. Then return here.")
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open Settings", destination: url)
                    }
                }
            }
        }
        .indexFormSurface().navigationTitle("On this iPhone").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focused = false }
            }
        }
    }
}

private struct MacDictationPractice: View {
    let finish: () -> Void
    @ObservedObject private var mac = PairedMac.shared
    @ObservedObject private var dispatch = VoiceDispatch.shared
    @Environment(\.indexCaptureActivity) private var activity
    @State private var started = Date()

    var body: some View {
        Form {
            if mac.credential == nil {
                Section("Get Jotring on your Mac") {
                    Text("Install and open Jotring for macOS. If you’re building from source, open apple/Jotring.xcodeproj in Xcode, select Jotring and My Mac, then click Run.")
                }
            }
            if mac.credential == nil || mac.reachable != true {
                PairMacSection()
            } else {
                Section {
                    Label(mac.computerName, systemImage: "laptopcomputer")
                } header: { Text("Connected") }
            }
            if mac.credential != nil {
                Section("Try it in a Mac app") {
                    Text("In Jotring on your Mac, turn on Auto-insert text and allow Accessibility in System Settings.")
                    Text("Open a blank note on your Mac. Click where you want to type, hold the ring, and say a sentence. Keep the cursor there while you release.")
                    if let receipt = dispatch.lastMacReceipt, receipt.time >= started.timeIntervalSince1970 {
                        Text(receipt.text).font(.title3).textSelection(.enabled)
                        Text("Your Mac received these words. Did they appear at the cursor?").foregroundStyle(.secondary)
                        Button("Yes, finish setup", action: finish)
                    } else if activity != .idle {
                        CaptureIndicator(activity: activity)
                    }
                }
                DisclosureGroup("Words didn’t appear?") {
                    Text("Keep Jotring open on the Mac. Check Auto-insert text and Accessibility, then click inside an editable field and dictate again. You can also copy the latest received text from Jotring on the Mac.")
                }
            }
        }
        .indexFormSurface().navigationTitle("On my Mac").navigationBarTitleDisplayMode(.inline)
        .onAppear { mac.check() }
    }
}
