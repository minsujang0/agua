import AppKit
import ApplicationServices
import IOKit.ps

// AX 창 → CGWindowID (비공개지만 Dock 대체 앱들이 공통으로 쓰는 API)
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

struct WindowRef: Identifiable {
    let id: String
    let windowID: CGWindowID
    let title: String
    let minimized: Bool
    let element: AXUIElement
    /// 창 위치(AX 좌표: 주 화면 왼쪽 위가 원점, 아래로 +y). 화면별 표시에 쓴다.
    var frame: CGRect = .zero
    /// 이 창을 가진 프로세스. 같은 .app을 여러 프로세스로 띄우면 창마다 다를 수 있다(0이면 모름).
    var pid: pid_t = 0
}

struct AppItem: Identifiable {
    var id: String { path }
    let path: String
    let name: String
    let icon: NSImage
    var running: NSRunningApplication?
    var pinned: Bool
    var badge: String?
    var windows: [WindowRef]
}

enum BarEntry: Identifiable {
    case app(AppItem)
    case divider(String)          // 저장 키 "divider:<uuid>"
    var id: String {
        switch self { case .app(let a): return a.path; case .divider(let k): return k }
    }
}

enum Keys {
    static let pinned = "pinnedEntries"
    static let legacyPinned = "pinnedPaths"
    static let hideEmptyApps = "hideAppsWithoutWindows"
    static let alwaysShow = "alwaysShowApps"
    static let stash = "stashApps"
    static let tucked = "tuckedApps"
    static let thumbnails = "thumbnailsEnabled"
    static let hoverDelay = "hoverDelay"
    static let centered = "centeredLayout"
    static let fitWindows = "fitWindowsAboveBar"
    static let theme = "barTheme"
    static let barScale = "barScale"
    static let perScreen = "appsPerScreen"
}

func isDividerKey(_ k: String) -> Bool { k.hasPrefix("divider:") }

final class BarModel: ObservableObject {
    static let shared = BarModel()

    @Published var entries: [BarEntry] = []
    /// 미디어 상자에 넣은 앱(Stash.swift). entries에는 없다.
    @Published var stashItems: [AppItem] = []
    /// 접는 칸에 넣은 앱(Tuck.swift). entries에는 없다.
    @Published var tuckedItems: [AppItem] = []
    @Published var frontPID: pid_t = 0
    @Published var now = Date()
    @Published var battery: (percent: Int, charging: Bool)?
    @Published var axTrusted = AXIsProcessTrusted()

