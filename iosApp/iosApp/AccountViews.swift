import SwiftUI
import AuthenticationServices
import CryptoKit

struct JotringAccountView: View {
    var continueSetup: (() -> Void)? = nil
    @State private var choosingServer = false
    @State private var serverDraft = ""
    @ObservedObject private var account = JotringAccount.shared
    @State private var address = JotringAccount.hostedOrigin
    @State private var working = false
    @State private var importing = false
    @State private var issue = ""
    @State private var logout = false
    @State private var reauth = false
    @State private var nonce: String?
    @State private var appleOrigin: URL?

    var body: some View {
        Group {
            if let continueSetup { welcome(continueSetup) } else { settings }
        }
        .sheet(isPresented: $choosingServer) {
            NavigationView {
                Form {
                    Section("Self-hosted server") {
                        TextField("https://notes.example.com", text: $serverDraft)
                            .keyboardType(.URL).textInputAutocapitalization(.never).disableAutocorrection(true)
                    }
                    if !JotringAccount.hostedOrigin.isEmpty && address != JotringAccount.hostedOrigin {
                        Button("Use Jotring Cloud") { address = JotringAccount.hostedOrigin; issue = ""; choosingServer = false }
                    }
                }
                .navigationTitle("Server").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosingServer = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use server") {
                            if let origin = try? CloudTransport.origin(serverDraft) { address = origin.absoluteString; issue = ""; choosingServer = false }
                        }.disabled((try? CloudTransport.origin(serverDraft)) == nil)
                    }
                }
            }.navigationViewStyle(.stack)
        }
    }

    private var serverOption: some View {
        Button(address.isEmpty || address == JotringAccount.hostedOrigin ? "Use a self-hosted server" : "Server · " + (URL(string: address)?.host ?? address)) {
            serverDraft = address == JotringAccount.hostedOrigin ? "" : address
            choosingServer = true
        }.font(.footnote).disabled(working)
    }

    private func welcome(_ next: @escaping () -> Void) -> some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "note.text").font(.system(size: 38, weight: .light)).foregroundStyle(IndexStyle.ink)
                    Text(account.session == nil ? "Welcome to Jotring" : "Your notebook")
                        .font(.largeTitle.weight(.semibold)).multilineTextAlignment(.center)
                    if let session = account.session {
                        Text(session.user.email).foregroundStyle(.secondary)
                        if session.syncing {
                            Button("Continue", action: next).buttonStyle(.borderedProminent)
                        } else {
                            Text("Sync note text across your devices and use Recall. Your server can send text to its AI provider. Recordings stay on this phone.")
                                .multilineTextAlignment(.center).foregroundStyle(.secondary)
                            if !Notebook.shared.entries.isEmpty { Toggle("Include existing notes", isOn: $importing) }
                            Button("Enable sync and continue") {
                                run { try await account.enableSync(importing: importing); next() }
                            }.buttonStyle(.borderedProminent).disabled(working)
                            Button("Continue without sync", action: next).disabled(working)
                        }
                    } else {
                        Text("Sign in to sync your notes and ask questions about them with Recall.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        VStack(spacing: 12) { signInChoices }
                            .buttonStyle(.bordered).controlSize(.large)
                        Button("Continue without an account", action: next).disabled(working)
                        serverOption.foregroundStyle(.secondary)
                    }
                    if working { ProgressView() }
                    if !issue.isEmpty { Text(issue).font(.footnote).foregroundStyle(.red) }
                }.frame(maxWidth: 360).padding(28)
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
        }.background(IndexStyle.paper.ignoresSafeArea()).tint(IndexStyle.accent)
    }

    @ViewBuilder private var signInChoices: some View {
        if Bundle.main.object(forInfoDictionaryKey: "JotringAppleSignIn") as? String == "YES",
           let origin = try? CloudTransport.origin(address), origin.absoluteString == JotringAccount.hostedOrigin {
            SignInWithAppleButton(.continue) { request in
                do {
                    let value = try LoginProof.random()
                    nonce = value; appleOrigin = origin; issue = ""
                    request.requestedScopes = [.fullName, .email]
                    request.nonce = SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
                } catch { nonce = nil; issue = error.localizedDescription }
            } onCompletion: { result in
                guard let value = nonce, let server = appleOrigin else { return }
                nonce = nil; appleOrigin = nil
                run {
                    let auth = try result.get()
                    guard let credential = auth.credential as? ASAuthorizationAppleIDCredential,
                          let data = credential.identityToken, let token = String(data: data, encoding: .utf8) else {
                        throw CloudIssue.server("Apple did not return an identity token.")
                    }
                    var proof: [String:Any] = ["token":token, "nonce":value]
                    if let name = credential.fullName {
                        proof["user"] = ["name":["firstName":name.givenName ?? "", "lastName":name.familyName ?? ""]]
                    }
                    try await account.socialLogin(origin: server, path: "api/auth/sign-in/social",
                        body: JSONSerialization.data(withJSONObject: ["provider":"apple", "idToken":proof]))
                    reauth = false; await account.refresh()
                }
            }.frame(height: 44).disabled(working)
        }
        Button("Continue with Google") {
            run {
                let origin = try CloudTransport.origin(address)
                guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow }) else {
                    throw CloudIssue.server("Open Jotring to sign in.")
                }
                let body = try await BrowserLogin(window: window).google(origin: origin)
                try await account.socialLogin(origin: origin, path: "v1/login/exchange", body: body)
                reauth = false; await account.refresh()
            }
        }.disabled(working || address.isEmpty)
        if reauth { Button("Cancel") { reauth = false; issue = "" }.disabled(working) }
    }

    private var settings: some View {
        Form {
            if let session = account.session, !reauth {
                Section("Account") {
                    Text(session.user.email)
                    if session.origin.absoluteString != JotringAccount.hostedOrigin { Text(session.origin.host ?? "Self-hosted").font(.footnote).foregroundStyle(.secondary) }
                }
                if session.syncing {
                    Section("Notebook sync") {
                        Text(account.syncing ? "Syncing…" : account.syncStatus.isEmpty ? "Sync enabled" : account.syncStatus)
                        Button("Sync now") { run { try await account.synchronize() } }
                            .disabled(working || account.syncing)
                        NavigationLink("Ask Jotring") { RecallView() }
                    }
                } else {
                    Section {
                        Toggle("Import existing notes", isOn: $importing)
                        Button("Enable notebook sync") { run { try await account.enableSync(importing: importing) } }
                            .disabled(working)
                    } header: { Text("Notebook sync") } footer: {
                        Text("This server stores note text and may send it to its configured AI provider for search and answers. Import copies existing notes when creating this phone’s account notebook. Audio stays on this phone.")
                    }
                }
                Section {
                    Button("Sign in again") { address = session.origin.absoluteString; issue = ""; reauth = true }
                    Button("Sign out", role: .destructive) { logout = true }
                }
            } else {
                Section { signInChoices }
                if !reauth { Section { serverOption } }
            }
            if working { ProgressView() }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
        }
        .indexFormSurface().navigationTitle("Jotring account")
        .confirmationDialog("Sign out on this phone?", isPresented: $logout, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { run { try await account.signOut(); issue = account.syncStatus } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This phone will return to its local notebook. You can reopen the account notebook by signing in and enabling sync.") }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        working = true; issue = ""
        Task { @MainActor in
            defer { working = false }
            do { try await action() }
            catch let error as ASAuthorizationError where error.code == .canceled {}
            catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {}
            catch { issue = error.localizedDescription }
        }
    }
}

struct RecallView: View {
    @ObservedObject private var account = JotringAccount.shared
    @State private var question = ""
    @State private var working = false
    @State private var issue = ""
    @FocusState private var focused: Bool
    var body: some View {
        Form {
            if account.session?.syncing != true {
                Section {
                    NavigationLink("Set up Jotring account") { JotringAccountView() }
                } footer: { Text("Sign in and enable notebook sync to find answers in your saved notes.") }
            } else {
                Section {
                    TextField("Ask about your notes", text: $question).focused($focused).submitLabel(.search).onSubmit(ask)
                    Button(working ? "Searching…" : "Ask Jotring", action: ask)
                        .disabled(working || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let message = account.ringNotice { Text(message).foregroundStyle(.secondary) }
                if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
                if let display = account.lastAnswer {
                    Section {
                        Text(display.result.answer).textSelection(.enabled)
                        Button("Copy answer") { UIPasteboard.general.string = display.result.answer }
                    } header: { Text(display.question).textCase(nil) }
                    if !display.result.sources.isEmpty {
                        Section("Source notes") {
                            ForEach(display.result.sources) { source in
                                NavigationLink {
                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 14) {
                                            Text(Date(timeIntervalSince1970: Double(source.created_at) / 1000).formatted())
                                                .font(.footnote).foregroundStyle(.secondary)
                                            Text(Notebook.shared.entries.first { $0.id == source.id }?.text ?? source.text)
                                                .textSelection(.enabled)
                                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                                    }.navigationTitle("Source note")
                                } label: { Text(source.text).lineLimit(3) }
                            }
                        }
                    }
                }
            }
        }.indexFormSurface().navigationTitle("Ask Jotring")
    }

    private func ask() {
        guard !working, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        focused = false; working = true; issue = ""
        Task { @MainActor in
            defer { working = false }
            do { _ = try await account.ask(question) } catch { issue = error.localizedDescription }
        }
    }
}
