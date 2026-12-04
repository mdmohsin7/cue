import SwiftUI
import AuthenticationServices
import CryptoKit

struct JotringAccountView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var providerHeight: CGFloat = 52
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
            if continueSetup != nil || account.session == nil {
                welcome.navigationTitle("").navigationBarTitleDisplayMode(.inline)
            } else {
                settings
            }
        }
        .sheet(isPresented: $choosingServer) {
            NavigationView {
                Form {
                    Section("Self-hosted server") {
                        TextField("https://notes.example.com", text: $serverDraft)
                            .keyboardType(.URL).textInputAutocapitalization(.never).disableAutocorrection(true)
                    }
                    if !JotringAccount.hostedOrigin.isEmpty && address != JotringAccount.hostedOrigin {
                        Button("Use Cue Cloud") { address = JotringAccount.hostedOrigin; issue = ""; choosingServer = false }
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
        let custom = !address.isEmpty && address != JotringAccount.hostedOrigin
        return Button {
            serverDraft = custom ? address : ""
            choosingServer = true
        } label: {
            Label(custom ? (URL(string: address)?.host ?? "Server") : "Server", systemImage: "server.rack")
                .font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(IndexStyle.surface, in: Capsule())
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain).disabled(working)
        .accessibilityLabel("Choose server")
        .accessibilityValue(custom ? address : "Cue Cloud")
    }

    private var welcome: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Image("CueIcon").resizable().frame(width: 30, height: 30)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .accessibilityHidden(true)
                        Text("Cue").font(.title3.weight(.bold))
                        Spacer(minLength: 12)
                        serverOption
                    }
                    Spacer(minLength: 24)
                    Image("IndexSketch").resizable().scaledToFit()
                        .frame(height: min(202, viewport.size.height * 0.23))
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                    Spacer(minLength: 32)
                    if let session = account.session {
                        ProgressView().frame(maxWidth: .infinity)
                            .task(id: session.user.email) { continueSetup?() }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Sign in to Cue")
                                .font(.largeTitle.weight(.bold)).tracking(-1)
                                .accessibilityAddTraits(.isHeader)
                            Text("Keep your notes, lists, and reminders in sync across devices.")
                                .font(.body).foregroundStyle(IndexStyle.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        VStack(spacing: 10) { signInChoices }
                            .padding(.top, 24)
                        accountFeedback
                        if let next = continueSetup {
                            Button(action: next) {
                                Text("Continue without an account")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).foregroundStyle(IndexStyle.muted)
                            .padding(.top, 6).disabled(working)
                        }
                    }
                }
                .padding(.horizontal, 26).padding(.top, 12).padding(.bottom, 16)
                .frame(maxWidth: 460, minHeight: viewport.size.height)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(IndexStyle.ink)
        .background(IndexStyle.paper.ignoresSafeArea()).tint(IndexStyle.accent)
    }

    @ViewBuilder private var accountFeedback: some View {
        if working {
            ProgressView("Signing in…").font(.footnote)
                .frame(maxWidth: .infinity).padding(.top, 12)
        }
        if !issue.isEmpty {
            Text(issue).font(.footnote).foregroundStyle(.red).padding(.top, 10)
        }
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
                        throw CloudIssue.server("Apple sign-in didn’t finish. Try again.")
                    }
                    var proof: [String:Any] = ["token":token, "nonce":value]
                    if let name = credential.fullName {
                        proof["user"] = ["name":["firstName":name.givenName ?? "", "lastName":name.familyName ?? ""]]
                    }
                    try await account.socialLogin(origin: server, path: "api/auth/sign-in/social",
                        body: JSONSerialization.data(withJSONObject: ["provider":"apple", "idToken":proof]))
                    await account.refresh()
                }
            }.signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
                .id(colorScheme)
                .frame(maxWidth: .infinity).frame(height: providerHeight)
                .clipShape(Capsule()).disabled(working)
        }
        Button {
            run {
                let origin = try CloudTransport.origin(loginAddress)
                guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow }) else {
                    throw CloudIssue.server("Open Cue to sign in.")
                }
                let body = try await BrowserLogin(window: window).google(origin: origin)
                try await account.socialLogin(origin: origin, path: "v1/login/exchange", body: body)
                await account.refresh()
            }
        } label: {
            HStack(spacing: 10) {
                Image("GoogleMark").renderingMode(.original).resizable().scaledToFit()
                    .frame(width: 20, height: 20).accessibilityHidden(true)
                Text("Continue with Google").font(.title3.weight(.medium))
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: providerHeight)
            .foregroundStyle(IndexStyle.ink)
            .background(IndexStyle.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(IndexStyle.rule, lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).disabled(working || loginAddress.isEmpty)
        .opacity(working || loginAddress.isEmpty ? 0.55 : 1)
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
                        VStack(spacing: 10) { signInChoices }
                            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    } header: { Text("Session expired") } footer: {
                        Text("Sign in with the same account to resume sync.")
                    }
                } else if !account.syncStatus.isEmpty && account.syncStatus != "Up to date" {
                    Section { Text(account.syncStatus).foregroundStyle(.secondary) }
                }
                Section { Button("Sign out", role: .destructive) { logout = true } }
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

struct CuePrimaryActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(IndexStyle.surface)
            .background(IndexStyle.ink, in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.45)
    }
}

struct CueAccountPrompt<Action: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder var action: () -> Action

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: symbol).font(.title2.weight(.medium))
                .foregroundStyle(IndexStyle.ink).accessibilityHidden(true)
            Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                .padding(.top, 18)
            Text(detail).font(.body).foregroundStyle(IndexStyle.muted)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            action().buttonStyle(CuePrimaryActionStyle()).padding(.top, 22)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}