    /// 고정 항목(앱 경로 + 구분선 키) 순서
    @Published var pinnedEntries: [String] {
        didSet { UserDefaults.standard.set(pinnedEntries, forKey: Keys.pinned); refresh() }
    }
    /// 전역: 창이 하나도 없는 앱은 바에서 숨긴다(고정 앱 제외)
    @Published var hideEmptyApps: Bool {
        didSet { UserDefaults.standard.set(hideEmptyApps, forKey: Keys.hideEmptyApps); refresh() }
    }
    /// 예외: 창이 없어도 항상 보일 앱 경로
    @Published var alwaysShow: Set<String> {
        didSet { UserDefaults.standard.set(Array(alwaysShow), forKey: Keys.alwaysShow); refresh() }
    }
    /// 미디어 상자에 넣은 앱 경로. 고정 목록에서는 지우지 않아, 꺼내면 원래 자리로 돌아간다.
    @Published var stash: [String] {
        didSet { UserDefaults.standard.set(stash, forKey: Keys.stash); refresh() }
    }
    func toggleStash(_ path: String) {
        if stash.contains(path) { stash.removeAll { $0 == path } } else { tucked.removeAll { $0 == path }; stash.append(path) }
    }
    /// 접는 칸에 넣은 앱 경로. 미디어 상자처럼 고정 목록에서는 지우지 않는다.
    @Published var tucked: [String] {
        didSet { UserDefaults.standard.set(tucked, forKey: Keys.tucked); refresh() }
    }
    func toggleTuck(_ path: String) {
        if tucked.contains(path) { tucked.removeAll { $0 == path } } else { stash.removeAll { $0 == path }; tucked.append(path) }
    }
    @Published var thumbnailsEnabled: Bool {
        didSet { UserDefaults.standard.set(thumbnailsEnabled, forKey: Keys.thumbnails) }
    }
    /// 배치: true = 가운데 정렬(Windows 11), false = 왼쪽 정렬 전체
    @Published var centered: Bool {
        didSet { UserDefaults.standard.set(centered, forKey: Keys.centered); PreviewController.shared.hide() }
    }
    /// 바 테마: false = 클래식(화면 아래 전체 폭), true = 알약(앱 알약 + 트레이 알약이 떠 있음)
    @Published var pillTheme: Bool {
        didSet {
            UserDefaults.standard.set(pillTheme ? "pill" : "classic", forKey: Keys.theme)
            PreviewController.shared.hide()
            // 바 높이가 바뀐다 → 패널을 새로 만들고 창 맞추기를 다시 한다(지금 그리는 뷰 밖에서)
            DispatchQueue.main.async { AppDelegate.shared.buildPanels(); WindowFitter.shared.fitAll() }
        }
    }
    /// 알약 테마 크기 배율(1 = 알약 56pt). 바 높이가 바뀌므로 패널을 새로 만든다.
    @Published var barScale: Double {
        didSet {
            UserDefaults.standard.set(barScale, forKey: Keys.barScale)
            PreviewController.shared.hide()
            DispatchQueue.main.async { AppDelegate.shared.buildPanels(); WindowFitter.shared.fitAll() }
        }
    }
    static let barScales: [(String, Double)] = [("작게", 0.86), ("보통", 1), ("크게", 1.14), ("아주 크게", 1.29)]
    /// 화면마다 그 화면에 창이 있는 앱만 보인다. 고정 앱도 켜져 있고 창이 다른 화면에만 있으면 뺀다.
    /// 실행 안 한 고정 앱과 창이 없는 앱은 모든 화면에 보인다.
    @Published var appsPerScreen: Bool {
        didSet { UserDefaults.standard.set(appsPerScreen, forKey: Keys.perScreen) }
    }
    /// 창이 바를 덮지 않게 창 아래 끝을 바 윗선에 맞춘다
    @Published var fitWindows: Bool {
        didSet {
            UserDefaults.standard.set(fitWindows, forKey: Keys.fitWindows)
            if fitWindows { WindowFitter.shared.start(); WindowFitter.shared.fitAll() }
        }
    }
    @Published var hoverDelay: Double {
        didSet { UserDefaults.standard.set(hoverDelay, forKey: Keys.hoverDelay) }
    }
    /// 설정 화면용: 지금까지 본 일반 앱
    @Published var knownApps: [String: String] = [:]   // path → name
    /// 마지막으로 앱·창 전환을 요청한 시각(바 클릭 후 포커스 되돌리기와 경합 방지)
    var lastSwitchRequest = Date.distantPast

    private var timer: Timer?
    private var iconCache: [String: NSImage] = [:]
    private let work = DispatchQueue(label: "appbar.refresh", qos: .userInitiated)
    private var refreshing = false
    private var refreshPending = false

