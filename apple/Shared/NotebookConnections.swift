import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct NotebookConnectionsState: Decodable {
    let connected: [String]
    let pending: [String]
    let code: String?
}

struct NotebookConnections: View {
    let origin: URL
    let request: (String, String?) async throws -> NotebookConnectionsState
    @State private var connected: [String] = []
    @Environment(\.scenePhase) private var phase
    @State private var pending: [String] = []
    @State private var issuedFor: String?
    @State private var code: String?
    @State private var busy = false
    @State private var issue: String?
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("AI connections").font(.headline)
            Text("Add Jotring as a remote MCP connector in Claude or ChatGPT using this URL. Choose automatic registration if asked.").font(.subheadline)
            Button(copied == "url" ? "URL copied" : "Copy connector URL") {
                copy(origin.appendingPathComponent("mcp").absoluteString, kind: "url")
            }
            Divider()
            Text("When the connector opens Jotring’s approval page, paste a code for that app to allow it to read your notes, lists and reminders.").font(.subheadline)
            ForEach(["Claude", "ChatGPT"], id: \.self) { provider in
                HStack {
                    VStack(alignment: .leading) {
                        Text(provider)
                        if pending.contains(provider) { Text("Awaiting approval").font(.caption).foregroundStyle(.secondary) }
                        else if connected.contains(provider) { Text("Connected").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if connected.contains(provider) || pending.contains(provider) {
                        Button("Disconnect", role: .destructive) { perform("disconnect", provider) }
                    }
                    Button("Get code") { perform("connect", provider) }
                }
                if let code, issuedFor == provider {
                    Button(copied == provider ? "Code copied" : "Copy one-time code") { copy(code, kind: provider) }
                    Text("Expires in 10 minutes. Paste it only on your Jotring approval page.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let issue { Text(issue).font(.callout).foregroundStyle(.secondary) }
        }
        .disabled(busy)
         .task(id: phase) {
            if phase == .active { await update("list", nil) }
        }
        .task(id: pending) {
            guard !pending.isEmpty else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                if phase == .active && !busy { await update("list", nil) }
            }
        }
    }

    private func perform(_ action: String, _ provider: String) {
        guard !busy else { return }
        Task { await update(action, provider) }
    }

    @MainActor private func update(_ action: String, _ provider: String?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let snapshot = try await request(action, provider)
            try Task.checkCancellation()
            connected = snapshot.connected
            pending = snapshot.pending
            if let provider = issuedFor, !pending.contains(provider) { code = nil; issuedFor = nil }
            issue = nil
            if action != "list" {
                copied = nil
                code = snapshot.code
                issuedFor = code == nil ? nil : provider
            }
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }

    private func copy(_ value: String, kind: String) {
        #if os(macOS)
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(value, forType: .string)
        if kind != "url" { board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) }
        #else
        if kind == "url" { UIPasteboard.general.string = value }
        else { UIPasteboard.general.setItems([["public.utf8-plain-text": value]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)]) }
        #endif
        copied = kind
    }
}
