import AppKit
import SwiftUI

// MARK: - 알트탭 창 전환기
// ⌥Tab(설정으로 ⌘Tab)을 누르고 있는 동안 창(또는 앱)을 늘어놓고, 손을 떼면 고른 창으로 간다.
//   Tab / ⇧Tab, ← → ↑ ↓ : 고르기     Return : 바로 가기     Esc : 취소
//   ⌥` : 지금 앱의 창끼리만 돌기    W : 고른 창 닫기      Q : 고른 앱 종료      H : 고른 앱 가리기    1~9 : 그 번호로 이동
//   마우스 : 설정(altTabMouse)에 따라 올리면 고르기 / 눌러야 고르기 / 안 씀
// 순서는 화면 앞쪽 창부터(macOS z-order) → 가려진·숨긴 앱 창 → 최소화된 창 → (설정 시) 창 없는 앱.
// 짧게 ⌥Tab 한 번이면 화면을 띄우지 않고 직전 창으로 간다.
// 키는 CGEventTap으로 가로챈다(손쉬운 사용 권한 필요). 창 목록·썸네일은 바가 이미 들고 있는 것을 쓴다.
// 설정 키는 전부 SettingsSpec.swift '창 전환' 항목에 등록돼 있다.

enum SwitcherPrefs {
    static let enabled = "altTabEnabled"
    static let modifier = "altTabModifier"
    static let layout = "altTabLayout"            // grid | list
    static let thumbnails = "altTabThumbnails"    // grid에서 썸네일
    static let thumbSize = "altTabThumbnailSize"  // small | medium | large
    static let listPreview = "altTabListPreview"  // list에서 오른쪽 큰 미리보기
    static let unit = "altTabUnit"                // windows | apps
    static let scope = "altTabScope"              // all | screen
    static let minimized = "altTabIncludeMinimized"
    static let hidden = "altTabIncludeHidden"
    static let windowless = "altTabIncludeWindowlessApps"
    static let exclude = "altTabExcludeApps"
    static let sameAppKey = "altTabSameAppKey"
    static let delay = "altTabShowDelay"
    static let mouse = "altTabMouse"              // hover | click | off
    static let screen = "altTabScreen"            // mouse | active | main
}

struct SwitchItem: Identifiable {
    let id: String
    let window: WindowRef?          // nil = 창 없는 앱(고르면 앱을 열어 새 창)
    let app: NSRunningApplication
    let appName: String
    let icon: NSImage
    let state: State
    var windowCount = 1
    enum State { case visible, background, minimized, hidden, windowless }

    var title: String { window?.title ?? appName }
    var badge: String? {
        switch state {
        case .visible: return nil
        case .background: return "뒤에 있음"
        case .minimized: return "최소화"
        case .hidden: return "가려짐"
        case .windowless: return "창 없음"
        }
    }
}

final class SwitcherModel: ObservableObject {
    @Published var items: [SwitchItem] = []
    @Published var selected = 0
    @Published var thumbs: [CGWindowID: NSImage] = [:]
    var showThumbs = true
    var list = false
    /// 목록 모드 오른쪽의 큰 미리보기 카드(썸네일 설정을 따른다)
    var listPreview = false
    var appsUnit = false
    var mouse = "hover"
    /// 전환기가 뜬 순간의 커서 위치. 커서가 여기서 실제로 움직이기 전에는 호버로 고르지 않는다
    /// (뜨자마자 커서 밑 카드가 선택을 가로채던 문제).
    var mouseAtShow = NSPoint.zero
    var mouseArmed = false

    func hover(_ i: Int, _ inside: Bool) {
        guard inside, mouse == "hover" else { return }
        if !mouseArmed {
            let p = NSEvent.mouseLocation
            guard hypot(p.x - mouseAtShow.x, p.y - mouseAtShow.y) > 4 else { return }
            mouseArmed = true
        }
        if selected != i { selected = i }
    }
}

private let switcherTapCallback: CGEventTapCallBack = { _, type, event, _ in
    let s = WindowSwitcher.shared
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        s.reenableTap()
        return Unmanaged.passUnretained(event)
    }
    return s.handle(type, event) ? nil : Unmanaged.passUnretained(event)
}

