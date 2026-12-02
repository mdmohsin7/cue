import SwiftUI
import AppKit

struct RingRecallPacket: Decodable {
    let type: String
    let id: String
    let query: String
    let answer: String
    let sources: [RecallSource]
    let field: UUID
    let canConfirm: Bool?
    let pressedAt: Double
}

private final class RingInsertOffer: ObservableObject {
    let ticket = UUID()
    let until = Date().addingTimeInterval(30)
    @Published var available = true
    @Published var focusChanged = false
}

final class DeskRecallPreview {
    private var panel: NSPanel?

    private var offer: RingInsertOffer?
    private var insertOffered: (() -> Bool)?

    func confirm(_ ticket: UUID) -> String {
        guard let offer, let insertOffered, panel?.isVisible == true, offer.ticket == ticket,
              offer.available, Date() <= offer.until else { return "inactive" }
        offer.available = false
        guard insertOffered() else { offer.focusChanged = true; return "focusChanged" }
        close()
        return "inserted"
    }

    func close() {
        offer = nil
        insertOffered = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func show(query: String, answer: String, sources: [RecallSource], sourceURL: @escaping (String) -> URL? = { _ in nil }, sourceImage: @escaping (String) async throws -> Data = { _ in throw URLError(.fileDoesNotExist) }, pickField: Bool, canConfirm: Bool, insert: @escaping () -> Bool) -> UUID? {
        close()
        let offer = RingInsertOffer()
        offer.available = canConfirm && !sources.isEmpty && !pickField
        self.offer = offer
        insertOffered = insert
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 372, height: 255),
                             styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Recall"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isFloatingPanel = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: RecallPanelContent(query: query, answer: answer, sources: sources, sourceURL: sourceURL, sourceImage: sourceImage, pickField: pickField, offer: offer,
            insert: insert, dismiss: { [weak self] in self?.close() }))
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            window.setFrameTopLeftPoint(NSPoint(x: frame.maxX - window.frame.width - 16, y: frame.maxY - 16))
        }
        panel = window
        window.orderFrontRegardless()
        return offer.available ? offer.ticket : nil
    }
}

private struct RecallPanelContent: View {
    let query: String
    let answer: String
    let sources: [RecallSource]
    let sourceURL: (String) -> URL?
    let sourceImage: (String) async throws -> Data
    let pickField: Bool
    @ObservedObject var offer: RingInsertOffer
    let insert: () -> Bool
    let dismiss: () -> Void
    @State private var error = false
    @State private var showSources = false
    @State private var viewing: RecallSource?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Recall", systemImage: "text.magnifyingglass").font(.headline)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark").frame(width: 24, height: 24) }.buttonStyle(DeskRowStyle()).accessibilityLabel("Dismiss")
            }
            Text(query).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(answer)
                    if !sources.isEmpty {
                        DisclosureGroup("Source notes (\(sources.count))", isExpanded: $showSources) {
                            ForEach(sources) { source in
                                Text(source.text).font(.caption).padding(.vertical, 3)
                                if source.id.hasPrefix("saved-image-") {
                                    Button("View saved screenshot") { viewing = source }.deskPointer()
                                }
                                if let url = sourceURL(source.id) { Link("Open original", destination: url) }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if offer.available {
                Text("Click your ring to insert").font(.caption).foregroundStyle(.secondary)
                    .task {
                        try? await Task.sleep(nanoseconds: UInt64(max(0, offer.until.timeIntervalSinceNow) * 1e9))
                        if !Task.isCancelled { offer.available = false }
                    }
            }
            if (error || offer.focusChanged || pickField) && !sources.isEmpty {
                Text(pickField ? "Click a text field, then choose Insert." : "Focus changed. Copy the answer to paste it elsewhere.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(answer, forType: .string); dismiss() }.deskPointer()
                Spacer()
                if !sources.isEmpty {
                    Button("Insert") { if insert() { dismiss() } else { error = true } }.buttonStyle(.borderedProminent).deskPointer()
                }
            }
        }.padding(18)
        .sheet(item: $viewing) { source in
            VStack(alignment: .trailing) {
                Button("Done") { viewing = nil }.deskPointer()
                WindowImagePreview { try await sourceImage(source.id) }
            }.padding().frame(minWidth: 540, minHeight: 320)
        }
    }
}

final class DictationRecoveryPanel {
    private(set) var id: String?
    private var window: NSPanel?
    private var copyText: ((NSPasteboard) -> Bool)?
    private var expiry: DispatchWorkItem?

    func close() {
        expiry?.cancel()
        expiry = nil
        window?.orderOut(nil)
        window = nil
        copyText = nil
        id = nil
    }

    @discardableResult
    func copy(to board: NSPasteboard) -> Bool {
        guard copyText?(board) == true else { return false }
        close()
        return true
    }

    func show(id: String, reason: String, copyText: @escaping (NSPasteboard) -> Bool) {
        close()
        self.id = id
        self.copyText = copyText
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.title = "Dictation saved"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(reason).font(.headline)
                Text("Saved in Recent dictations").font(.callout).foregroundStyle(.secondary)
            }
            Button("Copy") { [weak self] in self?.copy(to: .general) }.deskPointer()
            Button { [weak self] in self?.close() } label: {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }.buttonStyle(DeskRowStyle()).accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .fixedSize())
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        if let frame = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 16, y: frame.maxY - 16))
        }
        window = panel
        panel.orderFrontRegardless()
        let timeout = DispatchWorkItem { [weak self] in self?.close() }
        expiry = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
    }
}
