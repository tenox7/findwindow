import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

// The hotkey: Command-Shift-Y. Change it here.
private let hotKeyCode = UInt32(kVK_ANSI_Y)
private let hotKeyModifiers = UInt32(cmdKey | shiftKey)
private let hotKeyLabel = "⌘⇧Y"

@main
enum Main {
    @MainActor static func main() {
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.accessory) // no Dock icon
        NSApplication.shared.run()
    }
}

// MARK: - State

@MainActor
final class Model: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { selected = 0; update() } } }
    @Published private(set) var matches: [Window] = []
    @Published private(set) var loading = false
    @Published var selected = 0
    var onPick: (Window) -> Void = { _ in }

    private var windows: [Window] = []
    private var enterPressed = false
    private var session = 0

    func start() {
        session += 1
        let session = session
        (windows, matches, selected, enterPressed, loading) = ([], [], 0, false, true)
        query = ""
        DispatchQueue.global(qos: .userInteractive).async {
            // First the fast list, then the full list.
            for full in [false, true] {
                let list = listWindows(otherSpaces: full)
                DispatchQueue.main.async { self.loaded(list, full: full, session: session) }
            }
        }
    }

    func stop() {
        session += 1
        (windows, matches) = ([], [])
    }

    private func loaded(_ list: [Window], full: Bool, session: Int) {
        guard session == self.session else { return }
        let picked = selected > 0 && selected < matches.count ? matches[selected].id : nil
        windows = list
        loading = !full
        update()
        selected = matches.firstIndex { $0.id == picked } ?? 0
        if enterPressed { enter() }
    }

    private func update() { matches = search(query, in: windows) }

    func move(_ step: Int) {
        if !matches.isEmpty { selected = (selected + step + matches.count) % matches.count }
    }

    func enter() {
        if matches.indices.contains(selected) { onPick(matches[selected]) } else { enterPressed = loading }
    }
}

// MARK: - View

struct FinderView: View {
    @ObservedObject var model: Model
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Window name", text: $model.query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .onSubmit(model.enter)
            }
            .font(.system(size: 26))
            .padding(18)
            Divider()
            if model.matches.isEmpty {
                Text(model.loading ? "" : "No window found")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
        }
        .frame(width: 760, height: 480)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .onAppear { focused = true }
    }

    private var list: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(model.matches.enumerated()), id: \.element.id) { i, window in
                        Row(window: window, selected: i == model.selected)
                            .onTapGesture { model.onPick(window) }
                    }
                }
                .padding(8)
            }
            .onChange(of: model.selected) {
                if model.matches.indices.contains(model.selected) { scroll.scrollTo(model.matches[model.selected].id) }
            }
        }
    }
}

private struct Row: View {
    let window: Window
    let selected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: window.app.icon ?? NSImage()).resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(window.title).font(.system(size: 16, weight: .medium)).lineLimit(1)
                Text(window.appName).font(.system(size: 12)).opacity(0.7)
            }
            Spacer()
            if let badge = window.badge { Text(badge).font(.system(size: 12)).opacity(0.7) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(selected ? Color.white : Color.primary)
        .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
    }
}

// MARK: - Panel

final class Panel: NSPanel {
    var onKey: (Int) -> Bool = { _ in false }

    override var canBecomeKey: Bool { true } // a borderless panel refuses keys without this

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKey(Int(event.keyCode)) { return }
        super.sendEvent(event)
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let model = Model()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleStartAtLogin), keyEquivalent: "")
    private let watcher = WindowWatcher()
    private lazy var panel = makePanel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.onPick = { [weak self] window in
            self?.hide()
            DispatchQueue.global(qos: .userInteractive).async { focus(window) }
        }
        let hotKeyWorks = registerHotKey()
        makeMenus(hotKeyWorks: hotKeyWorks)
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        watcher.start()
    }

    private func makeMenus(hotKeyWorks: Bool) {
        statusItem.button?.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "FindWindow")
        let menu = NSMenu()
        let label = hotKeyWorks ? hotKeyLabel : "\(hotKeyLabel) is in use"
        menu.addItem(withTitle: "Find Window…   \(label)", action: #selector(show), keyEquivalent: "").target = self
        menu.addItem(.separator())
        loginItem.target = self
        menu.addItem(loginItem)
        menu.delegate = self
        menu.addItem(withTitle: "Quit FindWindow", action: #selector(NSApplication.terminate), keyEquivalent: "")
        statusItem.menu = menu

        // Never visible, but copy and paste in the search box need it.
        let edit = NSMenu()
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")
        let main = NSMenu()
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = main
    }

    /// The user can also change this in System Settings, so read it each time the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleStartAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            // The user set it to off in System Settings: only the user can set it to on there.
            if service.status == .requiresApproval { return SMAppService.openSystemSettingsLoginItems() }
            NSApp.activate()
            NSApp.presentError(error)
        }
    }

    private func registerHotKey() -> Bool {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, delegate in
            let delegate = Unmanaged<AppDelegate>.fromOpaque(delegate!).takeUnretainedValue()
            MainActor.assumeIsolated { delegate.panel.isVisible ? delegate.hide() : delegate.show() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), nil)
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x4677_696E, id: 1) // "Fwin"
        return RegisterEventHotKey(hotKeyCode, hotKeyModifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr
    }

    private func makePanel() -> Panel {
        let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onKey = { [weak self] key in
            switch key {
            case kVK_Escape: self?.hide()
            case kVK_UpArrow: self?.model.move(-1)
            case kVK_DownArrow: self?.model.move(1)
            default: return false
            }
            return true
        }
        return panel
    }

    @objc private func show() {
        guard AXIsProcessTrusted() else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            return
        }
        model.start()
        watcher.refresh() // the permission can be newer than the last refresh
        let view = NSHostingView(rootView: FinderView(model: model)) // new view each time, so the cursor is in the box
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.minY + (area.height - size.height) * 0.7))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func hide() {
        panel.orderOut(nil)
        model.stop()
    }

    func windowDidResignKey(_ notification: Notification) {
        if panel.isVisible { hide() }
    }
}