final class WindowSwitcher {
    static let shared = WindowSwitcher()
    let model = SwitcherModel()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retry: Timer?
    private(set) var active = false
    private var sticky = false
    private var panel: GlassPanel?
    private var showWork: DispatchWorkItem?
    private var clickMonitor: Any?
    private var moveMonitor: Any?
    private var screenAtBegin: NSScreen?

    private var d: UserDefaults { .standard }
    private func bool(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) as? Bool ?? def }
    private func str(_ k: String, _ def: String) -> String { d.string(forKey: k) ?? def }
    var enabled: Bool { bool(SwitcherPrefs.enabled, true) }
    var useCommand: Bool { str(SwitcherPrefs.modifier, "option") == "command" }

    // MARK: 키 가로채기

    /// 설정과 권한 상태에 맞춰 탭을 켜거나 끈다. 권한이 아직 없으면 5초마다 다시 본다.
    func syncTap() {
        retry?.invalidate(); retry = nil
        guard enabled || WaitCycle.shared.enabled else { removeTap(); return }
        guard tap == nil else { return }
        guard AXIsProcessTrusted() else {
            retry = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in self?.syncTap() }
            return
        }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask), callback: switcherTapCallback, userInfo: nil) else {
            retry = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in self?.syncTap() }
            return
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func removeTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        tap = nil; source = nil
        if active { cancel() }
    }

    var tapInstalled: Bool { tap != nil }

    func reenableTap() { if let tap { CGEvent.tapEnable(tap: tap, enable: true) } }

    /// true를 돌려주면 그 키 입력은 다른 앱으로 가지 않는다.
    func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if !active, WaitCycle.shared.handle(type, e) { return true }
        guard enabled else { return false }
        let f = e.flags
        let held = useCommand ? f.contains(.maskCommand) : f.contains(.maskAlternate)
        let key = e.getIntegerValueField(.keyboardEventKeycode)
        let clean = !f.contains(.maskControl) && (useCommand || !f.contains(.maskCommand))
        switch type {
        case .keyDown:
            if key == 48, held, clean {
                if active { move(f.contains(.maskShift) ? -1 : 1) } else { begin(reverse: f.contains(.maskShift), sameApp: false) }
                return true
            }
            if key == 50, held, clean, bool(SwitcherPrefs.sameAppKey, true) {   // ` 키
                if active { move(f.contains(.maskShift) ? -1 : 1) } else { begin(reverse: f.contains(.maskShift), sameApp: true) }
                return true
            }
            guard active else { return false }
            switch key {
            case 53: cancel()
            case 36, 76: commit()
            case 123, 126: move(-1)
            case 124, 125: move(1)
            case 13: closeSelected()
            case 12: quitSelected()
            case 4: hideSelected()
            default:
                // 1~9: 그 번호 항목으로 바로 이동(목록 보기에 번호가 보인다)
                let digits: [Int64: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8]
                if let i = digits[key] { choose(i) }
            }
            return true
        case .keyUp:
            return active
        case .flagsChanged:
            if active, !sticky, !held { commit() }
            return false
        default:
            return false
        }
    }

    // MARK: 동작

    func begin(reverse: Bool, sameApp: Bool) {
        let items = collect(sameApp: sameApp)
        guard !items.isEmpty else { return }
        model.list = str(SwitcherPrefs.layout, "grid") == "list"
        model.showThumbs = !model.list && bool(SwitcherPrefs.thumbnails, true)
        model.listPreview = model.list && bool(SwitcherPrefs.listPreview, true)
        model.appsUnit = !sameApp && str(SwitcherPrefs.unit, "windows") == "apps"
        model.mouse = str(SwitcherPrefs.mouse, "hover")
        model.mouseAtShow = NSEvent.mouseLocation
        model.mouseArmed = false
        model.items = items
        model.selected = items.count > 1 ? (reverse ? items.count - 1 : 1) : 0
        screenAtBegin = targetScreen()
        active = true
        // 짧게 한 번 누르고 떼면 화면에 띄우지 않고 바로 직전 창으로 간다(깜빡임 방지)
        let delay = sticky ? 0 : (d.object(forKey: SwitcherPrefs.delay) as? Double ?? 0.13)
        let w = DispatchWorkItem { [weak self] in self?.show() }
        showWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
        loadThumbs()
    }

    /// 수정키 없이 띄워 두는 모드(aguactl switcher, 테스트용). Esc·Return·클릭으로 끝난다.
    func showSticky() {
        if active { cancel() }
        sticky = true
        begin(reverse: false, sameApp: false)
        if !active { sticky = false }
    }

    func move(_ by: Int) {
        guard !model.items.isEmpty else { return }
        let n = model.items.count
        model.selected = ((model.selected + by) % n + n) % n
    }

    func commit() {
        guard active else { return }
        let i = model.selected
        let item = model.items.indices.contains(i) ? model.items[i] : nil
        finish()
        guard let item else { return }
        if let w = item.window { BarModel.shared.focus(w, app: item.app) }
        else if let p = item.app.bundleURL?.path { BarModel.shared.launch(p) }
    }

    func cancel() { finish() }

    func choose(_ i: Int) {
        guard model.items.indices.contains(i) else { return }
        model.selected = i
        commit()
    }

    private func finish() {
        active = false
        sticky = false
        showWork?.cancel(); showWork = nil
        for m in [clickMonitor, moveMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(m) }
        clickMonitor = nil; moveMonitor = nil
        guard let p = panel else { return }
        panel = nil
        NSAnimationContext.runAnimationGroup({ c in c.duration = 0.1; p.animator().alphaValue = 0 }) { p.orderOut(nil) }
    }

    private var current: SwitchItem? { model.items.indices.contains(model.selected) ? model.items[model.selected] : nil }

    private func closeSelected() {
        guard let it = current, let w = it.window else { return }
        BarModel.shared.close(w)
        remove { $0.id == it.id }
    }

    private func quitSelected() {
        guard let app = current?.app else { return }
        app.terminate()
        remove { $0.app.processIdentifier == app.processIdentifier }
    }

    private func hideSelected() {
        guard let app = current?.app else { return }
        app.hide()
        remove { $0.app.processIdentifier == app.processIdentifier }
    }

    private func remove(_ pred: (SwitchItem) -> Bool) {
        model.items.removeAll(where: pred)
        if model.items.isEmpty { cancel(); return }
        model.selected = min(model.selected, model.items.count - 1)
        if panel != nil { layout(animated: true) }
    }

    // MARK: 창 목록

    func collect(sameApp: Bool) -> [SwitchItem] {
        let me = ProcessInfo.processInfo.processIdentifier
        let excluded = Set(d.stringArray(forKey: SwitcherPrefs.exclude) ?? [])
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var refs: [CGWindowID: (WindowRef, AppItem)] = [:]
        var windowless: [AppItem] = []
        for case .app(let item) in BarModel.shared.entries {
            guard let app = item.running, app.processIdentifier != me, !excluded.contains(item.path) else { continue }
            if sameApp && app.processIdentifier != frontPID { continue }
            if item.windows.isEmpty { windowless.append(item) }
            for w in item.windows { refs[w.windowID] = (w, item) }
        }
        // 화면 앞쪽부터의 순서(z-order)
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var order: [CGWindowID] = []
        for o in info where (o[kCGWindowLayer as String] as? Int) == 0 {
            if let id = o[kCGWindowNumber as String] as? CGWindowID { order.append(id) }
        }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let includeMin = bool(SwitcherPrefs.minimized, true)
        let includeHidden = bool(SwitcherPrefs.hidden, true)
        let area = str(SwitcherPrefs.scope, "all") == "screen" ? Self.mouseScreenAX() : nil

        var out: [(Int, SwitchItem)] = []
        for (id, (w, item)) in refs {
            guard let app = item.running else { continue }
            if w.minimized && !includeMin { continue }
            if app.isHidden && !includeHidden { continue }
            if let area, !w.minimized, w.frame != .zero, !area.intersects(w.frame) { continue }
            let state: SwitchItem.State = w.minimized ? .minimized : app.isHidden ? .hidden : rank[id] != nil ? .visible : .background
            let key = w.minimized ? 200_000 + Int(id) : rank[id] ?? (100_000 + Int(id))
            out.append((key, SwitchItem(id: w.id, window: w, app: app, appName: item.name, icon: item.icon, state: state)))
        }
        var items = out.sorted { $0.0 < $1.0 }.map(\.1)

        // 앱 단위: 앱마다 가장 앞 창 하나로 접고 창 개수를 붙인다
        if !sameApp && str(SwitcherPrefs.unit, "windows") == "apps" {
            var seen: [pid_t: Int] = [:]
            var folded: [SwitchItem] = []
            for it in items {
                if let i = seen[it.app.processIdentifier] { folded[i].windowCount += 1; continue }
                seen[it.app.processIdentifier] = folded.count
                folded.append(it)
            }
            items = folded
        }
        if !sameApp && bool(SwitcherPrefs.windowless, false) {
            for item in windowless {
                guard let app = item.running, app.activationPolicy == .regular else { continue }
                items.append(SwitchItem(id: "app:" + item.path, window: nil, app: app, appName: item.name, icon: item.icon,
                                        state: .windowless, windowCount: 0))
            }
        }
        return Array(items.prefix(60))
    }

    /// 마우스가 있는 화면을 AX 좌표(주 화면 왼쪽 위 원점, 아래로 +y)로
    static func mouseScreenAX() -> CGRect? {
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { $0.frame.contains(m) }), let main = NSScreen.screens.first else { return nil }
        return CGRect(x: s.frame.minX, y: main.frame.maxY - s.frame.maxY, width: s.frame.width, height: s.frame.height)
    }

    private func loadThumbs() {
        guard model.showThumbs || model.listPreview else { return }
        var ids = model.items.compactMap { $0.state == .minimized ? nil : $0.window?.windowID }.filter { $0 != 0 }
        // 목록 미리보기는 고른 항목부터 찍어야 바로 보인다
        if model.listPreview, model.items.indices.contains(model.selected), let w = model.items[model.selected].window?.windowID,
           let i = ids.firstIndex(of: w) { ids.remove(at: i); ids.insert(w, at: 0) }
        let m = model
        let px: CGFloat = model.listPreview ? 820 : 460
        Task { @MainActor in
            for id in ids { if let c = ThumbnailStore.shared.cached(id) { m.thumbs[id] = c } }
            await ThumbnailStore.shared.capture(ids, pixelWidth: px) { id, img in m.thumbs[id] = img }
        }
    }

    // MARK: 화면

    static var card: CGSize {
        switch UserDefaults.standard.string(forKey: SwitcherPrefs.thumbSize) ?? "medium" {
        case "small": return CGSize(width: 184, height: 150)
        case "large": return CGSize(width: 300, height: 232)
        default: return CGSize(width: 236, height: 186)
        }
    }
    /// 썸네일을 끈 격자(아이콘 타일)
    static let tile = CGSize(width: 120, height: 112)
    static let rowHeight: CGFloat = 42
    static let listWidth: CGFloat = 560
    /// 목록 모드: 미리보기를 붙이면 목록은 좁게, 오른쪽에 큰 미리보기 카드
    static let listNarrow: CGFloat = 400
    static let previewWidth: CGFloat = 440
    static let previewMinHeight: CGFloat = 380
    static let gap: CGFloat = 12
    static let pad: CGFloat = 22
    /// 아래 유리 알약 줄(44) + 카드와의 간격(10)
    static let footer: CGFloat = 54

    /// 전환기를 띄울 화면: 마우스가 있는 화면(기본) · 앞 앱이 있는 화면 · 주 화면
    private func targetScreen() -> NSScreen {
        let fallback = NSScreen.main ?? NSScreen.screens[0]
        switch str(SwitcherPrefs.screen, "mouse") {
        case "main":
            return NSScreen.screens.first ?? fallback
        case "active":
            if let w = model.items.first?.window, let main = NSScreen.screens.first {
                let r = CGRect(x: w.frame.minX, y: main.frame.maxY - w.frame.maxY, width: w.frame.width, height: w.frame.height)
                if let s = NSScreen.screens.max(by: { $0.frame.intersection(r).area < $1.frame.intersection(r).area }), s.frame.intersects(r) { return s }
            }
            return fallback
        default:
            let m = NSEvent.mouseLocation
            return NSScreen.screens.first { $0.frame.contains(m) } ?? fallback
        }
    }

    private func panelSize(on screen: NSScreen) -> (cols: Int, size: NSSize) {
        let n = max(model.items.count, 1)
        let vf = screen.visibleFrame
        if model.list {
            let rows = CGFloat(n)
            // 미리보기를 붙이면 목록은 11줄까지만 보이고 나머지는 스크롤(미리보기 카드가 빈 채로 길어지지 않게)
            let shown = model.listPreview ? min(rows, 11) : rows
            let body = max(shown * Self.rowHeight + 20, model.listPreview ? Self.previewMinHeight : 0)
            let h = min(body + Self.footer, vf.height * 0.75)
            let w = model.listPreview ? Self.listNarrow + 10 + Self.previewWidth : Self.listWidth
            return (1, NSSize(width: w, height: h))
        }
        let cell = model.showThumbs ? Self.card : Self.tile
        let maxW = vf.width * 0.88 - Self.pad * 2
        let fit = max(1, Int((maxW + Self.gap) / (cell.width + Self.gap)))
        let cols = min(n, fit, model.showThumbs ? 7 : 10)
        let rows = Int(ceil(Double(n) / Double(cols)))
        let w = CGFloat(cols) * cell.width + CGFloat(cols - 1) * Self.gap + Self.pad * 2
        let h = CGFloat(rows) * cell.height + CGFloat(rows - 1) * Self.gap + Self.pad * 2 + Self.footer
        return (cols, NSSize(width: max(w, 420), height: min(h, vf.height * 0.9)))
    }

    private func layout(animated: Bool) {
        guard let panel else { return }
        let screen = screenAtBegin ?? targetScreen()
        let g = panelSize(on: screen)
        let r = NSRect(x: screen.frame.midX - g.size.width / 2, y: screen.frame.midY - g.size.height / 2 + 40,
                       width: g.size.width, height: g.size.height)
        panel.setFrame(Glass.windowFrame(for: r), display: true, animate: animated)
    }

    private func show() {
        guard active, panel == nil else { return }
        let screen = screenAtBegin ?? targetScreen()
        let g = panelSize(on: screen)
        // 시작 메뉴처럼 투명 패널 위에 유리 조각(목록 카드 · 아래 알약 줄)을 띄운다
        let p = GlassPanel(SwitcherView(model: model, columns: g.cols), size: g.size, corner: 22, bare: true)
        p.level = .popUpMenu
        panel = p
        layout(animated: false)
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { c in c.duration = 0.12; p.animator().alphaValue = 1 }
        // 바깥을 누르면 취소
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.cancel()
        }
        // 커서가 실제로 움직이면 그때부터 호버로 고를 수 있다
        moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            guard let m = self?.model, !m.mouseArmed else { return }
            let q = NSEvent.mouseLocation
            if hypot(q.x - m.mouseAtShow.x, q.y - m.mouseAtShow.y) > 4 { m.mouseArmed = true }
        }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

