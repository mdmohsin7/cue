import SwiftUI

struct NotebookCollections: View {
    let section: NotebookSection
    let active: Bool
    let destination: CollectionDestination?
    @ObservedObject private var account = JotringAccount.shared
    @Binding var openList: String?
    @State private var showsCompleted = false
    @State private var highlightedID: String?
    @State private var busy = Set<String>()
    @State private var loading = true
    @State private var issue: String?
    @Binding var adding: Bool
    @State private var signingIn = false
    @State private var alerts = false
    @State private var renaming: String?
    @State private var archiveExpanded = false
    @State private var openedItem: ChatItem?

    private var reminders: Bool { section == .reminders }
    private var items: [ChatItem] { account.chat.items.filter { $0.isReminder == reminders } }
    private var groups: [String: [ChatItem]] { Dictionary(grouping: items, by: \.list) }
    private var names: [String] { account.chat.listNames }
    private var signedIn: Bool { account.session != nil && !account.needsSignIn }

    var body: some View {
        Group {
            if reminders {
                collectionPage(list: nil)
            } else {
                NavigationView {
                    collectionPage(list: nil)
                    .background(IndexStyle.paper)
                    .navigationTitle("Lists")
                    .navigationBarHidden(true)
                    .background {
                        NavigationLink(isActive: Binding(
                            get: { openList != nil },
                            set: { if !$0 { openList = nil; highlightedID = nil; showsCompleted = false } }
                        )) {
                            if let list = openList {
                                collectionPage(list: list)
                                    .toolbar { ToolbarItem(placement: .primaryAction) {
                                        Menu {
                                            Button("Rename list") { renaming = list }
                                            Button("Archive list") { manage(list, "archive") }
                                        } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("List actions")
                                    } }
                                    .navigationTitle(list)
                                    .navigationBarTitleDisplayMode(.inline)
                                    .navigationBarHidden(!active)
                            }
                        } label: { EmptyView() }
                        .accessibilityHidden(true)
                    }
                }.navigationViewStyle(.stack)
            }
        }
        .task(id: active ? account.session?.generation : nil) {
            guard active else { return }
            follow(destination)
            if signedIn { await refresh() }
        }
        .onChange(of: destination?.id) { _ in if active { follow(destination) } }
        .sheet(isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            if let name = renaming {
                RenameLibraryList(name: name) { newName in
                    try await account.manageList(name, "rename", newName: newName)
                    if openList == name { openList = newName.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            }
        }
        .sheet(isPresented: $adding) {
            if !reminders && openList == nil {
                NewNotebookList(cancel: { adding = false }) { name in openList = name; adding = false }
            } else {
                NewCollectionItem(reminder: reminders, initialList: reminders ? nil : openList, names: names) { item in
                    highlightedID = item.id
                    adding = false
                }
            }
        }
        .sheet(item: $openedItem) { item in
            NewCollectionItem(reminder: item.isReminder, initialList: item.list, names: names, existing: item) { updated in
                if !item.isReminder && updated.list != item.list { openList = updated.list }
                openedItem = nil
            }
        }
        .sheet(isPresented: $signingIn) { NavigationView { JotringAccountView().toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { signingIn = false } } } }.navigationViewStyle(.stack) }
        .sheet(isPresented: $alerts) { NavigationView { AlertSettings().toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { alerts = false } } } }.navigationViewStyle(.stack) }
        .onChange(of: signedIn) { if $0 { signingIn = false } else { openList = nil; highlightedID = nil; issue = nil; adding = false; openedItem = nil } }
    }

    private func manage(_ name: String, _ action: String) {
        Task {
            do {
                try await account.manageList(name, action)
                if action == "archive" && openList == name { openList = nil }
            } catch { issue = error.localizedDescription }
        }
    }

    private func collectionPage(list: String?) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if list == nil {
                        Text(section.rawValue).font(.largeTitle.weight(.bold)).tracking(-1).accessibilityAddTraits(.isHeader)
                    }
                    if !signedIn {
                        CueAccountPrompt(symbol: reminders ? "bell" : "checklist",
                                         title: reminders ? "Sync your reminders" : "Sync your lists",
                                         detail: reminders ? "See what’s due on your phone and Mac." : "Check off items from your phone or Mac.") {
                            Button("Sign in") { signingIn = true }
                        }
                        .frame(maxWidth: 460)
                    } else {
                        if let issue {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(issue).font(.footnote).foregroundStyle(.secondary)
                                Button("Retry") { Task { await refresh() } }.buttonStyle(.bordered)
                            }
                        }
                        if loading && !account.chatLoaded && items.isEmpty {
                            HStack { ProgressView(); Text("Loading " + section.rawValue.lowercased() + "…").foregroundStyle(.secondary) }
                        } else if !items.isEmpty || (account.chatLoaded && issue == nil) {
                            if reminders {
                                reminderGroups
                            } else if let list {
                                let entries = groups[list] ?? []
                                if entries.isEmpty { placeholder("checklist", "No items left") }
                                else {
                                    itemGroup(nil, entries.filter { !$0.done })
                                    completed(entries.filter(\.done))
                                }
                            } else if names.isEmpty {
                                placeholder("checklist", "No lists yet")
                            } else {
                                VStack(spacing: 0) {
                                    ForEach(names, id: \.self) { name in
                                        Button { openList = name; highlightedID = nil; showsCompleted = false } label: {
                                            let entries = groups[name] ?? []
                                            let remaining = entries.filter { !$0.done }
                                            HStack(spacing: 14) {
                                                Image(systemName: "checklist").font(.title3)
                                                    .foregroundStyle(IndexStyle.muted).frame(width: 26)
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(name).font(.headline)
                                                    Text(remaining.first?.title ?? (entries.isEmpty ? "No items yet" : "All items completed"))
                                                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                                }
                                                Spacer()
                                                Text(remaining.count.formatted()).font(.body.monospacedDigit()).foregroundStyle(.secondary)
                                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(IndexStyle.muted)
                                            }.padding(.horizontal, 16).padding(.vertical, 15).contentShape(Rectangle())
                                        }.accessibilityHint("Open list")
                                        if name != names.last { Divider().padding(.leading, 56) }
                                    }
                                }.background(IndexStyle.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            }
                        }
                        if !reminders, list == nil, let archived = account.chat.archivedLists, !archived.isEmpty {
                            DisclosureGroup("Archived lists", isExpanded: $archiveExpanded) {
                                ForEach(archived.sorted(), id: \.self) { name in
                                    HStack { Text(name); Spacer(); Button("Restore") { manage(name, "restore") } }.padding(.vertical, 6)
                                }
                            }
                        }
                        if reminders, let status = account.reminderStatus {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(status).font(.footnote).foregroundStyle(.secondary)
                                Button("Notification settings") { alerts = true }.font(.subheadline)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.vertical, 20)
            }
            .background(IndexStyle.paper)
            .refreshable { if signedIn { await refresh() } }
            .onAppear { scrollToSelection(reader) }
            .onChange(of: highlightedID) { _ in scrollToSelection(reader) }
            .onChange(of: loading) { if !$0 { scrollToSelection(reader) } }
        }
    }

    private var reminderGroups: some View {
        let now = Date()
        let upcoming = items.filter { !$0.done }
        let day = Calendar.current
        return VStack(alignment: .leading, spacing: 20) {
            if items.isEmpty { placeholder("bell", "No reminders yet") }
            itemGroup("Overdue", upcoming.filter { ($0.due ?? .distantFuture) < now })
            itemGroup("Today", upcoming.filter { if let due = $0.due { return due >= now && day.isDateInToday(due) }; return false })
            itemGroup("Tomorrow", upcoming.filter { $0.due.map(day.isDateInTomorrow) == true })
            itemGroup("Later", upcoming.filter { if let due = $0.due { return due > now && !day.isDateInToday(due) && !day.isDateInTomorrow(due) }; return false })
            completed(items.filter(\.done))
        }
    }

    @ViewBuilder private func completed(_ entries: [ChatItem]) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button { showsCompleted.toggle() } label: {
                    HStack {
                        Text("Completed (\(entries.count))")
                        Spacer()
                        Image(systemName: showsCompleted ? "chevron.up" : "chevron.down").font(.caption)
                    }.font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityValue(showsCompleted ? "Expanded" : "Collapsed")
                if showsCompleted { itemGroup(nil, entries) }
            }
        }
    }

    @ViewBuilder private func itemGroup(_ heading: String?, _ entries: [ChatItem]) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if let heading { Text(heading).font(.headline).padding(.bottom, 5).accessibilityAddTraits(.isHeader) }
                ForEach(entries.sorted { a,b in
                    if a.due_at != b.due_at { return (a.due_at ?? .max) < (b.due_at ?? .max) }
                    return a.title.localizedStandardCompare(b.title) == .orderedAscending
                }) { item in
                    HStack(spacing: 4) {
                        Button { toggle(item) } label: {
                            Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                                .frame(width: 44, height: 44)
                        }.accessibilityLabel((item.done ? "Reopen " : "Complete ") + item.title)
                        Button {
                            openedItem = item
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).strikethrough(item.done).multilineTextAlignment(.leading)
                                    if let due = item.due { Text(due.formatted(date: heading == "Today" || heading == "Tomorrow" ? .omitted : .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                            }.padding(.vertical, 8).frame(minHeight: 44).contentShape(Rectangle())
                        }.accessibilityHint(item.isReminder ? "Edit reminder" : "Edit item")
                    }.disabled(busy.contains(item.id)).id(item.id)
                        .highlightedRow(highlightedID == item.id)
                }
            }
        }
    }

    private func toggle(_ item: ChatItem) {
        guard busy.insert(item.id).inserted else { return }
        Task {
            defer { busy.remove(item.id) }
            do { try await account.setDone(item); issue = nil } catch { issue = error.localizedDescription }
        }
    }

    private func placeholder(_ icon: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon).font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.title2.weight(.semibold))
        }.padding(.top, 22)
    }

    private func follow(_ target: CollectionDestination?) {
        guard let target, target.section == section else { return }
        adding = false
        signingIn = false
        alerts = false
        highlightedID = target.itemID
        openList = reminders ? nil : target.list
        showsCompleted = items.contains { $0.id == target.itemID && $0.done }
    }

    private func scrollToSelection(_ reader: ScrollViewProxy) {
        if let id = highlightedID { DispatchQueue.main.async { reader.scrollTo(id, anchor: .center) } }
    }

    @MainActor private func refresh() async {
        loading = true
        defer { loading = false }
        do { try await account.reloadChat(); issue = nil }
        catch is CancellationError {}
        catch { issue = error.localizedDescription }
    }
}

