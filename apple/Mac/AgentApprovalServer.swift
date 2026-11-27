import AppKit
import Network
import SwiftUI

private struct PermissionPrompt: Decodable {
    let token: String
    let tool: String
    let input: String
    let cwd: String
}

private struct PermissionCard: View {
    let tool: String
    let input: String
    let cwd: String
    let decide: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Claude Code requests permission", systemImage: "hand.raised").foregroundStyle(.secondary)
            Text(tool).font(.title2.weight(.semibold))
            Text(cwd).font(.caption).textSelection(.enabled)
            ScrollView { Text(input).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading) }
            Divider()
            HStack {
                Button("Deny · 2 clicks") { decide("deny") }
                Button("Use Claude prompt") { decide("defer") }
                Spacer()
                Button("Allow once · 3 clicks") { decide("allow") }
            }
        }.padding(20).frame(width: 440, height: 310)
    }
}

/// Each live connection represents exactly one permission request. Losing it cancels the prompt.
final class AgentApprovalServer {
    var hasRequest: Bool { active != nil }
    var presentationChanged: (() -> Void)?
    var canPresent: () -> Bool = { true }
    private var listener: NWListener?
    private var active: NWConnection?
    private var panel: NSPanel?
    private var shown = Date.distantFuture
    private var closed = Date.distantPast
    private var token = ""
    private let location: URL
    init(location: URL? = nil) {
        self.location = location ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Jotring/AgentHook/endpoint.json")
    }

    func start(report: @escaping (String) -> Void) {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = try NWListener(using: params)
            token = UUID().uuidString + UUID().uuidString
            listener = server
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    guard let port = server.port else { self.stop(); return }
                    do {
                        try FileManager.default.createDirectory(at: self.location.deletingLastPathComponent(),
                            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        let data = try JSONSerialization.data(withJSONObject: ["port": Int(port.rawValue), "token": self.token])
                        try data.write(to: self.location, options: .atomic)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.location.path)
                    } catch { self.stop(); report(error.localizedDescription) }
                case .failed(let error): self.stop(); report(error.localizedDescription)
                default: break
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                guard let self, self.listener === server else { connection.cancel(); return }
                connection.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    if self?.active !== connection { connection.cancel() }
                }
                self.read(connection, into: Data())
            }
            server.start(queue: .main)
        } catch { report(error.localizedDescription) }
    }
    private func read(_ connection: NWConnection, into prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, done, error in
            guard let self, self.listener != nil, let bytes, error == nil else { connection.cancel(); return }
            let buffer = prefix + bytes
            guard buffer.count <= 65536 else { connection.cancel(); return }
            if buffer.last != 10 {
                if done { connection.cancel() } else { self.read(connection, into: buffer) }
                return
            }
            guard let request = try? JSONDecoder().decode(PermissionPrompt.self, from: buffer),
                  request.token == self.token, self.active == nil, self.canPresent(), RingControls.unlocked else { connection.cancel(); return }
            self.active = connection
            self.presentationChanged?()
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                if self?.active === connection { self?.dismiss() }
            }
            self.show(request, connection)
            DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self] in
                if self?.active === connection { self?.dismiss() }
            }
        }
    }
    private func show(_ request: PermissionPrompt, _ connection: NWConnection) {
        let window = NSPanel(contentRect: .init(x: 0, y: 0, width: 440, height: 310),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Jotring"
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: PermissionCard(tool: request.tool, input: request.input, cwd: request.cwd) { [weak self] decision in
            if self?.active === connection { self?.finish(decision) }
        })
        panel = window
        window.center()
        window.orderFrontRegardless()
        shown = Date()
    }
    var promptVisible: Bool { active != nil && panel?.isVisible == true && panel?.occlusionState.contains(.visible) == true }
    func handle(count: Int, released: Date) -> Bool? {
        guard active != nil else { return released <= closed ? false : nil }
        guard [2, 3].contains(count), released >= shown, promptVisible else { return false }
        return finish(count == 3 ? "allow" : "deny")
    }
    @discardableResult private func finish(_ decision: String) -> Bool {
        guard let connection = active, RingControls.unlocked else { dismiss(); return false }
        clear()
        connection.send(content: Data((decision + "\n").utf8), completion: .contentProcessed { _ in connection.cancel() })
        return true
    }
    private func clear() {
        active = nil
        closed = Date()
        panel?.orderOut(nil)
        panel = nil
        presentationChanged?()
    }
    func dismiss() { let connection = active; clear(); connection?.cancel() }
    func stop() {
        dismiss()
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        if let data = try? Data(contentsOf: location),
           let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           value["token"] as? String == token { try? FileManager.default.removeItem(at: location) }
        token = ""
    }
}
