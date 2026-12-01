import SwiftUI
import UserNotifications

private struct HeadphoneReplySection: View {
    @ObservedObject private var account = JotringAccount.shared
    @ObservedObject private var audio = HeadphoneReply.shared
    @State private var testedRoute: String?

    var body: some View {
        Group {
            if let session = account.session, !account.needsSignIn {
                Section {
                    if let route = audio.route, route.portType == .headphones || audio.bluetooth {
                        Toggle(audio.bluetooth ? "Use \(route.portName) as headphones" : "Speak through wired headphones",
                            isOn: Binding(get: { audio.enabled(session.scope) }, set: { audio.setEnabled($0, scope: session.scope) }))
                            .tint(IndexStyle.toggleOn)
                        if audio.enabled(session.scope) {
                            Button("Test headphones") { testedRoute = route.uid; audio.test(session.scope) }.disabled(audio.playing)
                        }
                        if audio.enabled(session.scope), testedRoute == route.uid,
                           let status = audio.status(session.scope, test: true) {
                            Text(status).font(.footnote).foregroundStyle(.secondary)
                                .accessibilityIdentifier("headphoneTestStatus")
                        } else if let issue = audio.currentIssue(scope: session.scope, route: route.uid) {
                            Text(issue).font(.footnote).foregroundStyle(.secondary)
                        }
                    } else { Text("Connect headphones to hear ring replies.") }
                } header: { Text("Spoken replies") } footer: {
                    Text("Replies stop when you disconnect.")
                }
            } else {
                Section { NavigationLink("Sign in to use spoken replies") { JotringAccountView() } }
            }
        }
            .onAppear { audio.refreshRoute() }
            .onChange(of: audio.route?.uid) { _ in testedRoute = nil }
    }
}

struct AlertSettings: View {
    var includeReplies = false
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
            } header: { Text("Notifications") } footer: { Text("Reminders and ring replies.") }
            if includeReplies { HeadphoneReplySection() }
        }.indexFormSurface().navigationTitle(includeReplies ? "Replies & notifications" : "Notifications").navigationBarTitleDisplayMode(.inline)
            .task { await update() }.onChange(of: phase) { state in if state == .active { Task { await update() } } }
    }

    private func update() async { status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
}
