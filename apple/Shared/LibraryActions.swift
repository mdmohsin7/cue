import SwiftUI

struct NoteSummaryResponse: Decodable { let saved: SavedNoteSummary? }
struct NoteSummaryRequest: Encodable { let id, text: String; let generate: Bool }
struct ManageListRequest: Encodable { let name, action: String; let newName: String? }

struct NoteSummaryPanel: View {
    let text: String
    var cached: SavedNoteSummary?
    let load: (Bool) async throws -> SavedNoteSummary?
    @State private var saved: SavedNoteSummary?
    @State private var working = false
    @State private var error: String?
    @State private var generation = UUID()

    var body: some View {
        let displayed = saved ?? cached
        VStack(alignment: .leading, spacing: 8) {
            if let saved = displayed {
                Text("Summary").font(.headline)
                Text(saved.summary).textSelection(.enabled)
                Button("Copy summary") {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(saved.summary, forType: .string)
                    #else
                    UIPasteboard.general.string = saved.summary
                    #endif
                }.font(.caption)
            }
            if displayed?.sourceText != text && !text.isEmpty {
                Button(displayed == nil ? "Summarize" : "Update summary") {
                    generation = UUID()
                    working = true
                    error = nil
                    Task { @MainActor in
                        defer { working = false }
                        do { saved = try await load(true) } catch { self.error = error.localizedDescription }
                    }
                }.disabled(working)
            }
            if working { ProgressView("Summarizing…").controlSize(.small) }
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .task {
            let read = generation
            do {
                let value = try await load(false)
                if !Task.isCancelled && generation == read { saved = value }
            } catch { /* Generation remains available when a read is offline. */ }
        }
    }
}

protocol SearchableLibraryItem: Identifiable {
    var title: String { get }
    var list: String { get }
    var due_at: Int64? { get }
}
struct LibraryMatches<Item: SearchableLibraryItem>: View {
    let query: String
    let cached: [Item]
    let search: (String) async throws -> [Item]
    let open: (Item) -> Void
    let hasNotes: Bool
    @State private var found: [Item]?
    @State private var completedQuery: String?
    @State private var offline = false

    var body: some View {
        let current = completedQuery == query ? found : nil
        let items = current ?? cached.filter { $0.title.localizedStandardContains(query) || $0.list.localizedStandardContains(query) }
        VStack(alignment: .leading, spacing: 6) {
            ForEach([false, true], id: \.self) { reminders in
                let group = items.filter { ($0.due_at != nil) == reminders }
                if !group.isEmpty {
                    Text(reminders ? "Reminders" : "List items").font(.headline).padding(.top, 12)
                    ForEach(group) { item in
                        Button { open(item) } label: {
                            HStack {
                                Image(systemName: reminders ? "bell" : "checklist").foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(item.title)
                                    if let due = item.due_at {
                                        Text(Date(timeIntervalSince1970: Double(due) / 1000).formatted()).font(.caption).foregroundStyle(.secondary)
                                    } else { Text(item.list).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                            }.padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            if current != nil && items.isEmpty && !hasNotes { Text("No matches").foregroundStyle(.secondary) }
            if offline { Text("Showing downloaded items").font(.caption).foregroundStyle(.secondary) }
        }.task(id: query) {
            found = nil; offline = false
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
                let matches = try await search(query)
                if !Task.isCancelled { completedQuery = query; found = matches }
            } catch { if !Task.isCancelled { offline = true } }
        }
    }
}

struct RenameLibraryList: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    let save: (String) async throws -> Void
    @State private var draft: String
    @State private var issue: String?
    @State private var saving = false
    init(name: String, save: @escaping (String) async throws -> Void) {
        self.name = name; self.save = save; _draft = State(initialValue: name)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename list").font(.headline)
            TextField("List name", text: $draft).textFieldStyle(.roundedBorder)
            if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    saving = true
                    Task {
                        do { try await save(draft); dismiss() }
                        catch { issue = error.localizedDescription; saving = false }
                    }
                }.disabled(saving || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.count > 80)
            }
        }.padding(20)
        #if os(iOS)
        .modifier(CompactListSheet())
        #else
        .frame(minWidth: 320)
        #endif
    }
}

#if os(iOS)
private struct CompactListSheet: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16.0, *) { content.presentationDetents([.height(190)]) } else { content }
    }
}
#endif
