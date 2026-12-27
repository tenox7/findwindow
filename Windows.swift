import AppKit
import ApplicationServices

// Private macOS calls. The public API cannot see or focus windows on other Spaces.
@_silgen_name("_AXUIElementGetWindow")
private func AXGetWindowID(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError
@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func AXCreateWithToken(_ token: CFData) -> Unmanaged<AXUIElement>?
@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> Int32
@_silgen_name("CGSCopySpacesForWindows")
private func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ ids: CFArray) -> Unmanaged<CFArray>?
@_silgen_name("GetProcessForPID")
private func GetPSN(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
@_silgen_name("_SLPSSetFrontProcessWithOptions")
private func SLPSSetFront(_ psn: UnsafeMutablePointer<ProcessSerialNumber>, _ id: CGWindowID, _ mode: UInt32) -> CGError
@_silgen_name("SLPSPostEventRecordTo")
private func SLPSPostEvent(_ psn: UnsafeMutablePointer<ProcessSerialNumber>, _ bytes: UnsafePointer<UInt8>) -> CGError

struct Window: Identifiable, @unchecked Sendable {
    let id: Int
    let windowID: CGWindowID
    let element: AXUIElement
    let tab: Int? // set for a background tab: its place in the tab bar
    let app: NSRunningApplication
    let appName: String
    let title: String
    let badge: String?
}

// MARK: - List

/// All windows of all normal apps, newest first, but the current window last.
/// Slow apps can block it, so call it off the main thread.
/// `otherSpaces` adds windows on other Spaces. It is slower.
func listWindows(otherSpaces: Bool) -> [Window] {
    let onScreen = cgWindows(.optionOnScreenOnly).map(\.id) // front to back
    let rank = Dictionary(onScreen.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    let everything = otherSpaces ? cgWindows(.optionAll) : []
    if otherSpaces { cache.prune(keep: Set(everything.map(\.id))) }
    let byApp = Dictionary(grouping: everything, by: \.pid)

    let me = ProcessInfo.processInfo.processIdentifier
    let apps = NSWorkspace.shared.runningApplications.filter {
        $0.activationPolicy == .regular && $0.processIdentifier != me
    }
    var perApp = [[Window]](repeating: [], count: apps.count)
    perApp.withUnsafeMutableBufferPointer { slots in
        nonisolated(unsafe) let slots = slots
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            slots[i] = windows(of: apps[i], ids: byApp[apps[i].processIdentifier]?.map(\.id) ?? [])
        }
    }
    var all = perApp.joined().enumerated()
        .sorted { (rank[$0.element.windowID] ?? .max, $0.offset) < (rank[$1.element.windowID] ?? .max, $1.offset) }
        .map(\.element)
    if all.first?.app == NSWorkspace.shared.frontmostApplication { all.append(all.removeFirst()) }
    return all
}

/// Normal windows that the window server knows, front to back. Needs no permission, but has no titles.
private func cgWindows(_ option: CGWindowListOption) -> [(id: CGWindowID, pid: pid_t)] {
    let info = CGWindowListCopyWindowInfo([option, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return info.compactMap {
        guard $0[kCGWindowLayer as String] as? Int == 0,
              let id = $0[kCGWindowNumber as String] as? CGWindowID,
              let pid = $0[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        return (id, pid)
    }
}

private func windows(of app: NSRunningApplication, ids: [CGWindowID]) -> [Window] {
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(axApp, 0.5)
    guard let list = attribute(kAXWindowsAttribute, of: axApp) as? [AXUIElement] else { return [] }

    var elements: [CGWindowID: AXUIElement] = [:]
    var order: [CGWindowID] = []
    for element in list {
        guard let id = cache.store(element), elements[id] == nil else { continue }
        elements[id] = element
        order.append(id)
    }
    // The normal list has only the current Space. Get the rest from the cache, then search.
    let missing = ids.filter { elements[$0] == nil && isOnASpace($0) }
    var found = cache.elements(for: missing)
    let unknown = cache.takeUnsearched(missing.filter { found[$0] == nil })
    if !unknown.isEmpty {
        for (id, element) in searchElements(pid: app.processIdentifier, ids: unknown) {
            _ = cache.store(element)
            found[id] = element
        }
    }
    order += found.keys.sorted(by: >)
    elements.merge(found) { old, _ in old }

    let appName = app.localizedName ?? "?"
    return order.flatMap { id -> [Window] in
        let element = elements[id]!
        let subrole = attribute(kAXSubroleAttribute, of: element) as? String
        guard subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole || found[id] == nil else { return [] }
        let title = attribute(kAXTitleAttribute, of: element) as? String ?? ""
        let minimized = attribute(kAXMinimizedAttribute, of: element) as? Bool ?? false
        let badge = app.isHidden ? "Hidden" : minimized ? "Minimized" : found[id] != nil ? "Other Space" : nil
        let window = Window(id: Int(id) << 16, windowID: id, element: element, tab: nil, app: app, appName: appName,
                            title: title.isEmpty ? appName : title, badge: badge)
        let tabs = backgroundTabs(of: element).map { tab in
            Window(id: window.id + tab.index + 1, windowID: id, element: element, tab: tab.index, app: app, appName: appName,
                   title: tab.title, badge: badge ?? "Tab")
        }
        return [window] + tabs
    }
}

/// Tabs that macOS makes, as in Terminal and Finder. Browsers draw their own tabs: those are not here.
private func tabButtons(of window: AXUIElement) -> [AXUIElement] {
    let children = attribute(kAXChildrenAttribute, of: window) as? [AXUIElement] ?? []
    guard let group = children.first(where: { attribute(kAXRoleAttribute, of: $0) as? String == kAXTabGroupRole }) else { return [] }
    return attribute(kAXTabsAttribute, of: group) as? [AXUIElement] ?? []
}

private func backgroundTabs(of window: AXUIElement) -> [(index: Int, title: String)] {
    tabButtons(of: window).enumerated().compactMap { index, button in
        guard attribute(kAXValueAttribute, of: button) as? Int == 0,
              let title = attribute(kAXTitleAttribute, of: button) as? String, !title.isEmpty else { return nil }
        return (index, title)
    }
}

private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

/// False for the many invisible helper windows that apps keep.
private func isOnASpace(_ id: CGWindowID) -> Bool {
    let spaces = CGSCopySpacesForWindows(CGSMainConnectionID(), 7, [id] as CFArray)?.takeRetainedValue() as? [Any]
    return spaces?.isEmpty == false
}

/// Tries element numbers one by one until it finds the windows. macOS has no call for this.
private func searchElements(pid: pid_t, ids: Set<CGWindowID>) -> [CGWindowID: AXUIElement] {
    var found: [CGWindowID: AXUIElement] = [:]
    let deadline = Date(timeIntervalSinceNow: 0.5)
    var token = Data(count: 20)
    token.withUnsafeMutableBytes {
        $0.storeBytes(of: pid, toByteOffset: 0, as: Int32.self)
        $0.storeBytes(of: 0x636f_636f, toByteOffset: 8, as: Int32.self) // "coco"
    }
    for number in UInt64(0)..<10_000 {
        if found.count == ids.count || Date() > deadline { break }
        token.withUnsafeMutableBytes { $0.storeBytes(of: number, toByteOffset: 12, as: UInt64.self) }
        guard let element = AXCreateWithToken(token as CFData)?.takeRetainedValue(),
              attribute(kAXRoleAttribute, of: element) as? String == kAXWindowRole else { continue }
        var id: CGWindowID = 0
        if AXGetWindowID(element, &id) == .success, ids.contains(id) { found[id] = element }
    }
    return found
}

// MARK: - Cache

private let cache = WindowCache()

/// Remembers each window that was seen. macOS does not list windows on other Spaces,
/// and searchElements() finds only windows that some tool listed before.
private final class WindowCache: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [CGWindowID: AXUIElement] = [:]
    private var searched: Set<CGWindowID> = []

    func store(_ element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard AXGetWindowID(element, &id) == .success else { return nil }
        lock.withLock { known[id] = element }
        return id
    }

    func elements(for ids: [CGWindowID]) -> [CGWindowID: AXUIElement] {
        lock.withLock { known.filter { ids.contains($0.key) } }
    }

    /// Each window is searched one time only, because the search is slow.
    func takeUnsearched(_ ids: [CGWindowID]) -> Set<CGWindowID> {
        lock.withLock {
            let new = Set(ids).subtracting(searched)
            searched.formUnion(new)
            return new
        }
    }

    func prune(keep: Set<CGWindowID>) {
        lock.withLock {
            known = known.filter { keep.contains($0.key) }
            searched.formIntersection(keep)
        }
    }
}

/// Puts new windows in the cache when apps open them.
final class WindowWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "findwindow.watcher", qos: .utility)
    private var observers: [pid_t: AXObserver] = [:]

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        queue.async { [self] in
            guard AXIsProcessTrusted() else { return }
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            let pids = Set(apps.map(\.processIdentifier))
            observers = observers.filter { pids.contains($0.key) }
            for pid in pids where observers[pid] == nil { observers[pid] = observe(pid) }
            _ = listWindows(otherSpaces: false) // stores them
        }
    }

    private func observe(_ pid: pid_t) -> AXObserver? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var observer: AXObserver?
        guard AXObserverCreate(pid, { _, element, _, _ in _ = cache.store(element) }, &observer) == .success, let observer,
              AXObserverAddNotification(observer, app, kAXWindowCreatedNotification as CFString, nil) == .success else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        return observer
    }
}

