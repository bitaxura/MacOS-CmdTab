import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - Private API bindings

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

@_silgen_name("GetProcessForPID")
private func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> Int32

@_silgen_name("CGSCopySpacesForWindows")
private func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ windowIDs: CFArray) -> CFArray?

@_silgen_name("CGSCopyManagedDisplaySpaces")
private func CGSCopyManagedDisplaySpaces(_ cid: Int32) -> CFArray?

private typealias SLPSSetFrontProcessWithOptionsFunc = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
private typealias SLPSPostEventRecordToFunc = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeRawPointer) -> CGError

private let _slpsSetFrontProcessWithOptions: SLPSSetFrontProcessWithOptionsFunc? = {
    let sym = dlsym(dlopen(nil, RTLD_NOW), "_SLPSSetFrontProcessWithOptions")
        ?? dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW).flatMap { dlsym($0, "_SLPSSetFrontProcessWithOptions") }
    guard let validSym = sym else { return nil }
    return unsafeBitCast(validSym, to: SLPSSetFrontProcessWithOptionsFunc.self)
}()

private let _slpsPostEventRecordTo: SLPSPostEventRecordToFunc? = {
    let sym = dlsym(dlopen(nil, RTLD_NOW), "SLPSPostEventRecordTo")
        ?? dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW).flatMap { dlsym($0, "SLPSPostEventRecordTo") }
    guard let validSym = sym else { return nil }
    return unsafeBitCast(validSym, to: SLPSPostEventRecordToFunc.self)
}()

// MARK: - AX helpers

private func setTimeout(_ el: AXUIElement, _ seconds: Float) {
    _ = AXUIElementSetMessagingTimeout(el, seconds)
}

private func axAttr<T>(_ el: AXUIElement, _ key: CFString, timeout: Float = 0.25) -> T? {
    setTimeout(el, timeout)
    var val: AnyObject?
    return AXUIElementCopyAttributeValue(el, key, &val) == .success ? (val as? T) : nil
}

private func axSize(_ el: AXUIElement) -> CGSize? {
    var val: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &val) == .success,
          let v = val, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(v as! AXValue, .cgSize, &size) ? size : nil
}

// MARK: - Model

struct WindowItem: Equatable {
    let appName: String
    let subtitle: String?
    let appIcon: NSImage?
    let title: String
    let axWindow: AXUIElement?
    let cgWindowID: CGWindowID
    let app: NSRunningApplication
    let parentApp: NSRunningApplication?

    static func == (lhs: WindowItem, rhs: WindowItem) -> Bool {
        if lhs.cgWindowID != kCGNullWindowID && rhs.cgWindowID != kCGNullWindowID {
            return lhs.cgWindowID == rhs.cgWindowID
        }
        if let l = lhs.axWindow, let r = rhs.axWindow { return CFEqual(l, r) }
        return lhs.app.processIdentifier == rhs.app.processIdentifier && lhs.title == rhs.title
    }
}

private struct CGWin {
    let wid: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let name: String
}

/// One consistent snapshot of what WindowServer knows, taken once per scan.
private struct ScanContext {
    let candidates: [CGWin]                 // layer-0, visible-alpha, sane-size windows, front-to-back
    let byWid: [CGWindowID: CGWin]
    let onScreen: Set<CGWindowID>           // on a currently visible Space
    let onScreenPids: Set<pid_t>
    let spaces: [CGWindowID: [Int]]         // Spaces each window belongs to ([] = ordered out / phantom)
    let fsSpaces: Set<Int>                  // IDs of native full-screen Spaces
    let displays: [CGRect]
    let order: [CGWindowID: Int]
    let spaceLabels: [Int: String]          // Space ID -> "Space 3" / "Space 3 on Display 2"

    func inFullScreenSpace(_ wid: CGWindowID) -> Bool {
        (spaces[wid] ?? []).contains { fsSpaces.contains($0) }
    }

