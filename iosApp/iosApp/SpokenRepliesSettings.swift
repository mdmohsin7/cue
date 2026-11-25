import SwiftUI
import UserNotifications

struct SpokenRepliesSettings: View {
    @ObservedObject private var account = JotringAccount.shared
    @ObservedObject private var audio = HeadphoneReply.shared

    var body: some View {
        Form {
            if let session = account.session, !account.needsSignIn {
                Section {
                    if let route = audio.route, route.portType == .headphones || audio.bluetooth {
                        Toggle(audio.bluetooth ? "Use \(route.portName) as headphones" : "Speak through wired headphones",
                            isOn: Binding(get: { audio.enabled(session.scope) }, set: { audio.setEnabled($0, scope: session.scope) }))
                        if audio.enabled(session.scope) {
                            Button("Test headphones") { audio.test(session.scope) }.disabled(audio.playing)
                        }
                    } else { Text("Connect headphones to hear ring replies.") }
                    if let status = audio.status(session.scope, test: true) {
                        Text(status).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("headphoneTestStatus")
                    }
                    if let status = audio.status(session.scope, test: false) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Last ring reply").font(.caption).foregroundStyle(.secondary)
                            Text(status).font(.footnote)
                        }
                    }
                } header: { Text("Spoken ring replies") } footer: {
                    Text("Enable only your own headphones. Disconnecting them stops playback.")
                }
            } else {
                Section { NavigationLink("Sign in to Jotring") { JotringAccountView() } }
            }
        }.indexFormSurface().navigationTitle("Spoken replies").navigationBarTitleDisplayMode(.inline)
            .onAppear { audio.refreshRoute() }
    }
}

struct AlertSettings: View {
    @State private var status: UNAuthorizationStatus?
    @Environment(\.scenePhase) private var phase
    var body: some View {
        Form {
            Section {
                Button {
                    Task {
                        if status == .denied || status == .authorized || status == .provisional {
                            if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
                        } else {
                            _ = await ChatAlerts.shared.requestPermission()
                            await update()
                            try? await JotringAccount.shared.reloadChat()
                        }
                    }
                } label: {
                    HStack {
                        Text(status == .notDetermined ? "Allow notifications" : "Notification settings")
                        Spacer()
                        if let status { Text(status == .denied ? "Off" : status == .notDetermined ? "" : "On").foregroundStyle(.secondary) }
                    }
                }.disabled(status == nil)
            } footer: { Text("Receive scheduled reminders and replies to questions you ask with your ring.") }
        }.indexFormSurface().navigationTitle("Notifications").navigationBarTitleDisplayMode(.inline)
            .task { await update() }.onChange(of: phase) { state in if state == .active { Task { await update() } } }
    }

    private func update() async { status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
}
