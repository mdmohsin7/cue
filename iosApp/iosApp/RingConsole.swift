import MediaPlayer
import SwiftUI
import ComposeApp
import UserNotifications

private struct IndexCaptureActivityKey: EnvironmentKey {
    static let defaultValue: IndexCaptureActivity = .idle
}
extension EnvironmentValues {
    var indexCaptureActivity: IndexCaptureActivity {
        get { self[IndexCaptureActivityKey.self] }
        set { self[IndexCaptureActivityKey.self] = newValue }
    }
}

struct CaptureIndicator: View {
    let activity: IndexCaptureActivity
    @ObservedObject private var hold = RingHold.shared
    private var label: String { activity == .recording ? hold.dictationTarget?.label ?? activity.label : activity.label }
    var body: some View {
        HStack(spacing: 8) {
            if activity == .transcribing {
                ProgressView().controlSize(.small).tint(IndexStyle.accent)
            } else if activity == .receiving {
                Image(systemName: "waveform").foregroundStyle(.secondary)
            } else {
                Circle().fill(IndexStyle.accent).frame(width: 9, height: 9)
            }
            Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(IndexStyle.ink)
        }.accessibilityElement(children: .ignore).accessibilityLabel(label)
    }
}

extension View {
    @ViewBuilder func indexFormSurface() -> some View {
        if #available(iOS 16, *) {
            self.scrollContentBackground(.hidden).background(IndexStyle.paper)
        } else { self }
    }
}