    func coversDisplay(_ r: CGRect) -> Bool {
        displays.contains { d in
            let i = d.intersection(r)
            return !i.isNull && i.width * i.height >= 0.9 * d.width * d.height
        }
    }
}

private struct AppInfo {
    let name: String
    let icon: NSImage?
    let parent: NSRunningApplication?
}

// MARK: - Engine

/// Window discovery runs on a background queue and publishes a cached list.
/// `windows()` is a cheap read of that cache, so the switcher never blocks on Accessibility IPC.
final class WindowEngine {
    static let shared = WindowEngine()

    /// Called on the main thread when a background scan produced a different list.
    var onChange: (([WindowItem]) -> Void)?

    private let lock = NSLock()
    private var cache: [WindowItem] = []
    private var mru: [WindowItem] = []
    private var hasScanned = false
    private var scanPending = false
    private var lastScanEnd: CFTimeInterval = 0
    private var mruGeneration = 0
    private var lastSeen: [CGWindowID: CFTimeInterval] = [:]   // guarded by lock

    private let scanQueue = DispatchQueue(label: "TrackpadGestures.WindowEngine.scan", qos: .userInitiated)

    // Only touched on scanQueue
    private var axByWid: [CGWindowID: AXUIElement] = [:]
    private var noAXUntil: [CGWindowID: CFTimeInterval] = [:]
    private var titleHints: [CGWindowID: String] = [:]   // last real AX title seen per window
    private var fsWid: [String: CGWindowID] = [:]        // (pid, full-screen Space) -> window we last saw with a real AX element

    private let debug = ProcessInfo.processInfo.environment["TPG_DEBUG"] != nil
    private func debugLog(_ msg: @autoclosure () -> String) {
        if debug { NSLog("TPG scan: %@", msg()) }
    }
    private func procName(_ pid: pid_t) -> String {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
    }

