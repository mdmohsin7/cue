import SwiftUI

struct DeskCloudView: View {
    @ObservedObject var account: DeskAccount
    @ObservedObject var inbox: Inbox
    let recall: Bool
    private struct Draft: Identifiable { let id: String; let text: String; let existing: Bool }
    @State private var draft: Draft?
    @State private var query = ""
    @State private var questionAsked = ""
    @State private var source: RecallSource?
    @State private var showAccount = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(recall ? "Recall" : "Account notes").font(.title2.weight(.semibold))
                Spacer()
                if account.session != nil {
                    if !recall {
                        Button { draft = Draft(id: UUID().uuidString, text: "", existing: false) } label: {
                            Image(systemName: "square.and.pencil")
                        }.help("New note").accessibilityLabel("New note")
                        Button { Task { await account.sync() } } label: { Image(systemName: "arrow.clockwise") }
                            .disabled(account.syncing).help("Sync now").accessibilityLabel("Sync now")
                    }
                    Button { showAccount.toggle() } label: { Image(systemName: "person.crop.circle") }
                        .accessibilityLabel("Account").popover(isPresented: $showAccount) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(account.session?.email ?? "").font(.headline)
                                if let server = account.session?.server, server != DeskSignIn.defaultServer {
                                    Text(server.host ?? "Self-hosted").foregroundStyle(.secondary)
                                }
                                if !account.mirror.pending.isEmpty { Text("Local edits will sync when you sign in again.") }
                                Button("Sign out") { showAccount = false; Task { await account.signOut() } }
                            }.padding()
                        }
                }
            }
            if account.session == nil { DeskSignIn(account: account) }
            else if recall { recallView }
            else {
                if account.notes.isEmpty {
                    Spacer()
                    Text("Your synced notes will appear here.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    List(account.notes) { note in
                        Button { draft = Draft(id: note.id, text: note.text, existing: true) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(note.text).lineLimit(2)
                                Text(Date(timeIntervalSince1970: Double(note.created_at) / 1000), format: .dateTime.month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).padding(.vertical, 5)
                        }.buttonStyle(.plain)
                    }.scrollContentBackground(.hidden)
                }
                if !account.mirror.pending.isEmpty {
                    Text("\(account.mirror.pending.count) pending · Saved on this Mac").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let message = account.message { Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
        }.padding(.horizontal, 24).padding(.top, 40).padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $draft) { value in
            AccountNoteEditor(text: value.text, existing: value.existing) { text, deleted in
                account.save(id: value.id, text: text, deleted: deleted)
            }
        }
        .sheet(item: $source) { value in
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Source note").font(.headline)
                    Spacer()
                    Button("Done") { source = nil }.keyboardShortcut(.cancelAction)
                }
                Text(Date(timeIntervalSince1970: Double(value.created_at) / 1000), format: .dateTime)
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView { Text(value.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }.padding(22).frame(minWidth: 360, minHeight: 210)
        }
        .onChange(of: account.session?.user) { _ in draft = nil; source = nil; query = ""; questionAsked = "" }
    }

    private var recallView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Ask about your notes", text: $query)
                    .onSubmit(ask)
                Button("Ask", action: ask).disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || account.recalling)
            }
            if account.recalling { ProgressView().controlSize(.small).accessibilityLabel("Looking through notes") }
            if let error = account.recallError { Text(error).foregroundStyle(.secondary) }
            if let answer = account.recalled {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if answer.mode == "extractive" { Text("Matching note").font(.subheadline.weight(.semibold)) }
                        Text(answer.answer).textSelection(.enabled)
                        if !answer.sources.isEmpty {
                            Text("Source notes").font(.subheadline.weight(.semibold))
                            ForEach(answer.sources) { item in
                                Button {
                                    if let note = account.mirror.notes[item.id], !note.deleted {
                                        source = RecallSource(id: note.id, text: note.text, created_at: note.created_at)
                                    } else { source = item }
                                } label: {
                                    Label(item.text, systemImage: "note.text").lineLimit(2)
                                }.buttonStyle(.link)
                            }
                        }
                        if answer.mode != "no_match" {
                            HStack {
                                Button("Copy answer") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(answer.answer, forType: .string)
                                }
                                Button("Insert in an app…") {
                                    inbox.previewRecall(query: questionAsked, answer: answer.answer, sources: answer.sources)
                                }.help("Focus a text field in another app, then click Insert in the floating preview.")
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func ask() {
        guard !account.recalling, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        questionAsked = query
        let question = query
        Task { await account.recall(question) }
    }
}

struct DeskSignIn: View {
    @ObservedObject var account: DeskAccount
    static let defaultServer = (Bundle.main.object(forInfoDictionaryKey: "JotringServerURL") as? String)
        .flatMap { try? DeskAccountAPI.server($0) }
    @AppStorage("JotringAccountServer") private var savedServer = ""
    @State private var serverDraft = ""
    @State private var choosingServer = false

    private var server: String { savedServer.isEmpty ? Self.defaultServer?.absoluteString ?? "" : savedServer }
    private var customServer: Bool { !savedServer.isEmpty && (try? DeskAccountAPI.server(savedServer)) != Self.defaultServer }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in to sync your account notes and use Recall. Nearby notes stay separate.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { Task { await account.connectGoogle(url: server) } } label: {
                Text("Continue with Google").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).disabled(server.isEmpty)
            Button(customServer ? "Server · " + (URL(string: server)?.host ?? "Self-hosted") : "Use a self-hosted server") {
                serverDraft = customServer ? server : ""
                choosingServer = true
            }.buttonStyle(.link)
            if account.authenticating { ProgressView().controlSize(.small) }
        }.controlSize(.large).frame(maxWidth: 360, alignment: .leading)
        .disabled(account.authenticating)
        .sheet(isPresented: $choosingServer) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Self-hosted server").font(.headline)
                TextField("Server address", text: $serverDraft, prompt: Text("https://notes.example.com"))
                HStack {
                    if Self.defaultServer != nil && customServer {
                        Button("Use Jotring Cloud") { savedServer = ""; choosingServer = false }
                    }
                    Spacer()
                    Button("Cancel") { choosingServer = false }.keyboardShortcut(.cancelAction)
                    Button("Use server") {
                        guard let origin = try? DeskAccountAPI.server(serverDraft) else { return }
                        savedServer = origin.absoluteString; choosingServer = false
                    }.keyboardShortcut(.defaultAction).disabled((try? DeskAccountAPI.server(serverDraft)) == nil)
                }
            }.padding(22).frame(minWidth: 380)
        }
    }
}

private struct AccountNoteEditor: View {
    @Environment(\.dismiss) var dismiss
    @State var text: String
    let existing: Bool
    let commit: (String, Bool) -> Bool
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "Edit note" : "New note").font(.title3.weight(.semibold))
            TextEditor(text: $text).font(.body)
            HStack {
                if existing { Button("Delete…", role: .destructive) { confirming = true } }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { if commit(text,false) { dismiss() } }
                    .keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(minWidth: 360, minHeight: 250)
        .alert("Delete this note on all synced devices?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { if commit("",true) { dismiss() } }
        }
    }
}