struct SwitcherView: View {
    @ObservedObject var model: SwitcherModel
    let columns: Int

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                listOrGrid
                if model.list && model.listPreview {
                    SwitchPreview(item: model.items.indices.contains(model.selected) ? model.items[model.selected] : nil,
                                  thumb: model.items.indices.contains(model.selected)
                                    ? model.items[model.selected].window.flatMap { model.thumbs[$0.windowID] } : nil,
                                  appsUnit: model.appsUnit)
                        .frame(width: WindowSwitcher.previewWidth)
                }
            }
            hint
        }
    }

    var listOrGrid: some View {
        Group {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    if model.list { list } else { grid }
                }
                .onChange(of: model.selected) { _, i in
                    guard model.items.indices.contains(i) else { return }
                    withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(model.items[i].id, anchor: nil) }
                }
            }
            .padding(model.list ? 10 : WindowSwitcher.pad)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .glassCard(22)
        }
    }

    var grid: some View {
        let cell = model.showThumbs ? WindowSwitcher.card : WindowSwitcher.tile
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell.width), spacing: WindowSwitcher.gap), count: columns),
                         spacing: WindowSwitcher.gap) {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { i, it in
                Group {
                    if model.showThumbs {
                        SwitchCard(item: it, thumb: it.window.flatMap { model.thumbs[$0.windowID] }, selected: i == model.selected,
                                   appsUnit: model.appsUnit)
                    } else {
                        SwitchTile(item: it, selected: i == model.selected, appsUnit: model.appsUnit)
                    }
                }
                .id(it.id)
                .alwaysHover { model.hover(i, $0) }
                .onTapGesture { if model.mouse != "off" { WindowSwitcher.shared.choose(i) } }
            }
        }
    }

    var list: some View {
        VStack(spacing: 2) {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { i, it in
                SwitchRow(item: it, selected: i == model.selected, appsUnit: model.appsUnit, index: i)
                    .id(it.id)
                    .alwaysHover { model.hover(i, $0) }
                    .onTapGesture { if model.mouse != "off" { WindowSwitcher.shared.choose(i) } }
            }
        }
    }

    /// 아래 줄: 왼쪽은 고른 항목을 보여 주는 유리 알약(시작 메뉴 검색창 자리), 오른쪽은 단축키 알약.
    var hint: some View {
        let sel = model.items.indices.contains(model.selected) ? model.items[model.selected] : nil
        return HStack(spacing: 10) {
            HStack(spacing: 9) {
                if model.list && model.listPreview {
                    Text(model.appsUnit ? "앱 \(model.items.count)개" : "창 \(model.items.count)개")
                        .font(.system(size: 12.5, weight: .semibold))
                    KeyCap(key: "Tab", label: "다음"); KeyCap(key: "⇧Tab", label: "이전"); KeyCap(key: "1–9", label: "바로 가기")
                } else if let sel {
                    Image(nsImage: sel.icon).resizable().frame(width: 20, height: 20)
                    Text(sel.appName).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    if sel.window != nil, !model.appsUnit {
                        Text(sel.title).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .glassCard(22)
            HStack(spacing: 4) {
                KeyCap(key: "W", label: "닫기"); KeyCap(key: "Q", label: "종료"); KeyCap(key: "H", label: "가리기"); KeyCap(key: "Esc", label: "취소")
            }
            .padding(.horizontal, 8)
            .frame(height: 44)
            .glassCard(22)
        }
    }
}

/// 단축키 안내 한 칸: 글쇠 모양 작은 면 + 설명
struct KeyCap: View {
    let key: String
    let label: String
    var body: some View {
        HStack(spacing: 4) {
            Text(key).font(.system(size: 10, weight: .semibold).monospaced())
                .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Ink.chip))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Ink.line, lineWidth: 0.5))
            Text(label).font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
    }
}