// MARK: - Focus

/// Brings one window to the front. Goes to its Space if necessary.
func focus(_ window: Window) {
    if window.app.isHidden { window.app.unhide() }
    AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)

    var (element, windowID) = (window.element, window.windowID)
    if let tab = window.tab, let shown = select(tab: tab, of: window) { (element, windowID) = shown }

    var psn = ProcessSerialNumber()
    if GetPSN(window.app.processIdentifier, &psn) == noErr {
        _ = SLPSSetFront(&psn, windowID, 0x200) // only this window, not all windows of the app
        // Fake click on the window frame: makes it the key window.
        var event = [UInt8](repeating: 0, count: 0xf8)
        event[0x04] = 0xf8
        event[0x3a] = 0x10
        event.replaceSubrange(0x20..<0x30, with: [UInt8](repeating: 0xff, count: 16))
        withUnsafeBytes(of: windowID) { event.replaceSubrange(0x3c..<0x40, with: $0) }
        for phase: UInt8 in [1, 2] {
            event[0x08] = phase
            _ = SLPSPostEvent(&psn, event)
        }
    }
    AXUIElementPerformAction(element, kAXRaiseAction as CFString)
}

/// Shows a background tab. Each tab is a separate window, so this returns the window that appears.
private func select(tab: Int, of window: Window) -> (AXUIElement, CGWindowID)? {
    let app = AXUIElementCreateApplication(window.app.processIdentifier)
    func current() -> [(AXUIElement, CGWindowID)] {
        let list = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []
        return list.compactMap { element in cache.store(element).map { (element, $0) } }
    }
    let before = Set(current().map(\.1))
    for attempt in 0..<30 {
        // Sometimes a press returns success but does nothing. So try again.
        if attempt % 6 == 0 {
            let buttons = tabButtons(of: window.element)
            if buttons.indices.contains(tab) { AXUIElementPerformAction(buttons[tab], kAXPressAction as CFString) }
        }
        usleep(20_000)
        if let new = current().first(where: { !before.contains($0.1) }) { return new }
    }
    return nil
}