    private static let excludedBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.Spotlight",
        "com.apple.screentimeui",
        "com.apple.TextInputMenuAgent",
        "com.apple.TextInputSwitcher"
    ]

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ]
        for name in names {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.requestRefresh()
                self?.requestRefresh(after: 0.3)   // AX focus / Space info lags the notification slightly
            }
        }
    }

    // MARK: Public API

    /// Instant: returns the cached list. Only the very first call may block while the initial scan runs.
    func windows() -> [WindowItem] {
        lock.lock(); let ready = hasScanned; lock.unlock()
        if !ready {
            scanQueue.sync {
                self.lock.lock(); let done = self.hasScanned; self.lock.unlock()
                if !done { self.performScan() }
            }
        }
        lock.lock(); defer { lock.unlock() }
        return cache
    }

    /// Ask for a background re-scan. Coalesced; safe from any thread.
    func requestRefresh(after delay: TimeInterval = 0, minInterval: CFTimeInterval = 0) {
        if delay > 0 {
            scanQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.requestRefresh(minInterval: minInterval)
            }
            return
        }
        lock.lock()
        if scanPending || (minInterval > 0 && CACurrentMediaTime() - lastScanEnd < minInterval) {
            lock.unlock()
            return
        }
        scanPending = true
        lock.unlock()
        scanQueue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); self.scanPending = false; self.lock.unlock()
            self.performScan()
        }
    }

    func promoteToMRUFront(_ item: WindowItem) {
        lock.lock()
        mruGeneration += 1
        mru.removeAll { $0 == item }
        mru.insert(item, at: 0)
        cache.removeAll { $0 == item }
        cache.insert(item, at: 0)
        lock.unlock()
    }

    func removeWindow(_ item: WindowItem) {
        lock.lock()
        mruGeneration += 1
        mru.removeAll { $0 == item }
        cache.removeAll { $0 == item }
        lock.unlock()
    }

    /// Switches Spaces if needed and makes the window key, via WindowServer (what AltTab does).
    func activateWindowServer(pid: pid_t, wid: CGWindowID) {
        guard wid != kCGNullWindowID else { return }
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return }

        // 0x200 = kCPSUserGenerated
        _ = _slpsSetFrontProcessWithOptions?(&psn, wid, 0x200)

        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        withUnsafeBytes(of: wid) { raw in
            for (i, b) in raw.enumerated() { bytes[0x3c + i] = b }
        }
        for i in 0x20..<0x30 { bytes[i] = 0xff }

        bytes[0x08] = 0x01   // focus
        _ = _slpsPostEventRecordTo?(&psn, bytes)
        bytes[0x08] = 0x02   // active
        _ = _slpsPostEventRecordTo?(&psn, bytes)
    }

    // MARK: Scan driver (scanQueue)

    private func performScan() {
        lock.lock(); let startGeneration = mruGeneration; lock.unlock()

        let result = scan()

        let now = CACurrentMediaTime()
        lock.lock()
        for it in result.items where it.cgWindowID != kCGNullWindowID { lastSeen[it.cgWindowID] = now }
        lastSeen = lastSeen.filter { now - $0.value < 60 }

        // Order memory: a window that vanished only moments ago (Space transitions make windows flicker
        // out of WindowServer's lists) keeps its MRU rank instead of being re-added at the end.
        var memory: [WindowItem] = []
        for old in mru {
            if let cur = result.items.first(where: { $0 == old }) {
                memory.append(cur)
            } else if old.cgWindowID != kCGNullWindowID, now - (lastSeen[old.cgWindowID] ?? 0) < 6 {
                memory.append(old)
            }
        }
        // Only trust the "frontmost" read if nobody promoted a window while we were scanning.
        if mruGeneration == startGeneration, let front = result.front {
            memory.removeAll { $0 == front }
            memory.insert(front, at: 0)
        }
        let rest = result.items.sorted { (result.order[$0.cgWindowID] ?? Int.max) < (result.order[$1.cgWindowID] ?? Int.max) }
        for item in rest where !memory.contains(where: { $0 == item }) { memory.append(item) }
        let ordered = memory.filter { m in result.items.contains(where: { $0 == m }) }

        let changed = !WindowEngine.sameList(cache, ordered)
        cache = ordered
        mru = memory
        hasScanned = true
        lastScanEnd = CACurrentMediaTime()
        lock.unlock()

        if changed {
            let snapshot = ordered
            DispatchQueue.main.async { [weak self] in self?.onChange?(snapshot) }
        }
    }

    private static func sameList(_ a: [WindowItem], _ b: [WindowItem]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.cgWindowID != y.cgWindowID || x.title != y.title || x.subtitle != y.subtitle
                || x.app.processIdentifier != y.app.processIdentifier { return false }
        }
        return true
    }

    // MARK: Scan

    private func scan() -> (items: [WindowItem], front: WindowItem?, order: [CGWindowID: Int]) {
        let ctx = buildContext()
        let now = CACurrentMediaTime()

        // 1. Which apps to ask
        var apps: [NSRunningApplication] = []
        var seen = Set<pid_t>()
        func excluded(_ app: NSRunningApplication) -> Bool {
            guard let bid = app.bundleIdentifier else { return false }
            return WindowEngine.excludedBundleIDs.contains(bid) || bid == Bundle.main.bundleIdentifier
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier > 0 {
            if excluded(app) { continue }
            if seen.insert(app.processIdentifier).inserted { apps.append(app) }
        }
        // Accessory/helper apps that own a real window right now (Steam Helper, Teams Helper, ...),
        // either on screen or in a full-screen Space.
        for w in ctx.candidates where !seen.contains(w.pid) && w.bounds.width >= 100 && w.bounds.height >= 100 {
            let inSomeSpace = !(ctx.spaces[w.wid] ?? []).isEmpty
            guard ctx.onScreen.contains(w.wid) || (inSomeSpace && w.bounds.width >= 200 && w.bounds.height >= 200),
                  let app = NSRunningApplication(processIdentifier: w.pid), !excluded(app) else { continue }
            seen.insert(w.pid)
            apps.append(app)
        }

        var appByPid: [pid_t: NSRunningApplication] = [:]
        var infoByPid: [pid_t: AppInfo] = [:]
        for app in apps {
            appByPid[app.processIdentifier] = app
            infoByPid[app.processIdentifier] = resolveAppInfo(app)
        }

        // 2. Windows on the current Space (AX only lists these) — apps are queried in parallel so one
        //    slow/hung app costs its own timeout, not everyone's.
        var perApp = [[WindowItem]](repeating: [], count: apps.count)
        let resultLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let app = apps[i]
            let info = infoByPid[app.processIdentifier]!
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            let axList: [AXUIElement] = axAttr(appEl, kAXWindowsAttribute as CFString, timeout: 0.3) ?? []
            var out: [WindowItem] = []
            for ax in axList {
                setTimeout(ax, 0.25)
                var w: CGWindowID = 0
                let wid: CGWindowID = (_AXUIElementGetWindow(ax, &w) == .success && w > 0) ? w : kCGNullWindowID
                if let item = self.makeItem(ax: ax, wid: wid, app: app, info: info, ctx: ctx) { out.append(item) }
            }
            resultLock.lock(); perApp[i] = out; resultLock.unlock()
        }
        var items = perApp.flatMap { $0 }

        // When a full-screen window's own title can't be read (other Space, no Screen Recording), fall back to
        // the same app's frontmost readable window — for a browser playing a video that is the page/video title.
        var borrowedTitle: [pid_t: String] = [:]
        for it in items where it.axWindow != nil && it.title != it.appName {
            if borrowedTitle[it.app.processIdentifier] == nil { borrowedTitle[it.app.processIdentifier] = it.title }
        }
        var claimed = Set(items.compactMap { $0.cgWindowID != kCGNullWindowID ? $0.cgWindowID : nil })

        // 3. Windows on other Spaces / native full-screen Spaces.
        //    A WindowServer window only counts if it is assigned to a Space (ordered-out windows that
        //    apps keep around are not), and then only if we can find a real AX window for it — or it is a
        //    display-sized window in a full-screen Space (games and players that expose no AX tree).
        // Remember real titles so the same window keeps its name when it is on another Space later.
        for it in items where it.cgWindowID != kCGNullWindowID && it.axWindow != nil && it.title != it.appName && !it.title.hasPrefix("Full-screen window") {
            titleHints[it.cgWindowID] = it.title
        }

        var missing: [pid_t: [CGWin]] = [:]
        for w in ctx.candidates where !claimed.contains(w.wid) {
            guard let app = appByPid[w.pid] else { debugLog("drop wid \(w.wid) [\(procName(w.pid))]: owner is not a target app"); continue }
            guard !app.isHidden else { debugLog("drop wid \(w.wid) [\(procName(w.pid))]: app hidden"); continue }
            guard !(ctx.spaces[w.wid] ?? []).isEmpty else { debugLog("drop wid \(w.wid) [\(procName(w.pid))]: not in any Space"); continue }
            missing[w.pid, default: []].append(w)
        }

        func fsKey(_ pid: pid_t, _ wid: CGWindowID) -> String? {
            guard let sid = (ctx.spaces[wid] ?? []).first(where: { ctx.fsSpaces.contains($0) }) else { return nil }
            return "\(pid)-\(sid)"
        }
        // (pid, full-screen Space) pairs that already have a real AX-backed window
        var axBackedFS = Set<String>()
        for it in items where it.cgWindowID != kCGNullWindowID && it.axWindow != nil {
            if let k = fsKey(it.app.processIdentifier, it.cgWindowID) { axBackedFS.insert(k); fsWid[k] = it.cgWindowID }
        }

        for (pid, wins) in missing {
            guard let app = appByPid[pid], let info = infoByPid[pid] else { continue }
            var found: [CGWindowID: AXUIElement] = [:]
            var need = Set<CGWindowID>()
            for w in wins {
                if let el = axByWid[w.wid], axElementStillValid(el, wid: w.wid) {
                    found[w.wid] = el
                } else if (noAXUntil[w.wid] ?? 0) > now {
                    continue   // recently failed; don't pay for it again yet
                } else {
                    need.insert(w.wid)
                }
            }
            if !need.isEmpty {
                let got = findAXElements(pid: pid, targets: need, budget: 0.25)
                for (wid, el) in got { axByWid[wid] = el; found[wid] = el }
                for wid in need where got[wid] == nil { noAXUntil[wid] = now + 8 }
            }

            // Pass 1: windows we found a real AX element for
            for w in wins {
                guard let ax = found[w.wid] else { continue }
                guard !claimed.contains(w.wid),
                      let item = makeItem(ax: ax, wid: w.wid, app: app, info: info, ctx: ctx, hint: titleHints[w.wid] ?? borrowedTitle[pid]) else {
                    debugLog("drop wid \(w.wid) [\(info.name)]: AX window rejected"); continue
                }
                claimed.insert(w.wid)
                items.append(item)
                if let k = fsKey(pid, w.wid) { axBackedFS.insert(k); fsWid[k] = w.wid }
                debugLog("keep wid \(w.wid) [\(info.name)] via AX: \(item.title)")
            }

            // Pass 2: AX-less windows — only display-sized windows in a full-screen Space, one per (app, Space)
            var eligible: [String: [CGWin]] = [:]
            for w in wins where found[w.wid] == nil {
                guard let key = fsKey(pid, w.wid), ctx.coversDisplay(w.bounds) else {
                    debugLog("drop wid \(w.wid) [\(info.name)]: no AX element and not a full-screen display-sized window")
                    continue
                }
                if axBackedFS.contains(key) { debugLog("drop wid \(w.wid) [\(info.name)]: duplicate of an AX-backed window in the same Space"); continue }
                eligible[key, default: []].append(w)
            }
            var fallbacks: [String: CGWin] = [:]
            for (key, list) in eligible {
                // Prefer the window previously seen with a real AX element: keeps its identity (MRU rank, title) stable
                // between "inside the game" and "on another desktop".
                guard let pick = list.first(where: { $0.wid == fsWid[key] })
                        ?? list.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) else { continue }
                fallbacks[key] = pick
                for other in list where other.wid != pick.wid {
                    debugLog("drop wid \(other.wid) [\(info.name)]: duplicate full-screen window")
                }
            }
            for (_, w) in fallbacks {
                guard !claimed.contains(w.wid),
                      let item = makeItem(ax: nil, wid: w.wid, app: app, info: info, ctx: ctx, hint: titleHints[w.wid] ?? borrowedTitle[pid]) else { continue }
                claimed.insert(w.wid)
                items.append(item)
                debugLog("keep wid \(w.wid) [\(info.name)] full-screen fallback: \(item.title)")
            }
        }

        axByWid = axByWid.filter { ctx.byWid[$0.key] != nil }
        noAXUntil = noAXUntil.filter { ctx.byWid[$0.key] != nil && $0.value > now }
        titleHints = titleHints.filter { ctx.byWid[$0.key] != nil }
        fsWid = fsWid.filter { ctx.byWid[$0.value] != nil }

        // 4. Which of those is frontmost right now?
        var front: WindowItem? = nil
        if let fa = NSWorkspace.shared.frontmostApplication, fa.bundleIdentifier != Bundle.main.bundleIdentifier {
            var frontWid = kCGNullWindowID
            let appEl = AXUIElementCreateApplication(fa.processIdentifier)
            let focused: AXUIElement? = axAttr(appEl, kAXFocusedWindowAttribute as CFString, timeout: 0.2)
                ?? axAttr(appEl, kAXMainWindowAttribute as CFString, timeout: 0.2)
            if let f = focused {
                var w: CGWindowID = 0
                if _AXUIElementGetWindow(f, &w) == .success && w > 0 { frontWid = w }
            }
            if frontWid == kCGNullWindowID,
               let w = ctx.candidates.first(where: { ctx.onScreen.contains($0.wid) && $0.pid == fa.processIdentifier }) {
                frontWid = w.wid
            }
            if frontWid != kCGNullWindowID { front = items.first(where: { $0.cgWindowID == frontWid }) }
            if front == nil {
                front = items.first(where: {
                    $0.app.processIdentifier == fa.processIdentifier || $0.parentApp?.processIdentifier == fa.processIdentifier
                })
            }
        }

        return (items, front, ctx.order)
    }

    private func buildContext() -> ScanContext {
        let cid = CGSMainConnectionID()
        let onList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let allList = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []

        func parse(_ info: [String: Any]) -> CGWin? {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let num = info[kCGWindowNumber as String] as? Int,
                  let pidNum = info[kCGWindowOwnerPID as String] as? Int else { return nil }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.1,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  rect.width >= 50, rect.height >= 50 else { return nil }
            return CGWin(wid: CGWindowID(num), pid: pid_t(pidNum), bounds: rect,
                         name: (info[kCGWindowName as String] as? String) ?? "")
        }

        let onWins = onList.compactMap(parse)
        let candidates = allList.compactMap(parse)

        var byWid: [CGWindowID: CGWin] = [:]
        var order: [CGWindowID: Int] = [:]
        var spaces: [CGWindowID: [Int]] = [:]
        for (i, w) in candidates.enumerated() {
            byWid[w.wid] = w
            order[w.wid] = i
            let arr = CGSCopySpacesForWindows(cid, 0x7, [NSNumber(value: w.wid)] as CFArray) as? [NSNumber]
            spaces[w.wid] = arr?.map { $0.intValue } ?? []
        }

        var fsSpaces = Set<Int>()
        var spaceLabels: [Int: String] = [:]
        if let managed = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] {
            for (di, d) in managed.enumerated() {
                for (si, sp) in ((d["Spaces"] as? [[String: Any]]) ?? []).enumerated() {
                    guard let id = (sp["id64"] as? NSNumber)?.intValue ?? (sp["ManagedSpaceID"] as? NSNumber)?.intValue else { continue }
                    spaceLabels[id] = managed.count > 1 ? "Space \(si + 1) on Display \(di + 1)" : "Space \(si + 1)"
                    if (sp["type"] as? Int) == 4 { fsSpaces.insert(id) }
                }
            }
        }

        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let displays = ids.prefix(Int(count)).map { CGDisplayBounds($0) }

        return ScanContext(candidates: candidates,
                           byWid: byWid,
                           onScreen: Set(onWins.map { $0.wid }),
                           onScreenPids: Set(onWins.map { $0.pid }),
                           spaces: spaces,
                           fsSpaces: fsSpaces,
                           displays: displays,
                           order: order,
                           spaceLabels: spaceLabels)
    }

    // MARK: AX discovery for other Spaces

    private func axElementStillValid(_ el: AXUIElement, wid: CGWindowID) -> Bool {
        setTimeout(el, 0.05)
        var w: CGWindowID = 0
        return _AXUIElementGetWindow(el, &w) == .success && w == wid
    }

    /// AX will not list windows on other Spaces, but elements can be built from a remote token
    /// (pid + element id). Found elements are cached per window, so this is a one-time cost per window.
    private func findAXElements(pid: pid_t, targets: Set<CGWindowID>, budget: CFTimeInterval) -> [CGWindowID: AXUIElement] {
        var bytes = [UInt8](repeating: 0, count: 20)
        withUnsafeBytes(of: pid) { raw in for (i, b) in raw.enumerated() { bytes[i] = b } }
        let magic: Int32 = 0x636f636f
        withUnsafeBytes(of: magic) { raw in for (i, b) in raw.enumerated() { bytes[8 + i] = b } }

        let deadline = CACurrentMediaTime() + budget
        var remaining = targets
        var result: [CGWindowID: AXUIElement] = [:]

        for id in 0..<UInt64(1000) {
            if CACurrentMediaTime() > deadline { break }
            withUnsafeBytes(of: id) { raw in for (i, b) in raw.enumerated() { bytes[12 + i] = b } }
            guard let data = CFDataCreate(kCFAllocatorDefault, bytes, bytes.count),
                  let el = _AXUIElementCreateWithRemoteToken(data)?.takeRetainedValue() else { continue }
            let subrole: String? = axAttr(el, kAXSubroleAttribute as CFString, timeout: 0.05)
            guard subrole == "AXStandardWindow" || subrole == "AXDialog" else { continue }
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(el, &wid) == .success, remaining.contains(wid) else { continue }
            result[wid] = el
            remaining.remove(wid)
            if remaining.isEmpty { break }
        }
        return result
    }

    // MARK: Building items

    private func makeItem(ax: AXUIElement?, wid: CGWindowID, app: NSRunningApplication, info: AppInfo, ctx: ScanContext, hint: String? = nil) -> WindowItem? {
        let hasWid = wid != kCGNullWindowID
        var subrole = ""
        var minimized = false
        var title = ""
        var titleIsGeneric = false

        if let ax = ax {
            setTimeout(ax, 0.25)
            let role: String = axAttr(ax, kAXRoleAttribute as CFString) ?? ""
            if !role.isEmpty && role != (kAXWindowRole as String) { return nil }
            subrole = axAttr(ax, kAXSubroleAttribute as CFString) ?? ""
            if subrole == "AXDesktopWindow" || subrole == "AXSystemDialog" { return nil }
            if let s = axSize(ax), s.width < 50 || s.height < 50 { return nil }

            // Helper/accessory processes (Steam's CEF helper, Teams, ...) also own transient popups and
            // dropdown menus. Real windows from them are standard windows with title-bar buttons.
            if app.activationPolicy != .regular {
                let okSubrole = subrole == "AXStandardWindow" || subrole == "AXDialog"
                var hasChrome = false
                for key in [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute] {
                    var v: AnyObject?
                    if AXUIElementCopyAttributeValue(ax, key as CFString, &v) == .success, v != nil { hasChrome = true; break }
                }
                // Frameless apps (Steam) have no title-bar buttons, so a titled, reasonably large window also counts.
                let probeTitle: String = (axAttr(ax, kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let sz = axSize(ax) ?? .zero
                let looksReal = hasChrome || (!probeTitle.isEmpty && sz.width >= 300 && sz.height >= 200)
                if !okSubrole || !looksReal {
                    debugLog("drop wid \(wid) [\(info.name)]: helper-owned window looks like a popup (subrole=\(subrole.isEmpty ? "none" : subrole), buttons=\(hasChrome), title=\"\(probeTitle)\", size=\(Int(sz.width))x\(Int(sz.height)))")
                    return nil
                }
            }
            minimized = axAttr(ax, kAXMinimizedAttribute as CFString) ?? false
            title = (axAttr(ax, kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Visible, minimized, or assigned to a Space — otherwise it's a closed/ordered-out leftover.
        let onScreen = hasWid ? ctx.onScreen.contains(wid) : ctx.onScreenPids.contains(app.processIdentifier)
        if !onScreen && !minimized {
            if app.isHidden || !hasWid || (ctx.spaces[wid] ?? []).isEmpty { return nil }
        }

        if title.isEmpty {
            if let ax = ax {
                if subrole == "AXUnknown" { return nil }
                let doc: String = axAttr(ax, kAXDocumentAttribute as CFString) ?? ""
                let desc: String = axAttr(ax, kAXDescriptionAttribute as CFString) ?? ""
                if !doc.isEmpty {
                    title = URL(string: doc)?.lastPathComponent ?? URL(fileURLWithPath: doc).lastPathComponent
                } else {
                    title = desc
                }
            }
            if title.isEmpty, let h = hint, !h.isEmpty { title = h }
            // kCGWindowName is only populated for other apps when Screen Recording is granted
            if title.isEmpty, hasWid, let n = ctx.byWid[wid]?.name.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
                title = n
            }
            if title.isEmpty { title = info.name; titleIsGeneric = true }
        }

        if app.bundleIdentifier == "com.apple.finder" && (title == "Desktop" || title == "Desktop 1") { return nil }

        // A full-screen window whose real title we can't read: say what it is instead of repeating the app name.
        if titleIsGeneric, hasWid, let sid = (ctx.spaces[wid] ?? []).first(where: { ctx.fsSpaces.contains($0) }) {
            title = "Full-screen window · " + (ctx.spaceLabels[sid] ?? "another Space")
        }

        let parsed = parseTitleAndSubtitle(title, appName: info.name)
        var subtitle = parsed.1
        if hasWid && ctx.inFullScreenSpace(wid) {
            subtitle = subtitle.map { "\($0) · Full Screen" } ?? "Full Screen"
        }

        debugLog("keep wid \(wid) [\(info.name)] subrole=\(subrole.isEmpty ? "none" : subrole) title=\(parsed.0)")
        return WindowItem(appName: info.name, subtitle: subtitle, appIcon: info.icon, title: parsed.0,
                          axWindow: ax, cgWindowID: wid, app: app, parentApp: info.parent)
    }

    private func resolveAppInfo(_ app: NSRunningApplication) -> AppInfo {
        var appName = app.localizedName ?? app.bundleURL?.lastPathComponent ?? "Application"
        var appIcon = app.icon
        var parentApp: NSRunningApplication? = nil

        // Helper processes -> real app (Steam Helper -> Steam, Teams Helper -> Microsoft Teams)
        if let bundleId = app.bundleIdentifier, bundleId.hasSuffix(".helper") {
            let parentBundleId = String(bundleId.dropLast(".helper".count))
            if let pApp = NSRunningApplication.runningApplications(withBundleIdentifier: parentBundleId).first {
                parentApp = pApp
                if let pName = pApp.localizedName, !pName.isEmpty { appName = pName }
                if let pIcon = pApp.icon { appIcon = pIcon }
            }
        }
        if appName.hasSuffix(" Helper") {
            let clean = String(appName.dropLast(" Helper".count))
            if let pApp = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == clean }) {
                parentApp = pApp
                appName = pApp.localizedName ?? clean
                appIcon = pApp.icon ?? appIcon
            } else {
                appName = clean
            }
        }
        return AppInfo(name: appName, icon: appIcon, parent: parentApp)
    }

    private static let profileRegex = try? NSRegularExpression(pattern: #"^(Personal|Work|School|Default|Profile \d+|Guest)\s*[—–-]\s*"#, options: .caseInsensitive)

    private func parseTitleAndSubtitle(_ raw: String, appName: String) -> (String, String?) {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var subtitle: String? = nil

        // 1. Browser profile prefixes ("Personal — Page Title")
        if let regex = WindowEngine.profileRegex,
           let match = regex.firstMatch(in: title, range: NSRange(location: 0, length: title.utf16.count)),
           let range = Range(match.range, in: title) {
            subtitle = String(title[range]).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "—–-")))
            title = String(title[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 2. Redundant trailing app-name suffix
        let suffixes = [" — \(appName)", " - \(appName)", " — Safari", " - Safari", " — Google Chrome", " - Google Chrome", " — Brave", " - Brave", " — Arc", " - Arc", " — Firefox", " - Firefox", " — Visual Studio Code", " - Visual Studio Code", " — Antigravity IDE", " - Antigravity IDE", " — Cursor", " - Cursor", " — Xcode", " - Xcode"]
        for s in suffixes where title.hasSuffix(s) {
            title = String(title.dropLast(s.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 3. "Project — File" / "File — Project" for editors
        if subtitle == nil {
            let parts = title.components(separatedBy: " — ")
            if parts.count == 2 {
                let p0 = parts[0].trimmingCharacters(in: .whitespaces), p1 = parts[1].trimmingCharacters(in: .whitespaces)
                if p0.contains(".") && !p1.contains(".") { title = p0; subtitle = p1 }
                else if !p0.contains(".") && p1.contains(".") { title = p1; subtitle = p0 }
            }
        }
        return (title.isEmpty ? appName : title, subtitle)
    }
}