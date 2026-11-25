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
    @State private var issue = ""
    @State private var logout = false
    private var loginAddress: String { account.session?.origin.absoluteString ?? address }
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
                        ProgressView().task { next() }
                    } else {
                        Text("Sign in to see your notes on all your devices. Recordings stay on this iPhone.")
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
           let origin = try? CloudTransport.origin(loginAddress), origin.absoluteString == JotringAccount.hostedOrigin {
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
                    await account.refresh()
                }
            }.frame(height: 44).disabled(working)
        }
        Button("Continue with Google") {
            run {
                let origin = try CloudTransport.origin(loginAddress)
                guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow }) else {
                    throw CloudIssue.server("Open Jotring to sign in.")
                }
                let body = try await BrowserLogin(window: window).google(origin: origin)
                try await account.socialLogin(origin: origin, path: "v1/login/exchange", body: body)
                await account.refresh()
            }
        }.disabled(working || loginAddress.isEmpty)
    }

    private var settings: some View {
        Form {
            if let session = account.session {
                Section {
                    Text(session.user.email).textSelection(.enabled)
                    if session.origin.absoluteString != JotringAccount.hostedOrigin {
                        Text(session.origin.host ?? "Self-hosted").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if account.needsSignIn {
                    Section {
                        signInChoices
                    } header: { Text("Session expired") } footer: {
                        Text("Use the same account to resume syncing your notes.")
                    }
                } else if !account.syncStatus.isEmpty && account.syncStatus != "Up to date" {
                    Section { Text(account.syncStatus).foregroundStyle(.secondary) }
                }
                if !account.needsSignIn {
                    Section {
                        NavigationLink("AI connections") {
                            ScrollView { NotebookConnections(origin: session.origin, request: account.connections).padding() }
                                .navigationTitle("Account").navigationBarTitleDisplayMode(.inline)
                        }
                    }
                }
                Section { Button("Sign out", role: .destructive) { logout = true } }
            } else {
                Section { signInChoices }
                Section { serverOption }
            }
            if working { ProgressView() }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
        }
        .indexFormSurface().navigationTitle("Account")
        .confirmationDialog("Sign out on this phone?", isPresented: $logout, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { run { try await account.signOut(); issue = account.syncStatus } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your synced notes will be available when you sign in again.") }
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