    init() {
        let d = UserDefaults.standard
        pinnedEntries = d.stringArray(forKey: Keys.pinned)
            ?? d.stringArray(forKey: Keys.legacyPinned)
            ?? ["/System/Library/CoreServices/Finder.app"]
        hideEmptyApps = d.object(forKey: Keys.hideEmptyApps) as? Bool ?? true
        alwaysShow = Set(d.stringArray(forKey: Keys.alwaysShow) ?? [])
        stash = d.stringArray(forKey: Keys.stash) ?? []
        tucked = d.stringArray(forKey: Keys.tucked) ?? []
        thumbnailsEnabled = d.object(forKey: Keys.thumbnails) as? Bool ?? true
        hoverDelay = d.object(forKey: Keys.hoverDelay) as? Double ?? 0.35
        centered = d.bool(forKey: Keys.centered)
        pillTheme = d.string(forKey: Keys.theme) == "pill"
        barScale = d.object(forKey: Keys.barScale) as? Double ?? 1
        appsPerScreen = d.bool(forKey: Keys.perScreen)
        fitWindows = d.object(forKey: Keys.fitWindows) as? Bool ?? true

        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                  NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                  NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    var appItems: [AppItem] {
        entries.compactMap { if case .app(let a) = $0 { return a } else { return nil } } + tuckedItems + stashItems
    }

    func icon(for path: String) -> NSImage {
        if let i = iconCache[path] { return i }
        let i = NSWorkspace.shared.icon(forFile: path)
        i.size = NSSize(width: 64, height: 64)
        iconCache[path] = i
        return i
    }

    // MARK: 새로 고침 (무거운 AX·CG 조회는 백그라운드)

    func refresh() {
        if refreshing { refreshPending = true; return }
        refreshing = true
        now = Date()
        frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        battery = Self.readBattery()
        let trusted = AXIsProcessTrusted()
        axTrusted = trusted
        // 초기화 도중 WindowFitter가 BarModel.shared를 다시 부르면 재귀 초기화로 죽으므로 다음 틱에 시작
        if trusted && fitWindows { DispatchQueue.main.async { WindowFitter.shared.start() } }

        let me = ProcessInfo.processInfo.processIdentifier
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != me && $0.bundleURL != nil
        }
        let pinned = pinnedEntries
        let hideEmpty = hideEmptyApps
        let exceptions = alwaysShow
        let stashed = stash, tuckedPaths = tucked

        work.async { [weak self] in
            guard let self else { return }
            // 같은 .app을 여러 프로세스로 띄우는 경우가 있다(Playwright의 Chrome for Testing 등).
            // 경로 하나에 프로세스를 모두 모아 두고, 창도 전부 합친다.
            var byPath: [String: [NSRunningApplication]] = [:]
            for app in running { byPath[app.bundleURL!.path, default: []].append(app) }
            let badges = trusted ? Self.dockBadges() : [:]
            var winCache: [pid_t: [WindowRef]] = [:]
            if trusted {
                let layers = Self.windowLayers()
                for apps in byPath.values { for app in apps { winCache[app.processIdentifier] = Self.windows(of: app, layers: layers) } }
            }

            DispatchQueue.main.async {
                var result: [BarEntry] = []
                var seen = Set<String>()
                var known = self.knownApps
                func makeItem(_ path: String, pinned: Bool) -> AppItem {
                    let apps = byPath[path] ?? []
                    // 대표 프로세스: 앞에 있는 것 > 창이 있는 것 > 처음 것
                    let app = apps.first(where: \.isActive)
                        ?? apps.first(where: { !(winCache[$0.processIdentifier] ?? []).isEmpty })
                        ?? apps.first
                    let name = app?.localizedName
                        ?? FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
                    return AppItem(path: path, name: name, icon: self.icon(for: path), running: app, pinned: pinned,
                                   badge: badges[path], windows: apps.flatMap { winCache[$0.processIdentifier] ?? [] })
                }
                let boxed = stashed.filter { FileManager.default.fileExists(atPath: $0) && seen.insert($0).inserted }
                    .map { makeItem($0, pinned: pinned.contains($0)) }
                let folded = tuckedPaths.filter { FileManager.default.fileExists(atPath: $0) && seen.insert($0).inserted }
                    .map { makeItem($0, pinned: pinned.contains($0)) }
                for key in pinned {
                    if isDividerKey(key) {
                        // 구분선 사이 앱이 모두 미디어 상자나 접는 칸으로 가면 구분선이 겹치므로 하나만 둔다
                        if !(boxed.isEmpty && folded.isEmpty), case .divider? = result.last { continue }
                        result.append(.divider(key)); continue
                    }
                    guard FileManager.default.fileExists(atPath: key), seen.insert(key).inserted else { continue }
                    result.append(.app(makeItem(key, pinned: true)))
                }
                for app in running {
                    let path = app.bundleURL!.path
                    guard seen.insert(path).inserted else { continue }
                    let item = makeItem(path, pinned: false)
                    known[path] = item.name
                    if hideEmpty && !exceptions.contains(path) && item.windows.isEmpty {   // AX 표준 창이 0개면 창 없음
                        continue
                    }
                    result.append(.app(item))
                }
                for case .app(let a) in result { known[a.path] = a.name }
                self.knownApps = known
                self.entries = result
                self.stashItems = boxed
                self.tuckedItems = folded
                for a in boxed + folded { self.knownApps[a.path] = a.name }
                PreviewController.shared.sync(with: self.appItems)
                WindowFitter.shared.sweep(winCache.values.flatMap { $0 })
                self.refreshing = false
                if self.refreshPending { self.refreshPending = false; self.refresh() }
            }
        }
    }

