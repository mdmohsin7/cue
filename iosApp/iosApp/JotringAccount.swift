import EventKit
import Combine
import ComposeApp
import Foundation
import UserNotifications
import UIKit

@MainActor final class JotringAccount: ObservableObject {
    static let shared = JotringAccount()
    static var hostedOrigin: String {
        let address = Bundle.main.object(forInfoDictionaryKey: "JotringServerURL") as? String ?? ""
        return (try? CloudTransport.origin(address).absoluteString) ?? ""
    }

    @Published private(set) var session = CloudSession.read()
    @Published private(set) var syncing = false
    @Published private(set) var needsSignIn = false
    @Published private(set) var syncStatus = ""
    @Published private(set) var lastAnswer: RecallDisplay?
    @Published private(set) var ringPresentation: UUID?
    @Published private(set) var ringNotice: String?
    @Published private(set) var chat = ChatState()
    @Published private(set) var collectionDestination: CollectionDestination?
    @Published private(set) var chatLoaded = false
    @Published private(set) var reminderStatus: String?
    @Published private(set) var selectedTurn: String?
    private var lastChatRefresh = Date.distantPast
    private var chatRead = UUID()
    private var work: Task<Void, Error>?
    private var deliveryWork: Task<Void, Never>?
    private var deliveryGeneration: String?
    private var workID: UUID?

    func socialLogin(origin: URL, path: String, body: Data) async throws {
        let (data, response) = try await CloudTransport.shared.send(origin, path: path, body: body)
        try acceptLogin(data, response, at: origin)
    }

    private func acceptLogin(_ data: Data, _ response: HTTPURLResponse, at origin: URL) throws {
        let user = try JSONDecoder().decode(CloudLogin.self, from: data).user
        guard let token = response.value(forHTTPHeaderField: "set-auth-token"), !token.isEmpty, !user.id.isEmpty else { throw CloudIssue.invalidReply }
        let previous = session
        if let previous, previous.origin != origin || previous.user.id != user.id {
            throw CloudIssue.server("Choose the account already in use, or sign out to switch notebooks.")
        }
        let same = previous?.origin == origin && previous?.user.id == user.id
        let account = CloudSession(origin: origin, user: user, token: token, generation: (same ? previous?.generation : nil) ?? UUID().uuidString)
        try account.save()
        if !same { clearChat(); lastAnswer = nil; ringPresentation = nil; ringNotice = nil }
        session = account
        needsSignIn = false
        syncStatus = ""
        try Notebook.shared.openCloud(scope: account.scope, importing: true)
    }