// MARK: - Search

/// Best match first. Equal matches keep their order (newest first).
func search(_ query: String, in windows: [Window]) -> [Window] {
    let query = fold(query).trimmingCharacters(in: .whitespaces)
    if query.isEmpty { return windows }
    return windows.enumerated()
        .compactMap { i, w in score(query, title: fold(w.title), app: fold(w.appName)).map { (w, $0, i) } }
        .sorted { ($1.1, $0.2) < ($0.1, $1.2) }
        .map(\.0)
}

private func fold(_ s: String) -> String {
    s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
}

func score(_ query: String, title: String, app: String) -> Int? {
    if title == query { return 6 }
    if " \(words(title).joined(separator: " ")) ".contains(" \(words(query).joined(separator: " ")) ") { return 5 }
    if app.hasPrefix(query) { return 4 }
    if title.contains(query) { return 3 }
    let tokens = query.split(separator: " ").map(String.init)
    if tokens.allSatisfy(title.contains) { return 2 }
    let all = title + " " + app
    if tokens.allSatisfy(all.contains) { return 1 }
    let allWords = words(all)
    return tokens.allSatisfy { t in all.contains(t) || allWords.contains { isTypo(t, of: $0) } } ? 0 : nil
}

private func words(_ s: String) -> [String] {
    s.split { !$0.isLetter && !$0.isNumber }.map(String.init)
}

/// True if one letter is wrong, missing, extra or swapped. Numbers must be exact.
func isTypo(_ typed: String, of word: String) -> Bool {
    var a = Array(typed), b = Array(word)
    guard a.count >= 4, abs(a.count - b.count) <= 1, a.allSatisfy(\.isLetter) else { return false }
    while let x = a.first, x == b.first { a.removeFirst(); b.removeFirst() }
    while let x = a.last, x == b.last { a.removeLast(); b.removeLast() }
    return (a.count <= 1 && b.count <= 1) || (a.count == 2 && a == b.reversed())
}