    // MARK: AX / CG 조회

    static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// 창 ID → WindowServer 레이어. 일반 창은 0이고, 떠 있는 패널·알림 팝업은 그보다 높다.
    static func windowLayers() -> [CGWindowID: Int] {
        let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        var out: [CGWindowID: Int] = [:]
        for w in info {
            if let n = w[kCGWindowNumber as String] as? CGWindowID, let l = w[kCGWindowLayer as String] as? Int { out[n] = l }
        }
        return out
    }

    static func windows(of app: NSRunningApplication, layers: [CGWindowID: Int] = [:]) -> [WindowRef] {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        let list: [AXUIElement] = attr(ax, kAXWindowsAttribute) ?? []
        let refs: [WindowRef] = list.compactMap { w in
            let sub: String? = attr(w, kAXSubroleAttribute)
            guard sub == nil || sub == (kAXStandardWindowSubrole as String) || sub == "AXDialog" else { return nil }
            var wid: CGWindowID = 0
            _ = _AXUIElementGetWindow(w, &wid)
            // AXDialog라도 레이어가 0보다 높으면 떠 있는 팝업이다(Notion 캘린더 회의 알림, Notion 회의 pill 등).
            if let l = layers[wid], l != 0 { return nil }
            let title: String = attr(w, kAXTitleAttribute) ?? ""
            let mini: Bool = attr(w, kAXMinimizedAttribute) ?? false
            var frame = CGRect.zero
            if let pv: AXValue = attr(w, kAXPositionAttribute), let sv: AXValue = attr(w, kAXSizeAttribute) {
                var pt = CGPoint.zero, sz = CGSize.zero
                AXValueGetValue(pv, .cgPoint, &pt); AXValueGetValue(sv, .cgSize, &sz)
                frame = CGRect(origin: pt, size: sz)
            }
            return WindowRef(id: "\(app.processIdentifier)-\(wid)-\(title)", windowID: wid,
                             title: title.isEmpty ? (app.localizedName ?? "창") : title, minimized: mini, element: w, frame: frame, pid: app.processIdentifier)
        }
        // z-order 대신 생성 순서(창 ID)로 고정해 미리보기 카드가 뒤섞이지 않게 한다
        return refs.sorted { $0.windowID < $1.windowID }
    }