    private func answerURL(_ session: CloudSession) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Jotring/Accounts/\(session.scope)/Recall.json")
    }

    private func clearRingAnswer(_ session: CloudSession) {
        try? FileManager.default.removeItem(at: answerURL(session))
        let name = "jotring.recall." + session.generation
        let center = UNUserNotificationCenter.current()
        Task {
            let pending = await center.pendingNotificationRequests().map(\.identifier)
            let delivered = await center.deliveredNotifications().map { $0.request.identifier }
            center.removePendingNotificationRequests(withIdentifiers: pending.filter { $0 == name || $0.hasPrefix(name + ".") })
            center.removeDeliveredNotifications(withIdentifiers: delivered.filter { $0 == name || $0.hasPrefix(name + ".") })
        }
    }

    func signOut() async throws {
        guard let active = session else { return }
        work?.cancel(); work = nil; workID = nil; syncing = false
        try Notebook.shared.openLocal()
        do { try CloudSession.remove() } catch {
            try? Notebook.shared.openCloud(scope: active.scope, importing: false)
            throw error
        }
        deliveryWork?.cancel(); deliveryWork = nil; deliveryGeneration = nil
        clearRingAnswer(active)
        clearChat()
        HeadphoneReply.shared.stop()
        ChatAlerts.shared.cancel(session: active)
        needsSignIn = false
        session = nil; lastAnswer = nil; ringPresentation = nil; ringNotice = nil; syncStatus = ""
        try? await IndexAgent().setAskGesture(scope: nil)
        do {
            _ = try await CloudTransport.shared.send(active.origin, path: "api/auth/sign-out", body: Data("{}".utf8), token: active.token)
        } catch { if session == nil { syncStatus = "Signed out on this phone. Server sign-out could not be confirmed." } }
    }

    func refresh() async {
        guard let session, !needsSignIn else { return }
        resumeCaptureDelivery(session)
        do {
            try await synchronize()
            if Date().timeIntervalSince(lastChatRefresh) >= 45 { try await reloadChat() }
        } catch is CancellationError {} catch { syncStatus = error.localizedDescription }
    }

    func synchronize() async throws {
        guard let active = session else { throw CloudIssue.noAccount }
        if needsSignIn { throw CloudIssue.unauthorized }
        if let work { return try await work.value }
        let id = UUID()
        workID = id
        let task = Task { @MainActor in
            Vocabulary.adoptGuestRules(scope: active.scope)
            let store = Notebook.shared
            try store.openCloud(scope: active.scope, importing: true)
            struct Update: Encodable { let cursor: Int; let changes: [CloudNote] }
            var receipts = [CaptureReceipt]()
            let remaining = try await store.syncChanges(scope: active.scope) { cursor, changes in
                guard self.session?.token == active.token else { throw CancellationError() }
                let body = try JSONEncoder().encode(Update(cursor: cursor, changes: changes))
                let (data, _) = try await CloudTransport.shared.send(active.origin, path: "v1/sync", body: body, token: active.token)
                guard self.session?.token == active.token else { throw CancellationError() }
                let page = try JSONDecoder().decode(SyncPage.self, from: data)
                for note in changes where note.capture_zone != nil && !note.deleted {
                    trackCapture(note.id, account: active)
                }
                receipts += page.capture_replies ?? []
                return page
            }
            guard self.session?.token == active.token else { throw CancellationError() }
            if !receipts.isEmpty {
                for receipt in receipts {
                    deliverCapture(receipt, account: active)
                }
                try await reloadChat()
            }
            let request = try JSONEncoder().encode(VocabularyPage(rules: Vocabulary.rules(active.scope)))
            let (data, _) = try await CloudTransport.shared.send(active.origin, path: "v1/vocabulary", body: request, token: active.token)
            guard self.session?.token == active.token else { throw CancellationError() }
            Vocabulary.merge(try JSONDecoder().decode(VocabularyPage.self, from: data).rules, scope: active.scope)
            if workID == id {
                syncStatus = remaining == 0 ? "Up to date" : "Some notes are too long to sync. Shorten them and try again."
            }
        }
        work = task; syncing = true
        defer { if workID == id { workID = nil; work = nil; syncing = false } }
        do { try await task.value }
        catch {
            if workID == id, session?.token == active.token {
                if case CloudIssue.unauthorized = error { needsSignIn = true }
                syncStatus = error.localizedDescription
            }
            throw error
        }
    }

    private func clearChat() {
        chatRead = UUID()
        chat = ChatState()
        selectedTurn = nil
        lastChatRefresh = .distantPast
        reminderStatus = nil
        collectionDestination = nil
        chatLoaded = false
    }

    private func authenticated(_ path: String, _ body: Data, account: CloudSession) async throws -> Data {
        guard !needsSignIn, session?.token == account.token else { throw CloudIssue.unauthorized }
        do {
            let (data, _) = try await CloudTransport.shared.send(account.origin, path: path, body: body, token: account.token)
            guard session?.token == account.token else { throw CancellationError() }
            return data
        } catch {
            if case CloudIssue.unauthorized = error, session?.token == account.token { needsSignIn = true }
            throw error
        }
    }

    func earlierMessages(before: Int64) async throws {
        guard let account = session, chat.older_before == before else { throw CancellationError() }
        let body = try JSONEncoder().encode(["before": before])
        let data = try await authenticated("v1/chat/history", body, account: account)
        guard session?.generation == account.generation, chat.older_before == before else { throw CancellationError() }
        chat.prepend(try JSONDecoder().decode(ChatHistoryPage.self, from: data))
    }

    func reloadChat() async throws {
        guard let account = session else { throw CloudIssue.noAccount }
        let read = UUID()
        chatRead = read
        let data = try await authenticated("v1/chat/state", Data("{}".utf8), account: account)
        guard chatRead == read else { return }
        var state = try JSONDecoder().decode(ChatState.self, from: data)
        state.keepHistory(from: chat)
        chat = state
        chatLoaded = true
        lastChatRefresh = Date()
        let notice = await ChatAlerts.shared.schedule(state.items, session: account)
        if chatRead == read && session?.token == account.token { reminderStatus = notice }
    }

    func ask(_ input: String, id: String, capture: SavedCaptureContext? = nil) async throws -> RecallDisplay {
        guard let account = session else { throw CloudIssue.noAccount }
        let question = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, question.utf16.count <= 2000 else { throw CloudIssue.server("Enter a message of up to 2,000 characters.") }
        try await synchronize()
        struct Packet: Encodable { let id, query, timezone, calendar_device: String; let capture: SavedCaptureContext?; let calendar_edits = true }
        let packet = Packet(id: id, query: question, timezone: TimeZone.current.identifier, calendar_device: CaptureCalendar.device, capture: capture)
        let data = try await authenticated("v1/chat", JSONEncoder().encode(packet), account: account)
        var reply = try JSONDecoder().decode(RecallAnswer.self, from: data)
        if let event = reply.calendar_edit ?? reply.calendar, !event.saved, event.device == CaptureCalendar.device {
            do { reply = try await saveChatCalendar(event, turn: id, account: account) }
            catch let error as NSError where error.domain == "CueCalendar" || error.domain == EKErrorDomain {
                reply.answer = error.localizedDescription + " Open this message in Chat to finish."
            }
        }
        let display = RecallDisplay(turnID: id, question: question, result: reply)
        lastAnswer = display
        ringNotice = nil
        if !chat.turns.contains(where: { $0.id == id }) {
            chat.turns.append(ChatTurn(calendar: reply.calendar, calendar_edit: reply.calendar_edit, id: id, question: question, answer: display.result.answer, sources: display.result.sources,
                                       created_at: Int64(Date().timeIntervalSince1970 * 1000), item_changes: display.result.item_changes))
        }
        do { try await reloadChat() } catch {
            guard session?.token == account.token else { throw CancellationError() }
            lastChatRefresh = .distantPast
            reminderStatus = "Your message was sent. Refresh Reminders to check scheduled alerts."
        }
        guard session?.token == account.token else { throw CancellationError() }
        return display
    }

    @discardableResult
    func saveChatCalendar(_ event: CaptureCalendarEvent, turn: String, account: CloudSession) async throws -> RecallAnswer {
        guard session?.generation == account.generation else { throw CancellationError() }
        try await CaptureCalendar.save(event, scope: account.scope)
        let language = Locale.preferredLanguages.first ?? "en"
        let body = try JSONEncoder().encode(["id":turn, "device":CaptureCalendar.device, "locale":language])
        let data = try await authenticated("v1/chat/calendar/saved", body, account: account)
        let reply = try JSONDecoder().decode(RecallAnswer.self, from: data)
        if let index = chat.turns.firstIndex(where: { $0.id == turn }) {
            chat.turns[index].answer = reply.answer
            chat.turns[index].calendar = reply.calendar
            chat.turns[index].calendar_edit = reply.calendar_edit
        }
        return reply
    }

    func saveReply(_ id: String, account: CloudSession) async throws {
        _ = try await authenticated("v1/chat/save-note", JSONEncoder().encode(["id": id]), account: account)
        guard session?.generation == account.generation else { throw CancellationError() }
        try await synchronize()
    }

    func deliverCapture(_ receipt: CaptureReceipt, account: CloudSession, noteID: String? = nil) {
        guard session?.generation == account.generation,
              CaptureDeliveryJournal(scope: account.scope).takeReceipt(receipt.id) else { return }
        presentRingAnswer(RecallDisplay(turnID: receipt.id, question: receipt.question,
            result: RecallAnswer(answer: receipt.answer, sources: [], mode: "model")), showChat: false, noteID: noteID)
    }

    func trackCapture(_ id: String, account: CloudSession, newAttempt: Bool = false) {
        guard session?.generation == account.generation else { return }
        CaptureDeliveryJournal(scope: account.scope).track(id, newAttempt: newAttempt)
        resumeCaptureDelivery(account)
    }

    private func resumeCaptureDelivery(_ account: CloudSession) {
        let journal = CaptureDeliveryJournal(scope: account.scope)
        guard !journal.pending.isEmpty, deliveryGeneration != account.generation else { return }
        deliveryWork?.cancel()
        deliveryGeneration = account.generation
        deliveryWork = Task {
            defer {
                if deliveryGeneration == account.generation {
                    deliveryGeneration = nil
                    deliveryWork = nil
                }
            }
            var delay: UInt64 = 1
            while !Task.isCancelled, session?.generation == account.generation, !needsSignIn {
                let batch = journal.pending
                if batch.isEmpty { return }
                for (id, attempt) in batch {
                    guard !Task.isCancelled, session?.generation == account.generation else { return }
                    do {
                        let actions = try await noteActions(id: id, includeReceipt: true)
                        guard !Task.isCancelled, session?.generation == account.generation else { return }
                        guard journal.pending[id] == attempt else { continue }
                        if let event = actions.calendar, !event.saved, event.device == CaptureCalendar.device {
                            do {
                                try await saveCalendar(event, note: id, account: account)
                            } catch let error as NSError where error.domain == "CueCalendar" || error.domain == EKErrorDomain {
                                deliverCapture(CaptureReceipt(id: "calendar-action-" + event.key, question: event.title,
                                    answer: error.localizedDescription + " Open the note to retry."), account: account, noteID: id)
                            }
                        }
                        if let receipt = actions.receipt {
                            deliverCapture(receipt, account: account)
                            lastChatRefresh = .distantPast
                            try? await reloadChat()
                        }
                        if !CaptureDeliveryJournal.shouldKeepChecking(state: actions.state.rawValue,
                                retryScheduled: actions.retry_scheduled, hasReceipt: actions.receipt != nil) {
                            journal.finish(id, attempt: attempt)
                        }
                    } catch {
                        // Offline or temporarily unavailable. The next pass resumes this recording.
                        if Task.isCancelled || needsSignIn { return }
                    }
                }
                if journal.pending.isEmpty { return }
                do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
                delay = min(30, delay * 2)
            }
        }
    }

    func saveCalendar(_ event: CaptureCalendarEvent, note: String, account: CloudSession) async throws {
        guard session?.generation == account.generation else { throw CancellationError() }
        try await CaptureCalendar.save(event, scope: account.scope)
        let body = try JSONEncoder().encode(["id": note, "device": CaptureCalendar.device])
        _ = try await authenticated("v1/notes/calendar/saved", body, account: account)
        deliverCapture(CaptureReceipt(id: "calendar-saved-" + event.key, question: event.title,
            answer: "Added to Calendar · " + event.title + " · " + event.displayDate), account: account, noteID: note)
    }

    func noteActions(id: String, includeReceipt: Bool = false) async throws -> NoteActions {
        guard let active = session else { throw CloudIssue.noAccount }
        struct Request: Encodable { let id: String; let receipt: Bool }
        let data = try await authenticated("v1/notes/actions", JSONEncoder().encode(Request(id: id, receipt: includeReceipt)), account: active)
        return try JSONDecoder().decode(NoteActions.self, from: data)
    }

    func updateLinkedReminder(id: String, title: String, due: Int64, item: String? = nil) async throws {
        guard let active = session else { throw CloudIssue.noAccount }
        struct Update: Encodable { let id, title: String; let due: Int64; let item: String? }
        let body = try JSONEncoder().encode(Update(id: id, title: title, due: due, item: item))
        _ = try await authenticated("v1/notes/reminder", body, account: active)
        try await reloadChat()
    }

    func retryNoteActions(id: String, answer: String? = nil, questionID: String? = nil) async throws {
        guard let active = session else { throw CloudIssue.noAccount }
        var body = ["id": id]
        body["answer"] = answer
        body["question_id"] = questionID
        _ = try await authenticated("v1/notes/actions/retry", JSONEncoder().encode(body), account: active)
        trackCapture(id, account: active, newAttempt: true)
    }

    func openItem(_ item: ChatItem) {
        collectionDestination = CollectionDestination(section: item.isReminder ? .reminders : .lists, list: item.list, itemID: item.id)
    }

    func setDone(_ item: ChatItem) async throws {
        guard let account = session else { throw CloudIssue.noAccount }
        struct Update: Encodable { let id: String; let done: Bool }
        _ = try await authenticated("v1/chat/item", JSONEncoder().encode(Update(id: item.id, done: !item.done)), account: account)
        try await reloadChat()
    }

    func searchItems(_ query: String) async throws -> [ChatItem] {
        guard let account = session else { return [] }
        struct Results: Decodable { let items: [ChatItem] }
        let data = try await authenticated("v1/items/search", JSONEncoder().encode(["query":query]), account: account)
        return try JSONDecoder().decode(Results.self, from: data).items
    }

    func manageList(_ name: String, _ action: String, newName: String? = nil) async throws {
        guard let account = session else { throw CloudIssue.noAccount }
        let body = ManageListRequest(name: name, action: action, newName: newName)
        _ = try await authenticated("v1/lists/manage", JSONEncoder().encode(body), account: account)
        try await reloadChat()
    }

    func noteSummary(_ id: String, _ text: String, generate: Bool) async throws -> SavedNoteSummary? {
        guard let account = session else { throw CloudIssue.noAccount }
        let body = NoteSummaryRequest(id: id, text: text, generate: generate)
        let data = try await authenticated("v1/notes/summary", JSONEncoder().encode(body), account: account)
        return try JSONDecoder().decode(NoteSummaryResponse.self, from: data).saved
    }

    func summary(_ text: String) async throws -> String {
        guard let account = session else { throw CloudIssue.noAccount }
        struct Summary: Decodable { let summary: String }
        let data = try await authenticated("v1/summary", JSONEncoder().encode(["text": text]), account: account)
        return try JSONDecoder().decode(Summary.self, from: data).summary
    }

    func editReminder(_ item: ChatItem, title: String, due: Date) async throws {
        guard let active = session, let previousDue = item.due_at else { throw CloudIssue.noAccount }
        struct Edit: Encodable {
            let id, title, previousTitle: String
            let due_at, previousDue: Int64
        }
        let change = Edit(id: item.id, title: title, previousTitle: item.title,
                          due_at: Int64((due.timeIntervalSince1970 * 1000).rounded()), previousDue: previousDue)
        struct Result: Decodable { let item: ChatItem }
        let data: Data
        do { data = try await authenticated("v1/reminders/edit", JSONEncoder().encode(change), account: active) }
        catch let error as CloudIssue {
            if case .http(409, _) = error { try? await reloadChat() }
            throw error
        }
        let updated = try JSONDecoder().decode(Result.self, from: data).item
        guard session?.token == active.token else { throw CancellationError() }
        // Use the acknowledged edit immediately, even if a subsequent network read fails.
        chatRead = UUID()
        let read = chatRead
        if let index = chat.items.firstIndex(where: { $0.id == updated.id }) {
            chat.items[index] = updated
        } else { chat.items.append(updated) }
        let notice = await ChatAlerts.shared.schedule(chat.items, session: active)
        if chatRead == read && session?.token == active.token { reminderStatus = notice }
    }

    func createList(id: UUID, name: String, titles: [String]) async throws {
        guard let active = session else { throw CloudIssue.noAccount }
        struct Request: Encodable { let id: UUID; let name: String; let titles: [String] }
        _ = try await authenticated("v1/lists/create", JSONEncoder().encode(Request(id: id, name: name, titles: titles)), account: active)
        try await reloadChat()
    }

    func changeListItem(_ item: ChatItem, title: String? = nil, list: String? = nil) async throws {
        guard let active = session else { throw CloudIssue.noAccount }
        let change: Any
        if let title, let list { change = ["title": title, "list": list] } else { change = NSNull() }
        let body: [String:Any] = ["id":item.id, "previousTitle":item.title, "previousList":item.list, "change":change]
        _ = try await authenticated("v1/items/change", JSONSerialization.data(withJSONObject: body), account: active)
        try await reloadChat()
    }

    func createItem(id: String, title: String, list: String, due: Date?, sourceNote: String? = nil) async throws -> ChatItem {
        guard let active = session else { throw CloudIssue.noAccount }
        struct Create: Encodable {
            let id: String
            let title: String
            let list: String
            let due_at: Int64?
            let sourceNote: String?
            enum CodingKeys: String, CodingKey { case id, title, list, due_at, sourceNote }
            func encode(to encoder: Encoder) throws {
                var box = encoder.container(keyedBy: CodingKeys.self)
                try box.encodeIfPresent(sourceNote, forKey: .sourceNote)
                try box.encode(id, forKey: .id)
                try box.encode(title, forKey: .title)
                try box.encode(list, forKey: .list)
                try box.encode(due_at, forKey: .due_at)
            }
        }
        struct Result: Decodable { let item: ChatItem }
        let body = Create(id: id, title: title, list: list, due_at: due.map { Int64($0.timeIntervalSince1970 * 1000) }, sourceNote: sourceNote)
        let data = try await authenticated("v1/items/create", JSONEncoder().encode(body), account: active)
        let item = try JSONDecoder().decode(Result.self, from: data).item
        // A retried request returns its original receipt, even if the item has since changed.
        // Use the current collection before updating checkmarks or scheduling an alert.
        do { try await reloadChat() }
        catch {
            guard session?.token == active.token, !needsSignIn else { throw error }
            throw CloudIssue.server("The item was saved. Tap Save again to refresh it.")
        }
        guard session?.token == active.token else { throw CancellationError() }
        return chat.items.first { $0.id == item.id } ?? item
    }

    func respondToReminder(_ response: UNNotificationResponse) async {
        guard let active = session, let change = ReminderActions.change(response, prefix: ChatAlerts.prefix(active)) else { return }
        do {
            let data = try await authenticated("v1/reminders/respond", JSONEncoder().encode(change), account: active)
            let receipt = try JSONDecoder().decode(ReminderActions.Receipt.self, from: data)
            guard session?.generation == active.generation else { return }
            await ReminderActions.apply(receipt, change: change, to: response.notification.request)
        } catch {
            if session?.generation == active.generation { await ReminderActions.showFailure(response.notification.request) }
            return
        }
        if session?.generation == active.generation { try? await reloadChat() }
    }

    func openChatReminder(_ identifier: String) {
        guard let session, identifier.hasPrefix(ChatAlerts.prefix(session)) else { return }
        let itemID = String(identifier.dropFirst(ChatAlerts.prefix(session).count))
        collectionDestination = CollectionDestination(section: .reminders, list: nil, itemID: itemID)
    }

    func openChange(_ change: ChatItemChange) {
        collectionDestination = CollectionDestination(section: change.section, list: change.list, itemID: change.removed ? nil : change.id)
    }

    func consumeCollection(_ id: UUID) {
        if collectionDestination?.id == id { collectionDestination = nil }
    }

    func consumeTurnSelection() { selectedTurn = nil }

    func presentRingAnswer(_ result: RecallDisplay, showChat: Bool, noteID: String? = nil) {
        guard let session else { return }
        lastAnswer = result; ringNotice = nil
        if showChat { ringPresentation = result.id }
        HeadphoneReply.shared.speak(result.result.answer, scope: session.scope)
        let url = answerURL(session)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(result).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { /* Chat history remains available on the server. */ }
        let content = UNMutableNotificationContent()
        if let noteID { content.userInfo["cue.noteID"] = noteID }
        content.title = "Cue"
        let excerpt = result.result.answer.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        content.body = excerpt.count > 220 ? String(excerpt.prefix(219)) + "…" : excerpt
        let request = UNNotificationRequest(identifier: "jotring.recall." + session.generation + "." + (result.turnID ?? result.id.uuidString), content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func showRingAnswer(_ display: RecallDisplay) {
        selectedTurn = display.turnID
        ringPresentation = display.id
    }

    func openRingNotification(_ identifier: String, noteID: String?) {
        guard let session else { return }
        let base = "jotring.recall." + session.generation
        guard identifier == base || identifier.hasPrefix(base + ".") else { return }
        if let noteID {
            guard Notebook.shared.cloudScope == session.scope else { return }
            Notebook.shared.openedReminder = noteID
            return
        }
        selectedTurn = identifier == base ? nil : String(identifier.dropFirst(base.count + 1))
        if let data = try? Data(contentsOf: answerURL(session)), let display = try? JSONDecoder().decode(RecallDisplay.self, from: data) { lastAnswer = display }
         ringNotice = nil; ringPresentation = UUID()
    }

    func didPresentRingResult(_ id: UUID) {
        if ringPresentation == id { ringPresentation = nil }
    }

    func reportRingIssue(_ text: String, prompt: String, id: String) {
        guard let session else { return }
        UserDefaults.standard.set(["id":id, "query":prompt], forKey: "jotring.chat.failedRing." + session.scope)
        ringNotice = text
        ringPresentation = UUID()
    }
    func clearRingIssue() {
        if let session { UserDefaults.standard.removeObject(forKey: "jotring.chat.failedRing." + session.scope) }
        ringNotice = nil
    }
}