struct NewCollectionItem: View {
    let reminder: Bool
    let names: [String]
    let existing: ChatItem?
    let initialList: String?
    let sourceNote: String?
    @State private var confirmDelete = false
    @State private var viewingSource = false
    let saved: (ChatItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var list: String
    @State private var naming = false
    @State private var newName = ""
    @State private var due: Date = .now.addingTimeInterval(3600)
    @State private var requestID = UUID()
    @State private var saving = false
    @State private var issue: String?
    private struct Draft: Codable, Equatable {
        var title: String
        var list: String
        var naming: Bool
        var newName: String
        var due: Date
        var originalDate: Date
        var requestID: UUID
    }
    private let draftKey: String
    @State private var originalDate: Date
    @State private var confirmDiscard = false
    private var draft: Draft {
        Draft(title: title, list: list, naming: naming, newName: newName, due: due, originalDate: originalDate, requestID: requestID)
    }
    private var dirty: Bool {
        title != (existing?.title ?? "") || (reminder && due != originalDate) || naming || !newName.isEmpty || list != (initialList ?? "Inbox")
    }

    private enum Field { case title, name }
    @FocusState private var focused: Field?

    init(reminder: Bool, initialList: String?, names: [String], existing: ChatItem? = nil, sourceNote: String? = nil, initialTitle: String = "", saved: @escaping (ChatItem) -> Void) {
        self.reminder = reminder; self.names = names; self.saved = saved
        self.initialList = initialList
        self.sourceNote = sourceNote
        self.existing = existing
        let scope = JotringAccount.shared.session?.scope ?? "local"
        draftKey = "jotring.itemDraft." + scope + (reminder ? ".reminder" : ".list." + (initialList ?? "")) + (sourceNote.map { ".note." + $0 } ?? "")
        let stored = existing == nil ? UserDefaults.standard.data(forKey: draftKey).flatMap { try? JSONDecoder().decode(Draft.self, from: $0) } : nil
        let startingDate = existing?.due ?? stored?.originalDate ?? Date().addingTimeInterval(3600)
        _originalDate = State(initialValue: startingDate)
        _title = State(initialValue: stored?.title ?? existing?.title ?? initialTitle)
        _due = State(initialValue: stored?.due ?? startingDate)
        _list = State(initialValue: stored?.list ?? initialList ?? "Inbox")
        _naming = State(initialValue: stored?.naming ?? false)
        _newName = State(initialValue: stored?.newName ?? "")
        _requestID = State(initialValue: stored?.requestID ?? UUID())
    }
    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedList: String { reminder ? "Reminders" : (naming ? newName : list).trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tooLong: String? {
        if trimmedTitle.utf16.count > 240 { return "Keep the item under 241 characters." }
        if trimmedList.utf16.count > 80 { return "Keep the list name under 81 characters." }
        return nil
    }
    private var valid: Bool { !trimmedTitle.isEmpty && !trimmedList.isEmpty && tooLong == nil && (!reminder || due == existing?.due || due > Date()) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(existing != nil ? (reminder ? "Edit reminder" : "Edit item") : reminder ? "New reminder" : "Add item").font(.headline)
                    Spacer()
                    Button(dirty && existing == nil ? "Close" : "Cancel") {
                        if dirty && existing != nil { confirmDiscard = true } else { dismiss() }
                    }.font(.subheadline).foregroundStyle(.secondary)
                        .frame(minHeight: 44).disabled(saving)
                }
                TextField(reminder ? "Remind me to…" : "What needs to be done?", text: $title)
                    .font(.title3).focused($focused, equals: .title)
                    .frame(minHeight: 44).disabled(saving)
                    .submitLabel(.done).onSubmit {
                        if naming && trimmedList.isEmpty { focused = .name } else { create() }
                    }
                if naming {
                    TextField("New list name", text: $newName)
                        .focused($focused, equals: .name).submitLabel(.done)
                        .onSubmit { if valid { create() } else { focused = .title } }
                        .frame(minHeight: 44).disabled(saving)
                }
                if let existing {
                    HStack {
                        if sourceNote == nil, let id = existing.sourceNote, Notebook.shared.notes.contains(where: { $0.id == id }) {
                            Button("Original note") { viewingSource = true }
                        }
                        Spacer()
                        if !reminder { Button("Delete item", role: .destructive) { confirmDelete = true } }
                    }.font(.subheadline).frame(minHeight: 40).disabled(saving)
                }
                if let message = tooLong ?? issue {
                    Text(message).foregroundStyle(.red).font(.footnote)
                }
            }.padding(.horizontal, 20).padding(.top, 10)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            actionRow
                .padding(.horizontal, 20)
                .padding(.bottom, 4)
        }
        .background(IndexStyle.surface.ignoresSafeArea())
        .modifier(QuickEntryHeight(height: 160 + (existing != nil ? 44 : 0) + (naming ? 52 : 0) + (tooLong != nil || issue != nil ? 60 : 0)))
        .interactiveDismissDisabled(saving || (existing != nil && dirty))
        .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .sheet(isPresented: $viewingSource) {
            if let note = Notebook.shared.notes.first(where: { $0.id == existing?.sourceNote }) {
                NotebookEditor(note, notebook: .shared, isNew: false)
            }
        }
        .alert("Delete this item?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                guard let existing else { return }
                saving = true
                Task {
                    defer { saving = false }
                    do { try await JotringAccount.shared.changeListItem(existing); dismiss() }
                    catch { issue = error.localizedDescription }
                }
            }
        }
        .onChange(of: draft) { value in
            guard existing == nil, !saving else { return }
            if !dirty { UserDefaults.standard.removeObject(forKey: draftKey) }
            else if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: draftKey) }
        }
        .onAppear { focused = .title }
        .onChange(of: title) { _ in requestID = UUID() }
        .onChange(of: trimmedList) { _ in requestID = UUID() }
        .onChange(of: due) { _ in requestID = UUID() }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            if reminder {
                DatePicker("When", selection: $due, in: min(existing?.due ?? .now, .now)...).labelsHidden()
                    .accessibilityLabel("When").datePickerStyle(.compact)
            } else if let initialList, existing == nil {
                Label(initialList, systemImage: "checklist").font(.subheadline).foregroundStyle(.secondary)
            } else {
                Menu {
                    ForEach((["Inbox"] + names.filter { $0 != "Inbox" }), id: \.self) { name in
                        Button(name) { list = name; naming = false; focused = .title }
                    }
                    Divider()
                    Button { naming = true; focused = .name } label: { Label("New list…", systemImage: "plus") }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checklist")
                        Text(naming ? "New list" : list).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
                }.accessibilityLabel("List, " + (naming ? "New list" : list))
            }
            Spacer(minLength: 2)
            Button(action: create) {
                if saving { ProgressView().tint(IndexStyle.surface) }
                else { Text(existing == nil ? "Add" : "Save").font(.body.weight(.semibold)) }
            }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                .tint(IndexStyle.ink).foregroundStyle(IndexStyle.surface)
                .frame(minWidth: 44, minHeight: 44).disabled(!valid || saving)
        }.disabled(saving)
    }

    private func create() {
        guard valid, !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            if reminder && existing == nil { _ = await ChatAlerts.shared.requestPermission() }
            do {
                if let existing {
                    if reminder { try await JotringAccount.shared.editReminder(existing, title: trimmedTitle, due: due) }
                    else { try await JotringAccount.shared.changeListItem(existing, title: trimmedTitle, list: trimmedList) }
                    saved(JotringAccount.shared.chat.items.first { $0.id == existing.id } ?? existing)
                    return
                }
                let created = try await JotringAccount.shared.createItem(id: requestID.uuidString, title: trimmedTitle, list: trimmedList, due: reminder ? due : nil, sourceNote: sourceNote)
                UserDefaults.standard.removeObject(forKey: draftKey)
                saved(created)
            }
            catch { issue = error.localizedDescription }
        }
    }
}

private struct NewNotebookList: View {
    let cancel: () -> Void
    let saved: (String) -> Void
    @State private var name = ""
    @State private var lines = ""
    @State private var request = UUID()
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let titles = lines.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("New list").font(.headline)
                Spacer()
                Button(action: cancel) {
                    Text("Cancel").font(.subheadline).frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            TextField("List name", text: $name).font(.title3).focused($focused)
            VStack(alignment: .leading, spacing: 2) {
                Text("Items, one per line (optional)").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $lines).frame(minHeight: 48, maxHeight: 74)
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Create list") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do { try await JotringAccount.shared.createList(id: request, name: clean, titles: titles); saved(clean) }
                        catch { self.error = error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled(clean.isEmpty || clean.utf16.count > 80 || titles.count > 100 || titles.contains { $0.utf16.count > 240 })
            }
        }.padding(20).disabled(busy).interactiveDismissDisabled(busy)
            .modifier(QuickEntryHeight(height: error == nil ? 230 : 275))
            .onAppear { focused = true }
            .onChange(of: name) { _ in request = UUID(); error = nil }
            .onChange(of: lines) { _ in request = UUID(); error = nil }
    }
}