private struct RingPortrait: View {
    let paired: Bool
    var body: some View {
        VStack(spacing: 10) {
            Text("Index 01").font(.largeTitle.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
            Image("IndexSketch").renderingMode(.original).resizable().scaledToFit()
                .frame(height: 138).shadow(color: .black.opacity(0.10), radius: 6, y: 5)
                .accessibilityHidden(true)
            HStack(spacing: 7) {
                Circle().fill(paired ? IndexStyle.connected : .secondary).frame(width: 6, height: 6)
                Text(paired ? "Paired with this iPhone" : "Not paired")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

private extension View {
    func ringGroup() -> some View {
        padding(16).background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
    }
}

struct NearbyRingRow: Identifiable, Equatable {
    let id: String
    let name: String
}

struct RingReadout {
    var id: String?
    var name: String?
    var firmware: String?
    var serial: String?
    var battery: String?
    var scanning = false
    var nearby: [NearbyRingRow] = []
}

private struct RingGesturePicker: View {
    @ObservedObject private var account = JotringAccount.shared
    @State private var configured = false
    @State private var selected = "Off"
    @State private var busy = true
    @State private var issue: String?

    var body: some View {
        Form {
            Section {
                choice("Off")
                if account.session != nil { choice("Ask Cue") }
                else { NavigationLink("Set up Cue chat") { JotringAccountView() } }
                if configured { choice("Webhook") }
            } header: { Text("Click, then hold") } footer: {
                Text("Ask Cue can chat, add list items, and set reminders.")
            }.listRowBackground(IndexStyle.surface)
            Section {
                NavigationLink(configured ? "Webhook settings" : "Set up webhook") { AgentSettings() }
            }.listRowBackground(IndexStyle.surface)
            if let issue { Text(issue).foregroundStyle(.red) }
        }
        .indexFormSurface().tint(IndexStyle.accent)
        .navigationTitle("Ring shortcut").navigationBarTitleDisplayMode(.inline)
        .task {
            defer { busy = false }
            do {
                let service = IndexAgent()
                configured = !(try await service.title()).isEmpty
                selected = try await service.gestureTitle()
            } catch { issue = "Couldn’t load the shortcut." }
        }
    }

    private func choice(_ name: String) -> some View {
        Button {
            busy = true
            Task { @MainActor in
                defer { busy = false }
                do {
                    let service = IndexAgent()
                    if name == "Ask Cue", let account = account.session {
                        try await service.setAskGesture(scope: account.generation)
                        _ = await ChatAlerts.shared.requestPermission()
                    } else if name == "Webhook" { try await service.setWebhookGesture(enabled: true) }
                    else {
                        try await service.setAskGesture(scope: nil)
                        try await service.setWebhookGesture(enabled: false)
                    }
                    selected = try await service.gestureTitle(); issue = nil
                } catch { issue = "Couldn’t save the shortcut." }
            }
        } label: { HStack { Text(name); Spacer(); if selected == name { Image(systemName: "checkmark") } } }
        .disabled(busy).accessibilityAddTraits(selected == name ? .isSelected : [])
    }

}

struct RingConsole: View {
    let reading: RingReadout
    let searching: Bool
    let pairing: Bool
    let measuring: Bool
    let signal: String?
    let checkedAt: Date?
    let message: String?
    let scan: () -> Void
    let pair: (String) -> Void
    let check: () -> Void
    let repairing: Bool
    let repair: () -> Void
    let forget: () -> Void
    @State private var gestureTitle = "…"
    @AppStorage("ring.appleMusic") private var appleMusic = false
    @AppStorage("ring.macFirst") private var macFirst = false
    @State private var musicDenied = false
    @AppStorage("mac.ringControls") private var macRingControls = false
    @ObservedObject private var mac = PairedMac.shared
    let update: RingFirmwareReading?
    let firmwareAction: (Bool) -> Void
    @State private var confirmingUpdate = false
    @State private var confirmingForget = false

    private var firmwareDetail: String {
        if let message = update?.message, !message.isEmpty { return message }
        return "Firmware updates are optional. Your current firmware supports notes and dictation."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                RingPortrait(paired: reading.id != nil)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Gestures").font(.title3.weight(.semibold)).padding(.bottom, 12)
                    gestureRow("Hold to speak", "Dictate at the cursor or save a note", "mic")
                    Divider()
                    NavigationLink(destination: RingGesturePicker()) {
                        HStack {
                            gestureRow("Click, then hold", gestureTitle, "paperplane")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(IndexStyle.muted)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Divider()
                    Toggle(isOn: Binding(get: { appleMusic }, set: { enabled in
                        guard enabled else { appleMusic = false; mac.watchRingState(); return }
                        MPMediaLibrary.requestAuthorization { status in
                            DispatchQueue.main.async {
                                appleMusic = status == .authorized
                                musicDenied = !appleMusic
                                mac.watchRingState()
                            }
                        }
                    })) {
                        gestureRow("Apple Music controls", "Tap to play or pause. Double-tap to skip when the Mac is idle.", "music.note")
                    }
                    .tint(IndexStyle.toggleOn)
                    .alert("Allow access to Apple Music", isPresented: $musicDenied) {
                        Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Allow Media & Apple Music access for Cue to control playback with your ring.")
                    }
                    if mac.credential != nil {
                        Divider()
                        Toggle(isOn: $macRingControls) {
                            gestureRow("Mac ring controls", "Double-tap to open, tap for next, double-tap to run", "desktopcomputer")
                        }
                        .tint(IndexStyle.toggleOn)
                        .onChange(of: macRingControls) { _ in mac.watchRingState(); mac.check() }
                        if macRingControls && appleMusic {
                            Toggle("Prefer Mac for double-click", isOn: $macFirst).tint(IndexStyle.toggleOn)
                        }
                        if macRingControls && !mac.clickStatus.isEmpty {
                            Text(mac.clickStatus).font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        Divider()
                        NavigationLink(destination: MacConnectionView()) {
                            gestureRow("Pair a Mac for ring controls", nil, "desktopcomputer")
                        }.buttonStyle(.plain)
                    }
                }
                .ringGroup()
                .task { gestureTitle = (try? await IndexAgent().gestureTitle()) ?? "Unavailable" }
                if reading.id != nil {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Device").font(.title3.weight(.semibold)).padding(.bottom, 12)
                        detail("Bluetooth name", reading.name ?? "Index 01")
                        if let firmware = reading.firmware { detail("Firmware", firmware) }
                        Button(update?.canInstall == true ? "Install firmware update" : "Check for firmware update") {
                            if update?.canInstall == true { confirmingUpdate = true } else { firmwareAction(false) }
                        }
                        .frame(minHeight: 44).disabled(update?.busy == true)
                        .alert("Install optional firmware update?", isPresented: $confirmingUpdate) {
                            Button("Keep current firmware", role: .cancel) {}
                            Button("Install") { firmwareAction(true) }
                        } message: {
                            Text((update?.message ?? "") + " This updater can’t restore an older version. Keep the ring near your iPhone during installation.")
                        }
                        Text(firmwareDetail)
                            .font(.footnote).foregroundStyle(.secondary).padding(.bottom, 8)
                        if let serial = reading.serial { detail("Serial number", serial) }
                        detail("Battery estimate", reading.battery ?? "No estimate yet")
                        if reading.firmware == nil && reading.serial == nil {
                            detail("Pairing ID", reading.id ?? "")
                            Text("Firmware and serial appear after the ring syncs.").font(.footnote)
                                .foregroundStyle(IndexStyle.muted).padding(.top, 8)
                        }
                    }.ringGroup()
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Connection").font(.title3.weight(.semibold)).padding(.bottom, 12)
                        Button(action: check) {
                            HStack(spacing: 12) {
                                Label("Bluetooth signal", systemImage: "antenna.radiowaves.left.and.right")
                                Spacer()
                                if measuring { ProgressView().controlSize(.small) }
                                else { Text(signal ?? "Check").foregroundStyle(IndexStyle.accent) }
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(measuring || repairing)
                            .accessibilityHint("Measures signal strength from this iPhone to the ring.")
                        if let checkedAt, !measuring {
                            Text(signal == nil ? "No response. Wake the ring and check again." :
                                  "Checked at " + checkedAt.formatted(date: .omitted, time: .shortened))
                                .font(.footnote).foregroundStyle(IndexStyle.muted).padding(.bottom, 10)
                        }
                        Divider()
                        Button(action: repair) {
                            HStack(spacing: 12) {
                                Label("Restart recording sync", systemImage: "arrow.clockwise")
                                Spacer()
                                if repairing { ProgressView().controlSize(.small) }
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(repairing || measuring)
                        Text("Use this if new recordings stop appearing.")
                            .font(.footnote).foregroundStyle(IndexStyle.muted)
                    }.ringGroup()
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Pair a ring").font(.title3.weight(.semibold))
                        Text("Press the ring button to wake it.")
                            .font(.body).foregroundStyle(IndexStyle.muted)
                        RingPairingActions(reading: reading, searching: searching, pairing: pairing, scan: scan, pair: pair)

                    }.ringGroup()
                }
                if let message { Text(message).font(.callout).accessibilityAddTraits(.isStaticText) }
                if reading.id != nil {
                    Button(role: .destructive) { confirmingForget = true } label: {
                        Text("Forget this ring")
                            .font(.body)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(repairing || measuring)
                    .confirmationDialog("Forget this ring in Cue?", isPresented: $confirmingForget, titleVisibility: .visible) {
                        Button("Forget ring", role: .destructive, action: forget)
                        Button("Cancel", role: .cancel) {}
                    } message: { Text("Your saved notes and recordings stay on this iPhone.") }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 32)
        }
        .foregroundStyle(IndexStyle.ink).background(IndexStyle.paper.ignoresSafeArea())

    }

    private func gestureRow(_ title: String, _ value: String?, _ icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                if let value { Text(value).font(.subheadline).foregroundStyle(IndexStyle.muted) }
            }
        }.padding(.vertical, 12).frame(minHeight: 52)
    }

    private func detail(_ title: String, _ value: String) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title).font(.subheadline).foregroundStyle(IndexStyle.muted)
                Spacer(minLength: 4)
                Text(value).font(.subheadline)
                    .multilineTextAlignment(.trailing).textSelection(.enabled)
            }.padding(.vertical, 11)
            Rectangle().fill(IndexStyle.rule).frame(height: 1)
        }
    }
}

struct RingPairingActions: View {
    let reading: RingReadout
    let searching: Bool
    let pairing: Bool
    let scan: () -> Void
    let pair: (String) -> Void
    var alignment: HorizontalAlignment = .leading
    @State private var candidate: NearbyRingRow?

    var body: some View {
        VStack(alignment: alignment, spacing: 12) {
            action(reading.scanning ? "Stop scanning" : "Scan for ring", icon: "dot.radiowaves.left.and.right", run: scan)
                .disabled(pairing)
            ForEach(reading.nearby) { ring in
                Button { candidate = ring } label: {
                    HStack { Text(ring.name); Spacer(); Text("Pair").foregroundStyle(IndexStyle.accent) }
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(pairing)
            }
            if pairing { ProgressView("Pairing…") }
            else if reading.scanning { ProgressView("Looking for rings…") }
            else if searching && reading.nearby.isEmpty { Text("No rings found. Check Bluetooth access and scan again.").font(.footnote) }
        }
        .alert(item: $candidate) { ring in
            Alert(title: Text("Pair " + ring.name + "?"),
                  message: Text("Pairing erases unsynced recordings. Sync them with the current phone first."),
                  primaryButton: .default(Text("Pair ring")) { pair(ring.id) }, secondaryButton: .cancel())
        }
    }

    private func action(_ title: String, icon: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: icon)
        }.buttonStyle(CuePrimaryActionStyle())
    }
}
