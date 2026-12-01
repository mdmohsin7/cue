import SwiftUI

struct ChatHistoryPage: Decodable {
    let turns: [ChatTurn]
    let older_before: Int64?
}

protocol PagedConversation {
    var turns: [ChatTurn] { get set }
    var older_before: Int64? { get set }
    var expandedHistory: Bool? { get set }
}

extension PagedConversation {
    mutating func prepend(_ page: ChatHistoryPage) {
        let visible = Set(turns.map(\.id))
        turns.insert(contentsOf: page.turns.filter { !visible.contains($0.id) }, at: 0)
        older_before = page.older_before
        expandedHistory = true
    }

    mutating func keepHistory(from previous: Self) {
        // If all 40 recent turns changed, page from the new boundary to avoid leaving an invisible gap.
        guard previous.expandedHistory == true, let first = turns.first,
              let overlap = previous.turns.firstIndex(where: { $0.id == first.id }) else { return }
        turns.insert(contentsOf: previous.turns[..<overlap], at: 0)
        older_before = previous.older_before
        expandedHistory = true
    }
}

struct EarlierMessages: View {
    let automatic: Bool
    let load: () async throws -> Void
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        Button(action: fetch) {
            HStack {
                if loading { ProgressView().controlSize(.small) }
                Text(failed ? "Retry loading earlier messages" : "Earlier messages")
            }
        }
        .buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
        .disabled(loading).frame(maxWidth: .infinity).padding(.vertical, 8)
        .onAppear { if automatic && !failed { fetch() } }
    }

    private func fetch() {
        guard !loading else { return }
        loading = true
        Task { @MainActor in
            defer { loading = false }
            do { try await load(); failed = false }
            catch is CancellationError { }
            catch { failed = true }
        }
    }
}
