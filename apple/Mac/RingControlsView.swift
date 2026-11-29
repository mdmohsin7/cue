import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct ActionEditorItem: Identifiable {
    let id = UUID()
    let app: String
    let name: String
    var existing: RingAction?
}

struct RingControlsView: View {
    @ObservedObject var controls: RingControls
    @ObservedObject var inbox: Inbox
    let pair: () -> Void
    @State private var editor: ActionEditorItem?

    @State private var showingOptions = false

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier {
            editor = .init(app: id, name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    DeskTitle("Ring controls")
                    Spacer()
                    Button { showingOptions.toggle() } label: {
                        Image(systemName: "slider.horizontal.3").frame(width: 19)
                    }
                    .buttonStyle(DeskActionButton()).accessibilityLabel("Ring preferences").help("Ring preferences")
                    .popover(isPresented: $showingOptions) { preferences }
                }
                device
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "bookmark").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Save for later").font(.headline)
                        Text("Selected text is saved as a passage. With no selection, the window image syncs to your notebook and is analyzed for Recall. With multiple actions, double-tap to open the list, tap to move, then double-tap to run.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        MacScreenRecordingAccess().font(.callout).buttonStyle(.link)
                    }
                }
                Divider()
                HStack {
                    Text("App actions").font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(action: chooseApp) { Label("Add app", systemImage: "plus") }
                        .buttonStyle(DeskActionButton(prominent: true))
                }.padding(.top, 6)
                if controls.bindings.isEmpty {
                    Text("Add an app to customize its ring actions.").foregroundStyle(.secondary)
                }
                ForEach(controls.bindings) { binding in
                    let group = controls.actions(for: binding.id, name: binding.appName)
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 8) {
                            AppActionIcon(id: group.id, size: 28)
                            Text(group.appName).font(.headline)
                            Spacer()
                            Button { editor = .init(app: group.id, name: group.appName) } label: {
                                Label("Add action", systemImage: "plus")
                            }.buttonStyle(DeskRowStyle()).foregroundStyle(IndexStyle.muted)
                        }.padding(.horizontal, 2).padding(.vertical, 4)
                        VStack(spacing: 0) {
                            ForEach(group.actions) { action in
                                let stored = binding.actions.contains { $0.id == action.id }
                                HStack(spacing: 10) {
                                    Button { editor = .init(app: group.id, name: group.appName, existing: action) } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: action.kind.icon).frame(width: 28, height: 28).foregroundStyle(.secondary)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(action.kind.title).font(.body.weight(.medium)).lineLimit(2)
                                                Text(action.kind.typeName).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if group.tripleTap == action.id { Text("Triple-tap").font(.caption).foregroundStyle(.secondary) }
                                            if group.actions.first?.id == action.id { Text(group.actions.count == 1 ? "Double-tap" : "First").font(.caption).foregroundStyle(.secondary) }
                                        }.padding(.horizontal, 6).padding(.vertical, 7).contentShape(Rectangle())
                                    }.buttonStyle(DeskRowStyle()).disabled(!stored).help(stored ? "Edit " + action.kind.title : "Available in every app")
                                    Menu {
                                        if stored { Button("Edit…") { editor = .init(app: group.id, name: group.appName, existing: action) } }
                                        Button(group.tripleTap == action.id ? "Clear triple-tap" : "Assign to triple-tap") {
                                            controls.setTripleTap(group.id, action: group.tripleTap == action.id ? nil : action.id)
                                        }
                                        if group.actions.first?.id != action.id {
                                            Button("Make first action") {
                                                if !stored { controls.save(app: group.id, name: group.appName, action: action) }
                                                controls.makeFirst(group.id, action: action.id)
                                            }
                                        }
                                        if stored { Button("Remove", role: .destructive) { controls.remove(group.id, action: action.id) } }
                                    } label: { Image(systemName: "ellipsis") }
                                    .menuStyle(.borderlessButton).deskPointer().menuIndicator(.hidden).fixedSize().accessibilityLabel("Options for " + action.kind.title)
                                }.padding(.leading, 6).padding(.trailing, 14).padding(.vertical, 4)
                                if action.id != group.actions.last?.id { Divider().padding(.leading, 42) }
                            }
                        }.modifier(ActionSurface())
                    }
                }
                if !inbox.accessibilityGranted {
                    HStack {
                        Label("Accessibility for shortcuts and selected text", systemImage: "accessibility")
                            .foregroundStyle(.secondary)
                        Spacer()
                        MacAccessibilityButton().buttonStyle(.link).deskPointer()
                    }.font(.callout)
                }
                if !controls.feedback.isEmpty { Text(controls.feedback).foregroundStyle(.secondary).textSelection(.enabled) }
            }.padding(DeskStyle.inset).frame(maxWidth: DeskStyle.column, alignment: .leading).frame(maxWidth: .infinity)
        }
        .sheet(item: $editor) { item in
            RingActionEditor(item: item) { kind in
                controls.save(app: item.app, name: item.name, action: .init(id: item.existing?.id ?? UUID(), kind: kind))
                editor = nil
            }
        }
    }
    private var device: some View {
        HStack(spacing: 13) {
            if let url = Bundle.main.url(forResource: "ring", withExtension: "png"),
               let ring = NSImage(contentsOf: url) {
                Image(nsImage: ring).resizable().scaledToFit()
                    .frame(width: 34, height: 40).padding(9)
                    .background(DeskStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Index 01").font(.headline)
                TimelineView(.periodic(from: .now, by: 5)) { tick in
                    let online = inbox.connectedPhones(at: tick.date)
                    if !inbox.phones.contains(where: { $0.disconnectedAt == nil }) {
                        Button("Pair the ring’s phone…", action: pair).buttonStyle(.link).deskPointer()
                    } else if online.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Phone offline").font(.subheadline.weight(.medium))
                            Text("Open Jotring on the same Wi-Fi.").font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(online) { contact in
                            Label(contact.phone.name + (contact.ringControlsEnabled == true ? " · Ready" :
                                " · Enable Mac ring controls"), systemImage: "iphone")
                                .font(.callout)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Ring preferences").font(.headline)
            Toggle("Show edge control", isOn: $controls.showsEdge).deskPointer()
            Divider()
            Toggle("Claude Code approvals", isOn: $controls.approvalsEnabled).deskPointer()
            if controls.approvalsEnabled {
                Text("Add the hook to Claude Code. Double-click to deny a request or triple-click to allow it once.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Copy hook settings") { controls.copyHookSettings() }.deskPointer()
            }
        }.toggleStyle(.switch).tint(IndexStyle.toggleOn).padding(18).frame(width: 290)
    }

}

private struct ActionSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.background(DeskStyle.surface, in: RoundedRectangle(cornerRadius: 12))
    }
}

private extension RingActionKind {
    var typeName: String {
        switch self {
        case .preset: return "Built-in action"
        case .keyboard: return "Keyboard shortcut"
        case .script: return "AppleScript"
        case .appleShortcut: return "Apple Shortcut"
        }
    }
}

private enum ActionType: String, CaseIterable {
    case preset = "Built-in", key = "Keyboard", script = "Custom script", shortcut = "Apple Shortcut"
    var icon: String {
        switch self { case .preset: return "bolt"; case .key: return "keyboard"; case .script: return "curlybraces"; case .shortcut: return "square.stack.3d.up" }
    }
}

private struct RingActionEditor: View {
    let item: ActionEditorItem
    let save: (RingActionKind) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var type: ActionType = .preset
    @State private var preset: RingPreset
    @State private var key: RingKey?
    @State private var capturing = false
    @State private var shortcut = ""
    @State private var shortcuts: [String] = []
    @State private var title = ""
    @State private var prompt = ""
    @State private var script = ""
    @State private var issue = ""
    @State private var drafting = false
    init(item: ActionEditorItem, save: @escaping (RingActionKind) -> Void) {
        self.item = item
        self.save = save
        _preset = State(initialValue: RingPreset.available(in: item.app)[0])
        switch item.existing?.kind {
        case .preset(let value): _preset = State(initialValue: value)
        case .keyboard(let value): _type = State(initialValue: .key); _key = State(initialValue: value)
        case .appleShortcut(let value): _type = State(initialValue: .shortcut); _shortcut = State(initialValue: value)
        case .script(let name, let source): _type = State(initialValue: .script); _title = State(initialValue: name); _script = State(initialValue: source)
        case nil: break
        }
    }
    private var action: RingActionKind? {
        switch type {
        case .preset: return .preset(preset)
        case .key: return key.map { .keyboard($0) }
        case .shortcut:
            let name = shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : .appleShortcut(name)
        case .script:
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty || script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .script(title: name, source: script)
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AppActionIcon(id: item.app, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.existing == nil ? "Add action" : "Edit action").font(.system(size: 20, weight: .semibold))
                    Text(item.name).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(ActionType.allCases, id: \.self) { choice in
                        Button { type = choice } label: {
                            HStack(spacing: 8) {
                                Image(systemName: choice.icon).frame(width: 17)
                                Text(choice.rawValue).fixedSize(horizontal: true, vertical: false)
                                Spacer(minLength: 0)
                            }.font(.system(size: 12, weight: choice == type ? .semibold : .regular))
                            .padding(.horizontal, 8).frame(height: 32)
                            .highlightedRow(choice == type)
                            .contentShape(Rectangle())
                        }.buttonStyle(DeskRowStyle()).accessibilityAddTraits(choice == type ? .isSelected : []).disabled(drafting)
                    }
                }.padding(8).frame(width: 164).frame(maxHeight: .infinity, alignment: .top)
                .background(DeskStyle.sidebar)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        editorFields
                        if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }
            }.frame(height: type == .script ? 318 : 212)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.deskPointer().keyboardShortcut(.cancelAction)
                Button("Save action", action: commit).buttonStyle(DeskActionButton(prominent: true)).keyboardShortcut(.defaultAction)
                    .disabled(action == nil || capturing || drafting)
            }.controlSize(.large).padding(.horizontal, 18).padding(.vertical, 10)
        }.background(DeskStyle.page).frame(width: 558).onChange(of: type) { _ in capturing = false; issue = "" }
    }

    @ViewBuilder private var editorFields: some View {
            switch type {
            case .preset:
                Text("Choose an action").font(.headline)
                VStack(spacing: 0) {
                    ForEach(RingPreset.available(in: item.app), id: \.self) { value in
                        Button { preset = value } label: {
                            HStack {
                                Text(value.rawValue); Spacer()
                                if value == preset { Image(systemName: "checkmark").foregroundStyle(IndexStyle.accent) }
                            }.padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(DeskRowStyle()).accessibilityAddTraits(value == preset ? .isSelected : [])
                    }
                }.modifier(ActionSurface())
            case .key:
                Text("Keyboard shortcut").font(.headline)
                Button(capturing ? "Press a shortcut…  (Esc to cancel)" : key?.label ?? "Record a keyboard shortcut") {
                    capturing.toggle()
                }.deskPointer().background {
                    if capturing {
                        KeyCapture { value in
                            if let value { key = value }
                            capturing = false
                        }
                    }
                }
                Text("Use the same keys you would press in " + item.name + ".").font(.callout).foregroundStyle(.secondary)
            case .shortcut:
                HStack {
                    TextField("Apple Shortcut name", text: $shortcut)
                    if !shortcuts.isEmpty {
                        Menu("Choose…") { ForEach(shortcuts, id: \.self) { s in Button(s) { shortcut = s } } }.deskPointer().fixedSize()
                    }
                }.task {
                    let list = try? await ActionProgram.output(URL(fileURLWithPath: "/usr/bin/shortcuts"), ["list"])
                    shortcuts = Array(Set(list?.components(separatedBy: .newlines).filter { !$0.isEmpty } ?? [])).sorted()
                }
            case .script:
                Text("Action name").font(.headline)
                TextField("Name this action", text: $title).textFieldStyle(.roundedBorder)
                HStack {
                    TextField("Describe the action", text: $prompt).disabled(drafting)
                    Button(drafting ? "Drafting…" : "Draft with Claude") {
                        drafting = true; issue = ""
                        Task { @MainActor in
                            defer { drafting = false }
                            do { script = try await ActionProgram.draft(for: item.app, prompt: prompt) }
                            catch { issue = error.localizedDescription }
                        }
                    }.deskPointer().disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || drafting)
                }
                Label("AppleScript", systemImage: "curlybraces").font(.callout.weight(.semibold))
                TextEditor(text: $script).font(.system(size: 12, design: .monospaced)).scrollContentBackground(.hidden).padding(7).frame(height: 98)
                    .disabled(drafting).modifier(ActionSurface())
                Text("Review before saving. This script runs with your Mac permissions.")
                    .font(.callout).foregroundStyle(.secondary)
            }
    }
    private func commit() {
        guard let action else { return }
        if case .script(_, let source) = action {
            var error: NSDictionary?
            guard NSAppleScript(source: source)?.compileAndReturnError(&error) == true else {
                issue = error?[NSAppleScript.errorMessage] as? String ?? "Check the AppleScript syntax."
                return
            }
        }
        save(action)
    }
}

private struct KeyCapture: NSViewRepresentable {
    let finish: (RingKey?) -> Void
    final class CaptureView: NSView {
        var finish: ((RingKey?) -> Void)?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow, event.window === window else { return event }
                if event.keyCode == 53 { self.finish?(nil) }
                else if let key = RingKey(event: event) { self.finish?(key) }
                return nil
            }
        }
        func removeMonitor() { if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil } }
        deinit { removeMonitor() }
    }
    func makeNSView(context: Context) -> CaptureView { let v = CaptureView(); v.finish = finish; return v }
    func updateNSView(_ view: CaptureView, context: Context) { view.finish = finish }
    static func dismantleNSView(_ view: CaptureView, coordinator: ()) { view.removeMonitor() }
}