/// 선택 표시: 시작 메뉴와 같은 또렷한 유리 렌즈(회색 면·파란 강조는 쓰지 않는다)
private struct SelectionBackground: ViewModifier {
    let selected: Bool
    let corner: CGFloat
    func body(content: Content) -> some View {
        content.glassLens(selected, corner: corner)
    }
}

struct StateBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 9.5, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.12)))
            .foregroundStyle(.secondary)
    }
}

struct SwitchCard: View {
    let item: SwitchItem
    let thumb: NSImage?
    let selected: Bool
    let appsUnit: Bool

    var body: some View {
        let card = WindowSwitcher.card
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06))
                if let thumb {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                        .padding(8)
                        .opacity(item.state == .visible ? 1 : 0.75)
                } else {
                    Image(nsImage: item.icon).resizable().frame(width: 64, height: 64)
                        .opacity(item.state == .minimized ? 0.6 : 1)
                }
                if let b = item.badge {
                    StateBadge(text: b).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(8)
                }
            }
            .frame(height: card.height - 46)
            HStack(spacing: 6) {
                Image(nsImage: item.icon).resizable().frame(width: 18, height: 18)
                Text(appsUnit ? item.appName : item.title).font(.system(size: 11.5, weight: selected ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength: 0)
                if appsUnit, item.windowCount > 1 {
                    Text("\(item.windowCount)").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(7)
        .frame(width: card.width, height: card.height)
        .modifier(SelectionBackground(selected: selected, corner: 14))
        .scaleEffect(selected ? 1.0 : 0.97)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: selected)
        .contentShape(Rectangle())
    }
}

