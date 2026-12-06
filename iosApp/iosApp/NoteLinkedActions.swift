import EventKit
import SwiftUI

struct NoteLinkedActions<Content: View>: View {
    let noteID: String
    let scope: String?
    let pendingSync: Bool
    @ViewBuilder let content: () -> Content
    @ObservedObject private var account = JotringAccount.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
            if let session = account.session, !account.needsSignIn, scope == session.scope {
                ActionRows(noteID: noteID, pendingSync: pendingSync)
                    .id(session.generation + "/" + noteID)
            }
        }
    }
}

private struct ActionRows: View {
    let noteID: String
    let pendingSync: Bool
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var account = JotringAccount.shared
    @State private var results: NoteActions?
    @State private var answer = ""
    @State private var issue: String?
    @State private var refresh = UUID()
    @State private var updating: String?
    @State private var selectedSource: RecallSource?
    @State private var editing: ChatItem?

    @State private var selectedTime = Date().addingTimeInterval(3600)

    private struct Watch: Equatable {
        let active: Bool
        let pendingSync: Bool
        let refresh: UUID
    }

    var body: some View {
        let watch = Watch(active: phase == .active, pendingSync: pendingSync, refresh: refresh)
        VStack(alignment: .leading, spacing: 4) {
            if let results {
                if let sources = results.sources, !sources.isEmpty {
                    Text("Sources").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    ForEach(sources) { source in
                        Button { selectedSource = source } label: {
                            Label(source.text, systemImage: "doc.text").lineLimit(2)
                                .frame(minHeight: 44).multilineTextAlignment(.leading)
                        }
                    }
                }
                if let event = results.calendar {
                    Label(event.title, systemImage: "calendar").font(.subheadline.weight(.medium))
                    Text(event.displayDate).font(.footnote).foregroundStyle(.secondary)
                    if event.saved {
                        Text("Added to Calendar").font(.footnote).foregroundStyle(.secondary)
                    } else if event.device == CaptureCalendar.device {
                        CalendarPermissionControl(addEvent: {
                            guard let session = account.session, updating == nil else { return }
                            updating = noteID
                            Task { @MainActor in
                                defer { updating = nil }
                                do { try await account.saveCalendar(event, note: noteID, account: session); refresh = UUID() }
                                catch { issue = error.localizedDescription }
                            }
                        }).disabled(updating != nil)
                    } else { Text("Waiting for the recording phone").font(.footnote) }
                }
                if let draft = results.clarification {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(draft.question).font(.subheadline.weight(.medium))
                        Text(draft.title).font(.footnote).foregroundStyle(.secondary)
                        DatePicker("Remind me", selection: $selectedTime, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                        Button("Set reminder") { update(draft.title, due: Int64(selectedTime.timeIntervalSince1970 * 1000)) }
                            .disabled(updating != nil || selectedTime <= Date.now)
                    }.onAppear { selectedTime = max(Date().addingTimeInterval(3600), Date(timeIntervalSince1970: Double(draft.suggested_due ?? 0) / 1000)) }
                }
                ForEach(results.items) { item in row(item) }
                if results.state == .pending {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking for actions…").font(.footnote).foregroundStyle(.secondary)
                    }.padding(.vertical, 8)
                } else if let question = results.question {
                    Text(question).font(.subheadline.weight(.medium))
                    HStack {
                        TextField("Your answer", text: $answer)
                        Button("Submit") { retry(answer, questionID: results.question_id) }
                            .disabled(updating != nil || answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || answer.utf8.count > 2000)
                    }
                } else if results.state == .failed {
                    HStack {
                        Text(results.problem ?? "Couldn’t finish checking this note.").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Button("Retry") { retry() }.font(.subheadline).disabled(updating != nil)
                    }
                }
            }
            if let issue {
                HStack {
                    Text(issue).font(.footnote).foregroundStyle(.secondary)
                    if results?.state != .failed {
                        Button("Refresh") { refresh = UUID() }.font(.subheadline)
                    }
                }
            }
        }
        .padding(.top, visible ? 12 : 0)
        .sheet(item: $editing, onDismiss: { refresh = UUID() }) { item in
            NewCollectionItem(reminder: item.isReminder, initialList: item.list, names: account.chat.listNames, existing: item) { _ in
                editing = nil
                refresh = UUID()
            }
        }
        .sheet(item: $selectedSource) { source in
            if let note = Notebook.shared.entries.first(where: { $0.id == source.id }) {
                NotebookEditor(note, notebook: Notebook.shared, isNew: false)
            } else {
                ScrollView { Text(source.text).textSelection(.enabled).padding() }
            }
        }
        .onChange(of: results?.question_id) { _ in answer = "" }
        .task(id: watch) {
            guard watch.active else { return }
            await read()
        }
    }

    private var visible: Bool {
        guard let results else { return issue != nil }
        return results.sources?.isEmpty == false || results.calendar != nil || results.clarification != nil || !results.items.isEmpty || results.state == .pending || results.state == .failed || issue != nil
    }

    private func row(_ item: ChatItem) -> some View {
        HStack(spacing: 6) {
            Button {
                guard updating == nil else { return }
                updating = item.id
                Task { @MainActor in
                    defer { updating = nil }
                    do { try await account.setDone(item); refresh = UUID() }
                    catch { issue = error.localizedDescription }
                }
            } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(IndexStyle.muted).frame(width: 44, height: 44)
            }
            .accessibilityLabel((item.done ? "Mark incomplete: " : "Complete: ") + item.title)
            Button {
                editing = item
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.subheadline.weight(.medium)).strikethrough(item.done)
                        if let due = item.due {
                            Label(due.formatted(date: .abbreviated, time: .shortened), systemImage: "bell")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(item.list).font(.caption).foregroundStyle(.secondary)
                        }
                    }.multilineTextAlignment(.leading)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                }.padding(.vertical, 8).padding(.trailing, 12).frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityHint(item.isReminder ? "Edit reminder and due date" : "Edit item")
            if let due = item.due_at, !item.done {
                Button("Undo") { update(item.title, due: due, item: item.id) }.font(.caption)
                    .accessibilityLabel("Undo reminder " + item.title)
            }
        }.buttonStyle(.plain).disabled(updating != nil)
            .background(IndexStyle.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @MainActor private func read() async {
        var wait: UInt64 = 1
        do {
            while !Task.isCancelled {
                let latest = try await account.noteActions(id: noteID)
                try Task.checkCancellation()
                results = latest
                issue = nil
                if latest.state == .pending {
                    try await Task.sleep(nanoseconds: wait * 1_000_000_000)
                    wait = min(wait * 2, 10)
                } else {
                    if latest.items.contains(where: { $0.isReminder && !account.chat.items.contains($0) }) {
                        try await account.reloadChat()
                    }
                    guard latest.calendar?.saved == false || latest.state == .failed || latest.clarification != nil || !latest.items.isEmpty else { return }
                    // Another device can complete an item or change its due date while the note is open.
                    try await Task.sleep(nanoseconds: latest.state == .failed ? 60_000_000_000 : 30_000_000_000)
                }
            }
        } catch {
            if !Task.isCancelled { issue = "Couldn’t refresh the linked actions." }
        }
    }

    private func update(_ title: String, due: Int64, item: String? = nil) {
        guard updating == nil else { return }
        updating = noteID
        Task { @MainActor in
            defer { updating = nil; refresh = UUID() }
            do { try await account.updateLinkedReminder(id: noteID, title: title, due: due, item: item) }
            catch { issue = error.localizedDescription }
        }
    }

    private func retry(_ reply: String? = nil, questionID: String? = nil) {
        guard updating == nil else { return }
        updating = noteID
        Task { @MainActor in
            defer { updating = nil; refresh = UUID() }
            do { try await account.retryNoteActions(id: noteID, answer: reply, questionID: questionID); answer = "" }
            catch { issue = error.localizedDescription }
        }
    }
}