    /// Dock 접근성 트리에서 배지(읽지 않은 수 등)를 읽는다.
    static func dockBadges() -> [String: String] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [:] }
        let ax = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        var out: [String: String] = [:]
        let children: [AXUIElement] = attr(ax, kAXChildrenAttribute) ?? []
        for list in children {
            let items: [AXUIElement] = attr(list, kAXChildrenAttribute) ?? []
            for item in items {
                guard let label: String = attr(item, "AXStatusLabel"), !label.isEmpty,
                      let url: URL = attr(item, kAXURLAttribute) else { continue }
                out[url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path] = label
            }
        }
        return out
    }

    static func readBattery() -> (Int, Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            return (cur * 100 / max, (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue)
        }
        return nil
    }

    // MARK: 동작

    func click(_ item: AppItem, anchor: CGRect) {
        guard let app = item.running else { launch(item.path); return }
        if item.windows.count >= 2 {
            // 창이 여러 개면 골라서 띄우는 오버레이
            PreviewController.shared.toggleChooser(item: item, anchor: anchor)
            return
        }
        PreviewController.shared.hide()
        if app.processIdentifier == frontPID && !app.isHidden && item.windows.first.map({ !$0.minimized }) ?? true {
            app.hide()   // Windows처럼 앞에 있는 앱을 다시 누르면 내린다
        } else if let w = item.windows.first {
            focus(w, app: app)
        } else {
            launch(item.path)   // 창이 없으면 reopen → 새 창
        }
        refreshSoon()
    }

    /// 고른 창 하나만 맨 앞으로 올린다(그 앱의 다른 창은 제자리).
    /// kAXFrontmost·app.activate()는 Dock 아이콘을 누른 것처럼 앱의 창을 전부 올리므로 쓰지 않는다.
    /// 대신 WindowServer(SkyLight)에 '이 창을 가진 프로세스를 앞으로, 이 창을 키 창으로'를 직접 알린다
    /// (AltTab·Hammerspoon 등 창 전환 앱이 쓰는 방식). 심볼을 못 찾으면 예전 방식으로 돌아간다.
    func focus(_ w: WindowRef, app given: NSRunningApplication) {
        lastSwitchRequest = Date()
        // 같은 .app의 다른 프로세스 창일 수 있으니 창 주인 프로세스를 올린다
        let app = (w.pid != 0 && w.pid != given.processIdentifier)
            ? NSRunningApplication(processIdentifier: w.pid) ?? given : given
        if w.minimized { AXUIElementSetAttributeValue(w.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
        if app.isHidden { app.unhide() }
        if w.windowID != 0, WindowFront.raise(pid: app.processIdentifier, windowID: w.windowID) {
            AXUIElementSetAttributeValue(w.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(w.element, kAXRaiseAction as CFString)
        } else {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(w.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(w.element, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            app.activate(options: [])
        }
        refreshSoon()
    }

    func minimize(_ w: WindowRef) {
        AXUIElementSetAttributeValue(w.element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        refreshSoon(0.3)
    }

    func close(_ w: WindowRef) {
        if let btn = Self.element(w.element, kAXCloseButtonAttribute) {
            AXUIElementPerformAction(btn, kAXPressAction as CFString)
        }
        refreshSoon(0.3)
    }

    func refreshSoon(_ t: Double = 0.15) {
        DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.refresh() }
    }

    func launch(_ path: String) {
        lastSwitchRequest = Date()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: cfg)
    }

    // MARK: 고정·구분선

    func togglePin(_ path: String) {
        if let i = pinnedEntries.firstIndex(of: path) { pinnedEntries.remove(at: i) } else { pinnedEntries.append(path) }
    }

    /// key(앱 경로 또는 구분선)를 target 앞으로 옮긴다. target이 고정 목록에 없으면 맨 뒤로. 고정 안 된 앱은 고정된다.
    func move(_ key: String, before target: String?) {
        guard key != target else { return }
        var p = pinnedEntries
        if let i = p.firstIndex(of: key) { p.remove(at: i) }
        if let t = target, let j = p.firstIndex(of: t) { p.insert(key, at: j) } else { p.append(key) }
        pinnedEntries = p
    }

    /// 바에서 끌어 놓은 자리로 옮긴다. `order`는 그 바에 보이는 항목 순서다.
    /// 고정 안 된 실행 중 앱은 늘 고정 앱 뒤에 그려지므로, 그 사이(또는 맨 끝)에 놓으면
    /// 놓은 자리 앞에 있는 고정 안 된 앱도 같이 고정해야 순서가 화면에 남는다.
    /// 예: [A, B, YouTube Music | X, Y](X·Y 미고정)에서 YouTube Music을 Y 뒤에 놓으면 고정 목록이 [A, B, X, Y, YouTube Music]이 된다.
    func place(_ key: String, before target: String?, order: [String]) {
        guard key != target else { return }
        var p = pinnedEntries
        p.removeAll { $0 == key }
        if let t = target, let j = p.firstIndex(of: t) {
            p.insert(key, at: j)
        } else {
            let end = target.flatMap { order.firstIndex(of: $0) } ?? order.count
            for id in order[..<end] where id != key && !p.contains(id) { p.append(id) }
            p.append(key)
        }
        pinnedEntries = p
    }

    func addDivider(after path: String) {
        var p = pinnedEntries
        if !p.contains(path) { p.append(path) }
        let i = p.firstIndex(of: path)!
        if i + 1 < p.count, isDividerKey(p[i + 1]) { return }   // 이미 있으면 중복 추가 안 함
        p.insert("divider:" + UUID().uuidString, at: i + 1)
        pinnedEntries = p
    }

    func addDividerAtEnd() {
        if let last = pinnedEntries.last, isDividerKey(last) { return }
        pinnedEntries.append("divider:" + UUID().uuidString)
    }

    func removeDivider(_ key: String) { pinnedEntries.removeAll { $0 == key } }
    func removeAllDividers() { pinnedEntries.removeAll { isDividerKey($0) } }

    func setAlwaysShow(_ path: String, _ on: Bool) {
        if on { alwaysShow.insert(path) } else { alwaysShow.remove(path) }
    }

    /// 재생/이전/다음 미디어 키를 시스템에 보낸다.
    func mediaKey(_ key: Int32) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((key << 16) | ((down ? 0xa : 0xb) << 8))
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                               windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }
}


// MARK: - 창 하나만 앞으로(SkyLight 비공개 API, 런타임에 찾아 쓴다)
enum WindowFront {
    private typealias SetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> CGError
    private typealias PostEventFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private typealias GetPSNFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    private static let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let hi = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
    private static let setFront: SetFrontFn? = sym(sky, "_SLPSSetFrontProcessWithOptions")
    private static let postEvent: PostEventFn? = sym(sky, "SLPSPostEventRecordTo")
    private static let getPSN: GetPSNFn? = sym(hi, "GetProcessForPID")

    private static func sym<T>(_ h: UnsafeMutableRawPointer?, _ name: String) -> T? {
        guard let h, let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    /// 성공하면 true
    static func raise(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let setFront, let postEvent, let getPSN else { return false }
        var psn = ProcessSerialNumber()
        guard getPSN(pid, &psn) == noErr else { return false }
        // 0x200 = kCPSUserGenerated: 사용자가 한 것처럼(창 하나만 앞으로)
        guard setFront(&psn, windowID, 0x200) == .success else { return false }
        // 그 창을 키 창으로 만드는 이벤트 레코드(마우스 다운·업 한 쌍처럼 보낸다)
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        var wid = windowID
        withUnsafeBytes(of: &wid) { for (k, b) in $0.enumerated() { bytes[0x3c + k] = b } }
        for k in 0..<0x10 { bytes[0x20 + k] = 0xff }
        bytes[0x08] = 0x01
        _ = postEvent(&psn, &bytes)
        bytes[0x08] = 0x02
        _ = postEvent(&psn, &bytes)
        return true
    }
}
