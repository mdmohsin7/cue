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
                        Text("Keep the ring paired to this iPhone.")
                            .foregroundStyle(.secondary)
                        VStack(spacing: 10) {
                            NavigationLink(destination: PhoneDictationPractice(finish: finish)) {
                                destination("On this iPhone", symbol: "iphone", detail: "Use the Cue keyboard")
                            }
                            NavigationLink(destination: MacDictationPractice(finish: finish)) {
                                destination("On my Mac", symbol: "laptopcomputer", detail: nil)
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

    private func destination(_ name: String, symbol: String, detail: String?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title2).frame(width: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline)
                if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(18)
        .background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

struct PhoneDictationPractice: View {
    let finish: () -> Void
    @ObservedObject private var notebook = Notebook.shared
    @Environment(\.indexCaptureActivity) private var activity
    @State private var started = Date()
    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var showKeyboardSetup = !UserDefaults.standard.bool(forKey: "dictation.practice.keyboardWorked")

    private var inserted: Bool {
        notebook.entries.contains {
            $0.fromRing && $0.created >= started && !$0.text.isEmpty && text.contains($0.text)
        }
    }

    var body: some View {
        Form {
            Section {
                DisclosureGroup("Set up or switch keyboards", isExpanded: $showKeyboardSetup) {
                    Text("Settings → General → Keyboard → Keyboards → Add New Keyboard → Cue.")
                    Text("Turn on “Allow Full Access” to receive ring dictation.")
                    Text("In a text field, hold the globe key and choose Cue.")
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open Settings", destination: url)
                    }
                }
            }
            Section {
                if !inserted { Text("Tap the field and hold the ring to speak.") }
                TextField("Your words go here", text: $text)
                    .font(.title3).focused($focused).frame(minHeight: 48)
                    .accessibilityIdentifier("dictation.practice.field")
                if inserted {
                    Label("Dictated into this field", systemImage: "checkmark.circle")
                    Button("Finish setup", action: finish)
                        .onAppear { UserDefaults.standard.set(true, forKey: "dictation.practice.keyboardWorked"); showKeyboardSetup = false }
                } else if activity != .idle {
                    CaptureIndicator(activity: activity)
                }
            } header: { Text("Try the keyboard") }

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
        Group {
            if mac.credential == nil {
                MacConnectionView()
            } else {
                practiceForm
            }
        }
        .navigationTitle("On my Mac").navigationBarTitleDisplayMode(.inline)
        .onAppear { mac.check() }
    }

    private var practiceForm: some View {
        Form {
            Section {
                NavigationLink(destination: MacConnectionView()) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(mac.computerName, systemImage: "laptopcomputer")
                        Text(mac.statusLabel).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Try it in a Mac app") {
                Text("Click in a Mac text field, then hold the ring and speak.")
                if let receipt = dispatch.lastMacReceipt, receipt.time >= started.timeIntervalSince1970 {
                    Text(receipt.text).font(.title3).textSelection(.enabled)
                    if receipt.inserted == false {
                        Text("Copy your text from Cue → Recent dictations in the Mac menu bar.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(receipt.inserted == true ? "Inserted on your Mac." : "Did the text appear on your Mac?")
                            .foregroundStyle(.secondary)
                        Button(receipt.inserted == true ? "Finish setup" : "Yes, finish setup", action: finish)
                    }
                } else if activity != .idle {
                    CaptureIndicator(activity: activity)
                }
            }
            DisclosureGroup("Words didn’t appear?") {
                Text("Turn on Auto-insert text in Cue’s Mac menu bar. Allow Cue in System Settings → Privacy & Security → Accessibility.")
            }
        }
        .indexFormSurface()
    }
}