/// 썸네일을 끈 격자: 큰 아이콘 + 이름(macOS ⌘Tab처럼)
struct SwitchTile: View {
    let item: SwitchItem
    let selected: Bool
    let appsUnit: Bool
    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Image(nsImage: item.icon).resizable().frame(width: 64, height: 64)
                    .opacity(item.state == .minimized || item.state == .windowless ? 0.55 : 1)
                if appsUnit, item.windowCount > 1 {
                    Text("\(item.windowCount)").font(.system(size: 10, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.2))).offset(x: 6, y: -4)
                }
            }
            Text(appsUnit || item.window == nil ? item.appName : item.title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular)).lineLimit(2).multilineTextAlignment(.center)
        }
        .padding(8)
        .frame(width: WindowSwitcher.tile.width, height: WindowSwitcher.tile.height)
        .modifier(SelectionBackground(selected: selected, corner: 14))
        .contentShape(Rectangle())
    }
}

/// 목록 보기 한 줄: 아이콘 · 창 제목 · 앱 이름 · 상태
struct SwitchRow: View {
    let item: SwitchItem
    let selected: Bool
    let appsUnit: Bool
    let index: Int
    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: item.icon).resizable().frame(width: 24, height: 24)
                .opacity(item.state == .minimized || item.state == .windowless ? 0.55 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(appsUnit || item.window == nil ? item.appName : item.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular)).lineLimit(1)
                // 창 제목이 앱 이름과 같으면(YouTube/YouTube) 둘째 줄을 생략한다
                if !appsUnit, item.window != nil, item.title != item.appName {
                    Text(item.appName).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if appsUnit, item.windowCount > 1 {
                Text("창 \(item.windowCount)개").font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            if let b = item.badge { StateBadge(text: b) }
            if index < 9 {
                Text("\(index + 1)").font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.tertiary).frame(width: 12)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: WindowSwitcher.rowHeight - 2)
        .modifier(SelectionBackground(selected: selected, corner: 12))
        .contentShape(Rectangle())
    }
}


/// 목록 모드 오른쪽의 큰 미리보기: 고른 창의 썸네일을 크게, 아래에 앱·제목·상태.
/// 예: 목록에서 "Slack — 0-notification" 줄을 고르면 그 창의 실제 모습이 카드 위쪽을 채우고, 아래에 Slack 아이콘·이름·창 제목이 나온다.
struct SwitchPreview: View {
    let item: SwitchItem?
    let thumb: NSImage?
    let appsUnit: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Ink.chip)
                if let thumb {
                    Image(nsImage: thumb).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                        .padding(10)
                        .id(item?.id).transition(.opacity)
                } else if let item {
                    VStack(spacing: 8) {
                        Image(nsImage: item.icon).resizable().frame(width: 72, height: 72)
                        Text(item.state == .windowless ? "창 없음 · 고르면 새 창" : item.state == .minimized ? "최소화된 창" : "미리보기 없음")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                    .id(item.id).transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeOut(duration: 0.12), value: item?.id)
            if let item {
                HStack(spacing: 10) {
                    Image(nsImage: item.icon).resizable().frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.appName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if !appsUnit, item.window != nil, item.title != item.appName {
                            Text(item.title).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                        } else if appsUnit, item.windowCount > 1 {
                            Text("창 \(item.windowCount)개").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if let b = item.badge { StateBadge(text: b) }
                }
                .padding(.horizontal, 6)
            }
        }
        .padding(12)
        .frame(maxHeight: .infinity)
        .glassCard(22)
    }
}
