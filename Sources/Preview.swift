import AppKit
import SwiftUI
import ScreenCaptureKit
import Combine

// MARK: - 썸네일 캡처
// 성능 원칙: 미리보기가 떠 있는 동안에만, 카드 크기(2배)로만, 창별 병렬로 캡처하고 짧게 캐시한다.

@MainActor
final class ThumbnailStore {
    static let shared = ThumbnailStore()
    private var cache: [CGWindowID: (image: NSImage, at: Date)] = [:]
    private var content: SCShareableContent?
    private var contentAt = Date.distantPast
    private var loadingContent: Task<SCShareableContent?, Never>?

    var permitted: Bool { CGPreflightScreenCaptureAccess() }

    func cached(_ id: CGWindowID) -> NSImage? { cache[id]?.image }

    private func shareable(maxAge: TimeInterval) async -> SCShareableContent? {
        if let c = content, Date().timeIntervalSince(contentAt) < maxAge { return c }
        if let t = loadingContent { return await t.value }
        let t = Task { try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) }
        loadingContent = t
        let c = await t.value
        loadingContent = nil
        if let c { content = c; contentAt = Date() }
        return c ?? content
    }

    func shareableWindow(_ id: CGWindowID, maxAge: TimeInterval) async -> SCWindow? {
        await shareable(maxAge: maxAge)?.windows.first { $0.windowID == id }
    }

    /// 주어진 창들의 썸네일을 병렬로 캡처해 콜백으로 하나씩 넘긴다.
    func capture(_ ids: [CGWindowID], pixelWidth: CGFloat, onImage: @escaping (CGWindowID, NSImage) -> Void) async {
        guard permitted, !ids.isEmpty else { return }
        var sc = await shareable(maxAge: 3)
        if let s = sc, !ids.allSatisfy({ id in s.windows.contains { $0.windowID == id } }) {
            sc = await shareable(maxAge: 0)   // 새 창이 생겼으면 목록만 다시 받는다
        }
        guard let sc else { return }
        let targets = ids.compactMap { id in sc.windows.first { $0.windowID == id } }
        await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
            for w in targets {
                group.addTask {
                    let filter = SCContentFilter(desktopIndependentWindow: w)
                    let cfg = SCStreamConfiguration()
                    let scale = min(1, pixelWidth / max(w.frame.width, 1))
                    cfg.width = max(Int(w.frame.width * scale), 2)
                    cfg.height = max(Int(w.frame.height * scale), 2)
                    cfg.showsCursor = false
                    cfg.ignoreShadowsSingleWindow = true
                    let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                    return (w.windowID, img)
                }
            }
            for await (id, img) in group {
                guard let img else { continue }
                let ns = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
                cache[id] = (ns, Date())
                onImage(id, ns)
            }
        }
        // 오래된 캐시 정리
        cache = cache.filter { Date().timeIntervalSince($0.value.at) < 30 }
    }
}

extension ThumbnailStore {
    /// 피크용: 창 하나를 실제 크기(레티나)로 캡처하고 화면상 위치(좌상단 기준)를 함께 돌려준다.
    func fullCapture(_ id: CGWindowID) async -> (NSImage, CGRect)? {
        guard permitted else { return nil }
        var w = await shareableWindow(id, maxAge: 1)
        if w == nil { w = await shareableWindow(id, maxAge: 0) }
        guard let w else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let cfg = SCStreamConfiguration()
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        cfg.width = max(Int(w.frame.width * scale), 2)
        cfg.height = max(Int(w.frame.height * scale), 2)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }
        return (NSImage(cgImage: img, size: w.frame.size), w.frame)
    }
}

// MARK: - 미리보기 / 창 선택 오버레이

final class PreviewController: ObservableObject {
    static let shared = PreviewController()

    @Published var item: AppItem?
    @Published var chooser = false          // 클릭으로 연 '창 선택' 모드(마우스가 떠나도 유지)
    @Published var images: [CGWindowID: NSImage] = [:]
    @Published var uncapturable: Set<CGWindowID> = []
    @Published var selectedIndex: Int?
    /// 지금 보여 주는 앱에 붙은 위젯 화면(세션 목록, 액션 등)
    @Published var sections: [WidgetSection] = []
    private var widgetSub: AnyCancellable?
    /// 오버레이 안쪽 폭(위젯 화면 높이 계산에 쓴다)
    private(set) var panelWidth: CGFloat = 366

    static let cardWidth: CGFloat = 230
    static let thumbHeight: CGFloat = 140
    /// 오버레이 기둥의 최소 폭
    static let columnWidth: CGFloat = 480
    /// 머리 알약에 펼칠 액션 칩 수(폭에 맞춰 layoutPanel이 정한다). 나머지는 ⋯ 메뉴로
    @Published var headerChipCount = 2

    private var panel: BarPanel?
    private var anchor = CGRect.zero
    private var hoverIcon = false
    private var hoverPanel = false
    private var showWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    private var captureTask: Task<Void, Never>?
    private var monitors: [Any] = []
    private var lastClosed: (path: String, at: Date)?
    /// 바에서 드래그 중이거나 우클릭 메뉴가 열려 있으면 미리보기를 띄우지 않는다
    var suspended = false
    private(set) var menuOpen = false
    private var peekPanel: NSPanel?
    private var dimPanel: NSPanel?
    private var peekTask: Task<Void, Never>?
    private var peekHideWork: DispatchWorkItem?

    init() {
        // 바에서 우클릭하면 미리보기를 닫는다. 메뉴가 미리보기 밑에 깔리지 않게.
        NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown]) { [weak self] e in
            guard let self else { return e }
            if e.window !== self.panel { self.menuOpen = true; self.hide() }
            return e
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.menuOpen = false
        }
        // 위젯 데이터가 바뀌면 떠 있는 오버레이를 다시 그린다
        widgetSub = WidgetHost.shared.$revision.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self, self.isVisible, let item = self.item else { return }
            self.sections = WidgetHost.shared.sections(for: item)
            if self.sections.isEmpty && item.windows.isEmpty { self.hide() } else { self.layoutPanel() }
        }
    }

    var isVisible: Bool { panel?.isVisible == true && item != nil }

    // 아이콘 호버 진입/이탈
    func iconHover(_ item: AppItem, anchor: CGRect, inside: Bool) {
        hoverIcon = inside
        if inside && (suspended || menuOpen) { return }
        if inside {
            hideWork?.cancel()
            showWork?.cancel()
            guard Self.hasContent(item) else {
                if !chooser { scheduleHide(after: 0.05) }
                return
            }
            if chooser && self.item?.path != item.path { return }   // 선택 모드 중엔 다른 아이콘 호버로 바꾸지 않음
            if isVisible {
                // 이미 떠 있으면 다른 앱으로 바꾸되 '안전 삼각형'으로 의도를 본다(macOS 하위 메뉴와 같은 방식).
                // 옆 아이콘에 들어온 지점을 꼭짓점으로, 오버레이 아래 두 모서리까지 삼각형을 그린다.
                // 커서가 그 안에서 움직이는 동안은 오버레이로 가는 중이라 보고 바꾸지 않는다. 삼각형을 벗어나거나 멈추면 바로 바꾼다.
                // 예: Slack 미리보기를 보다 커서를 오버레이로 올리며 카카오톡을 스쳐도 Slack이 남고, 카카오톡 위로 수평으로 밀면 즉시 바뀐다.
                if self.item?.path == item.path { show(item, anchor: anchor, chooser: chooser); return }
                startAim(item, anchor: anchor)
            } else {
                let w = DispatchWorkItem { [weak self] in
                    guard let self, self.hoverIcon, !self.chooser else { return }   // 클릭으로 연 선택 모드를 덮어쓰지 않음
                    self.show(item, anchor: anchor, chooser: false)
                }
                showWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + BarModel.shared.hoverDelay, execute: w)
            }
        } else {
            showWork?.cancel()
            if aim?.item.path == item.path { stopAim() }
            if !chooser { scheduleHide(after: 0.25) }
        }
    }

    // MARK: 안전 삼각형(호버 의도)

    private var aim: (item: AppItem, anchor: CGRect, apex: NSPoint, last: NSPoint, still: Date, start: Date)?
    private var aimTimer: Timer?

    private func startAim(_ item: AppItem, anchor: CGRect) {
        stopAim()
        let p = NSEvent.mouseLocation
        let now = Date()
        // 꼭짓점을 2pt 아래로: 들어온 자리에서 손떨림 정도로 움직인 것도 삼각형 안으로 본다
        aim = (item, anchor, NSPoint(x: p.x, y: p.y - 2), p, now, now)
        let t = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in self?.aimTick() }
        RunLoop.main.add(t, forMode: .common)
        aimTimer = t
    }

    private func stopAim() { aimTimer?.invalidate(); aimTimer = nil; aim = nil }

    private func aimTick() {
        guard var a = aim, hoverIcon, !hoverPanel, let panel else { stopAim(); return }
        let p = NSEvent.mouseLocation
        let now = Date()
        let g = panel.frame.insetBy(dx: Glass.margin, dy: Glass.margin)
        let toward = Self.inTriangle(p, a.apex, NSPoint(x: g.minX, y: g.minY), NSPoint(x: g.maxX, y: g.minY))
        if hypot(p.x - a.last.x, p.y - a.last.y) > 0.5 { a.still = now }
        a.last = p
        aim = a
        // 삼각형을 벗어났거나, 0.15초 멈췄거나, 0.6초가 지나도 아직 이 아이콘 위면 이 앱으로 바꾼다
        if !toward || now.timeIntervalSince(a.still) > 0.15 || now.timeIntervalSince(a.start) > 0.6 {
            stopAim()
            show(a.item, anchor: a.anchor, chooser: chooser)
        }
    }

    /// 점 p가 삼각형 abc 안(경계 포함)에 있나
    static func inTriangle(_ p: NSPoint, _ a: NSPoint, _ b: NSPoint, _ c: NSPoint) -> Bool {
        func side(_ p1: NSPoint, _ p2: NSPoint, _ p3: NSPoint) -> CGFloat { (p1.x - p3.x) * (p2.y - p3.y) - (p2.x - p3.x) * (p1.y - p3.y) }
        let d1 = side(p, a, b), d2 = side(p, b, c), d3 = side(p, c, a)
        let neg = d1 < 0 || d2 < 0 || d3 < 0, pos = d1 > 0 || d2 > 0 || d3 > 0
        return !(neg && pos)
    }

    /// 창이 있거나 위젯이 보여 줄 게 있으면 오버레이를 띄운다
    static func hasContent(_ item: AppItem) -> Bool {
        (item.running != nil && !item.windows.isEmpty) || !WidgetHost.shared.sections(for: item).isEmpty
    }

    func panelHover(_ inside: Bool) {
        hoverPanel = inside
        if inside { hideWork?.cancel() } else if !chooser { scheduleHide(after: 0.25) }
    }

    func toggleChooser(item: AppItem, anchor: CGRect) {
        if chooser, self.item?.path == item.path { hide(); return }
        if let l = lastClosed, l.path == item.path, Date().timeIntervalSince(l.at) < 0.3 { return }
        show(item, anchor: anchor, chooser: true)
    }

    private func scheduleHide(after t: Double) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.hoverIcon, !self.hoverPanel, !self.chooser else { return }
            self.hide()
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: w)
    }

    func show(_ item: AppItem, anchor: CGRect, chooser: Bool) {
        let changed = self.item?.path != item.path
        self.item = item
        self.anchor = anchor
        self.chooser = chooser
        if changed { selectedIndex = nil }
        // 캐시된 이미지를 바로 보여 주고, 새 캡처로 갱신
        var imgs: [CGWindowID: NSImage] = [:]
        for w in item.windows { if let c = MainActor.assumeIsolated({ ThumbnailStore.shared.cached(w.windowID) }) { imgs[w.windowID] = c } }
        images = imgs
        uncapturable = []
        sections = WidgetHost.shared.sections(for: item)
        layoutPanel()
        startCapture()
        panel?.keepsKeyAfterClick = chooser
        if chooser { installMonitors(); panel?.makeKey() } else { removeMonitors() }
    }

    func hide() {
        if let p = item?.path, chooser { lastClosed = (p, Date()) }
        showWork?.cancel(); hideWork?.cancel(); stopAim()
        captureTask?.cancel(); captureTask = nil
        removeMonitors()
        endPeek()
        chooser = false
        hoverPanel = false
        panel?.orderOut(nil)
        item = nil
    }

    /// 모델 새로 고침 결과를 반영(창이 닫히거나 생기면 카드 갱신)
    func sync(with items: [AppItem]) {
        guard let cur = item else { return }
        guard let fresh = items.first(where: { $0.path == cur.path }), Self.hasContent(fresh) else { hide(); return }
        if fresh.windows.map(\.id) != cur.windows.map(\.id) {
            item = fresh
            sections = WidgetHost.shared.sections(for: fresh)
            layoutPanel()
            if chooser && fresh.windows.count < 2 && fresh.windows.count != cur.windows.count {
                // 선택 모드에서 창이 하나만 남으면 유지(사용자가 직접 고르게)
            }
        } else {
            item = fresh
        }
    }

    func choose(_ w: WindowRef) {
        guard let app = item?.running else { return }
        endPeek()   // 피크를 먼저 걷어야 진짜 창이 바로 보인다
        BarModel.shared.focus(w, app: app)
        hide()
    }

    // MARK: 피크(카드에 호버하면 그 창을 원래 자리에 맨 앞처럼 보여 줌)
    // 실제로 앱을 활성화하면 키 입력·오버레이 포커스를 뺏기므로, Windows처럼 '미리 보여 주기'만 하고
    // 클릭해야 진짜로 앞으로 가져온다. 나머지 화면은 살짝 어둡게.

    func peek(_ w: WindowRef, _ on: Bool) {
        peekTask?.cancel()
        if !on {
            let work = DispatchWorkItem { [weak self] in self?.endPeek() }
            peekHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
            return
        }
        peekHideWork?.cancel()   // 다른 카드로 옮겨 가는 중이면 이전 피크를 유지한 채 바꾼다
        guard !w.minimized, w.windowID != 0, BarModel.shared.thumbnailsEnabled else { endPeek(); return }
        peekTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self else { return }
            guard let (img, frame) = await ThumbnailStore.shared.fullCapture(w.windowID), !Task.isCancelled,
                  self.item != nil else { return }
            self.showPeek(img, frame: frame)
        }
    }

    private func overlayPanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)   // 일반 창 위, 바·미리보기 아래
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        return p
    }

    private func showPeek(_ image: NSImage, frame f: CGRect) {
        guard let primary = NSScreen.screens.first else { return }
        let rect = NSRect(x: f.minX, y: primary.frame.height - f.maxY, width: f.width, height: f.height)
        let screen = NSScreen.screens.first { $0.frame.intersects(rect) } ?? primary

        let dim = dimPanel ?? overlayPanel()
        dimPanel = dim
        if dim.contentView?.layer?.backgroundColor == nil {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
            dim.contentView = v
        }
        dim.setFrame(screen.frame, display: false)

        let pk = peekPanel ?? overlayPanel()
        peekPanel = pk
        pk.hasShadow = true
        let iv = (pk.contentView as? NSImageView) ?? NSImageView()
        iv.imageScaling = .scaleAxesIndependently
        iv.image = image
        pk.contentView = iv
        pk.setFrame(rect, display: true)

        if !dim.isVisible { dim.alphaValue = 0; pk.alphaValue = 0 }
        dim.orderFrontRegardless()
        pk.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            dim.animator().alphaValue = 1
            pk.animator().alphaValue = 1
        }
    }

    func endPeek() {
        peekTask?.cancel()
        peekHideWork?.cancel()
        dimPanel?.orderOut(nil)
        peekPanel?.orderOut(nil)
    }

    // MARK: 내부

    private func startCapture() {
        captureTask?.cancel()
        guard BarModel.shared.thumbnailsEnabled else { return }
        captureTask = Task { @MainActor [weak self] in
            var first = true
            while !Task.isCancelled, let self, let item = self.item {
                let ids = item.windows.filter { !$0.minimized && $0.windowID != 0 }.prefix(12).map(\.windowID)
                let scale = NSScreen.main?.backingScaleFactor ?? 2
                await ThumbnailStore.shared.capture(Array(ids), pixelWidth: Self.cardWidth * scale) { [weak self] id, img in
                    guard let self, self.item?.windows.contains(where: { $0.windowID == id }) == true else { return }
                    self.images[id] = img
                }
                // 캡처할 수 없는 창(다른 Space·전체 화면 등)은 로딩 대신 아이콘으로
                let missing = Set(ids.filter { self.images[$0] == nil })
                if missing != self.uncapturable { self.uncapturable = missing }
                // 떠 있는 동안 1초마다 갱신(라이브 느낌), 첫 장은 바로
                try? await Task.sleep(nanoseconds: first ? 600_000_000 : 1_000_000_000)
                first = false
            }
        }
    }

    /// 글래스 종류가 바뀌면 오버레이를 새로 만든다
    func resetPanel() { hide(); panel?.close(); panel = nil }

    private func ensurePanel() -> BarPanel {
        if let p = panel { return p }
        let p = BarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        Glass.prepare(p)
        // 시작 메뉴처럼 투명 패널 위에 유리 조각(머리 알약 · 위젯 카드 · 창 카드)을 띄운다
        p.contentView = Glass.bareHost(PreviewView())
        panel = p
        return p
    }

    private func layoutPanel() {
        guard let item else { return }
        let p = ensurePanel()
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.minY - 1)) } ?? NSScreen.main!
        let n = CGFloat(item.windows.count)
        // 좁은 기둥: 창 카드는 한 줄에 최대 2장, 폭은 창 카드 묶음에 맞추되 최소 480. 머리 알약·위젯이 폭을 늘리지 않는다.
        // 아이콘 바로 위에 좁게 서 있어 커서를 옆으로 옮길 일이 적다. 예: 창 3개 → 2장+1장 두 줄, 폭 490.
        let perRow: CGFloat = 2
        let cols = min(n, perRow)
        let rows = min(ceil(n / perRow), 3)
        let width = max(cols * (Self.cardWidth + 10) + 10, Self.columnWidth)
        // 머리 알약에 들어가는 만큼만 칩을 펼치고 나머지는 ⋯ 로
        let chips = sections.compactMap(\.chips).flatMap { $0 }
        var room = width - 200 - (chooser ? 80 : 0) - (chips.isEmpty ? 0 : 44)
        var fit = 0
        for c in chips {
            let w = 46 + CGFloat(c.title.count) * 11
            if room - w < 0 { break }
            room -= w; fit += 1
        }
        // 다 들어가면 ⋯ 자리(44)를 칩 하나에 돌려준다
        if fit == chips.count - 1, room + 44 >= 46 + CGFloat(chips[fit].title.count) * 11 { fit += 1 }
        headerChipCount = fit
        // VStack(간격 10) 조각: [머리 알약 52] [위젯 카드: 높이 + 안쪽 10×2]… [창 카드: 카드 묶음 + 안쪽 5×2]
        let cards: CGFloat = n > 0 ? rows * (Self.thumbHeight + 40) + (rows - 1) * 10 : 0
        var parts: [CGFloat] = [52]
        for sec in sections where sec.chips == nil { parts.append(sec.height(width - 20) + 20) }
        if n > 0 { parts.append(cards + 10) }
        let height = parts.reduce(0, +) + 10 * CGFloat(max(parts.count - 1, 0))
        panelWidth = width - 20
        var x = anchor.midX - width / 2
        x = min(max(x, screen.frame.minX + 6), screen.frame.maxX - width - 6)
        p.setFrame(Glass.windowFrame(for: NSRect(x: x, y: anchor.minY + 8, width: width, height: height)), display: true)
        p.alphaValue = 1   // 창을 옅게 하면 글래스 테두리 쪽으로 뒤 글씨가 지저분하게 비친다
        p.orderFrontRegardless()
    }

    private func installMonitors() {
        removeMonitors()
        // 다른 앱을 클릭하면 닫기
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.hide()
        }) { monitors.append(g) }
        // 바(우리 앱)의 다른 곳을 클릭해도 닫기, Esc·숫자·화살표 키 처리
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] e in
            guard let self else { return e }
            if e.type == .keyDown { return self.handleKey(e) ? nil : e }
            if e.window !== self.panel { self.hide() }
            return e
        }) { monitors.append(l) }
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        guard let wins = item?.windows, !wins.isEmpty else { return false }
        switch e.keyCode {
        case 53: hide(); return true                                    // Esc
        case 36, 76: if let i = selectedIndex { choose(wins[i]) }; return true   // Return
        case 123:                                                       // ←
            selectedIndex = max(0, (selectedIndex ?? wins.count) - 1); peek(wins[selectedIndex!], true); return true
        case 124, 48:                                                   // →, Tab
            selectedIndex = ((selectedIndex ?? -1) + 1) % wins.count; peek(wins[selectedIndex!], true); return true
        default:
            if let c = e.charactersIgnoringModifiers, let d = Int(c), d >= 1, d <= wins.count { choose(wins[d - 1]); return true }
            return false
        }
    }
}

final class FirstMouseHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct PreviewView: View {
    @ObservedObject var c = PreviewController.shared

    var body: some View {
        Group {
            if let item = c.item {
                let chips = c.sections.compactMap(\.chips).flatMap { $0 }
                VStack(alignment: .leading, spacing: 10) {
                    // 머리 알약: 앱 · 창 개수 · 액션 칩(시작 메뉴 아래 줄과 같은 유리 알약)
                    HStack(spacing: 8) {
                        Image(nsImage: item.icon).resizable().frame(width: 24, height: 24)
                        Text(item.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if !item.windows.isEmpty {
                            Text("창 \(item.windows.count)개").font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 6)
                        ForEach(chips.prefix(c.headerChipCount)) { HeaderActionChip(action: $0) }
                        if chips.count > c.headerChipCount { MoreActionsChip(actions: Array(chips.dropFirst(c.headerChipCount))) }
                        // 숫자는 카드마다 붙어 있으니 머리엔 Esc만(칩 자리를 남긴다)
                        if c.chooser { KeyCap(key: "Esc", label: "닫기") }
                    }
                    .padding(.leading, 14).padding(.trailing, 11)
                    .frame(height: 52)
                    .glassCard(26)
                    ForEach(c.sections.filter { $0.chips == nil }) { sec in
                        sec.view
                            .frame(height: sec.height(PreviewController.shared.panelWidth))
                            .padding(10)
                            .glassCard(20)
                    }
                    if !item.windows.isEmpty {
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(PreviewController.cardWidth), spacing: 10), count: min(item.windows.count, 2)),
                                      spacing: 10) {
                                ForEach(Array(item.windows.enumerated()), id: \.element.id) { i, w in
                                    WindowCard(item: item, window: w, index: i, image: c.images[w.windowID],
                                               selected: c.selectedIndex == i)
                                }
                            }
                        }
                        .frame(width: windowsWidth(item))
                        .padding(5)
                        .glassCard(22)
                        .frame(maxWidth: .infinity)   // 패널이 넓어도 카드는 가운데(누른 아이콘 바로 위)에 둔다
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alwaysHover { c.panelHover($0) }
    }
}

extension PreviewView {
    /// 창 카드 묶음 폭: 한 줄에 들어가는 카드 수만큼(패널이 머리 알약 때문에 넓어도 창 카드는 빈 칸 없이 붙는다)
    func windowsWidth(_ item: AppItem) -> CGFloat {
        let step = PreviewController.cardWidth + 10
        return min(CGFloat(item.windows.count), 2) * step
    }
}

/// 머리 알약에 다 못 놓은 액션들: ⋯ 칩을 누르면 메뉴로 펼친다
struct MoreActionsChip: View {
    let actions: [AppAction]
    @State private var hover = false
    var body: some View {
        Menu {
            ForEach(actions) { a in
                Button { PreviewController.shared.hide(); a.run() } label: { Label(a.title, systemImage: a.symbol) }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 34, height: 30)
        .background(Capsule().fill(hover ? Color.clear : Ink.chip))
        .glassLens(hover, corner: 15)
        .alwaysHover { hover = $0 }
        .help("다른 액션 \(actions.count)개")
    }
}

struct WindowCard: View {
    let item: AppItem
    let window: WindowRef
    let index: Int
    let image: NSImage?
    let selected: Bool
    @State private var hover = false

    /// 썸네일이 주인공: 위에 크게, 아래 한 줄에 제목과 번호. 호버하면 카드 전체에 유리 렌즈, 썸네일 모서리에 닫기 버튼.
    /// 예: YouTube 창 3개면 카드 3장이 각 창의 실제 모습을 보여 주고, 둘째 카드 아래엔 "YouTube … 2"가 붙는다(숫자키 2로 고른다).
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    if window.minimized {
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.chip)
                        VStack(spacing: 4) {
                            Image(nsImage: item.icon).resizable().frame(width: 40, height: 40).opacity(0.7)
                            Text("최소화됨").font(.system(size: 10)).opacity(0.6)
                        }
                    } else if let image {
                        Image(nsImage: image).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.line, lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
                    } else if !BarModel.shared.thumbnailsEnabled || !ThumbnailStoreBridge.permitted || window.windowID == 0
                                || PreviewController.shared.uncapturable.contains(window.windowID) {
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.chip)
                        Image(nsImage: item.icon).resizable().frame(width: 44, height: 44).opacity(0.8)
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.chip)
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: PreviewController.thumbHeight)
                if hover {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .frame(width: 24, height: 24)
                        .glassCard(12)
                        .padding(6)
                        .contentShape(Circle())
                        .onTapGesture { BarModel.shared.close(window) }
                        .help("창 닫기")
                        .transition(.opacity)
                }
            }
            HStack(spacing: 6) {
                Image(nsImage: item.icon).resizable().frame(width: 14, height: 14)
                Text(window.title).font(.system(size: 12.5, weight: selected ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength: 0)
                if index < 9 {
                    Text("\(index + 1)").font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 17, height: 17)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Ink.chip))
                }
            }
            .frame(height: 18)
            .padding(.horizontal, 3)
        }
        .padding(7)
        .frame(width: PreviewController.cardWidth)
        .glassLens(hover || selected, corner: 16)
        .animation(.easeOut(duration: 0.12), value: hover)
        .contentShape(Rectangle())
        .alwaysHover { inside in
            hover = inside
            PreviewController.shared.peek(window, inside)
        }
        .onTapGesture { PreviewController.shared.choose(window) }
        .contextMenu {
            Button("이 창으로 전환") { PreviewController.shared.choose(window) }
            Button("최소화") { BarModel.shared.minimize(window) }
            Button("닫기") { BarModel.shared.close(window) }
        }
    }
}

enum ThumbnailStoreBridge {
    static var permitted: Bool { CGPreflightScreenCaptureAccess() }
}

// MARK: - 비활성 앱에서도 동작하는 호버
// SwiftUI .onHover는 앱이 활성일 때만 신호를 받는다. 바는 늘 비활성(accessory)이라 activeAlways 추적 영역을 직접 단다.

/// 들어옴·나감 신호만 믿으면 패널이 열리며 내용이 움직일 때(튀어 오르기·차례로 떠오르기) 커서는 그대로인데
/// 행이 커서 밑을 지나가 '들어옴'만 받고 '나감'을 놓친다 → 호버가 켜진 채 남는다.
/// 그래서 신호가 올 때마다(그리고 움직임이 끝날 즈음 한 번 더) 실제 커서 위치로 켜진 뷰들을 다시 판정한다.
final class HoverTrackView: NSView {
    var onChange: ((Bool) -> Void)?
    fileprivate(set) var inside = false
    private static let live = NSHashTable<HoverTrackView>.weakObjects()
    /// 창에 붙어 있는 모든 추적 뷰. 스크롤로 내용이 움직이면 AppKit이 exited/entered를 안 보내므로
    /// 스크롤 이벤트마다 전부 실제 커서 위치로 다시 판정한다(안 그러면 지나간 줄이 호버된 채 남는다).
    private static let attached = NSHashTable<HoverTrackView>.weakObjects()
    private static var scrollMonitor: Any?
    private static func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            // 스크롤 위치는 이벤트 처리 뒤에 바뀌므로 다음 런루프에서 판정
            DispatchQueue.main.async { recheckAttached() }
            return e
        }
    }
    static func debugDump() -> [[String: Any]] {
        attached.allObjects.compactMap { v in
            guard let w = v.window, w.isVisible else { return nil }
            let p = v.convert(w.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            let f = v.convert(v.bounds, to: nil)
            return ["win": w.windowNumber, "inside": v.inside, "contains": v.containsMouse,
                    "frameInWin": "\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))",
                    "visible": "\(Int(v.visibleRect.minY)) h\(Int(v.visibleRect.height))",
                    "p": "\(Int(p.x)),\(Int(p.y))"]
        }
    }
    static func recheckAttached() { for v in attached.allObjects { v.set(v.containsMouse) } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // .inVisibleRect는 쓰지 않는다: SwiftUI ScrollView 안에서는 visibleRect가 뷰 크기가 아니라
        // 스크롤 영역 전체로 잡혀서, 스크롤하면 모든 줄이 '들어왔다'고 판정된다(2026-12-07 실측).
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
                                       owner: self, userInfo: nil))
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { set(false); Self.attached.remove(self) }
        else { Self.attached.add(self); Self.installScrollMonitor() }
    }
    override func mouseEntered(with event: NSEvent) {
        set(containsMouse)
        Self.recheckAll()
        // 열리는 애니메이션이 끝난 뒤 위치로 한 번 더
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Self.recheckAll() }
    }
    override func mouseExited(with event: NSEvent) { set(false); Self.recheckAll() }
    override func mouseMoved(with event: NSEvent) { Self.recheckAll() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // 클릭은 그대로 통과

    var containsMouse: Bool {
        guard let w = window, w.isVisible, !isHiddenOrHasHiddenAncestor else { return false }
        let p = convert(w.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        return hoverRect.contains(p)
    }

    /// 실제로 보이는 자기 영역 = 자기 크기 ∩ visibleRect
    private var hoverRect: NSRect { bounds.intersection(visibleRect) }

    static func recheckAll() { for v in live.allObjects { v.set(v.containsMouse) } }

    private func set(_ v: Bool) {
        if v { Self.live.add(self) } else { Self.live.remove(self) }
        guard v != inside else { return }
        inside = v
        onChange?(v)
    }
}

struct AlwaysHover: NSViewRepresentable {
    let onChange: (Bool) -> Void
    func makeNSView(context: Context) -> HoverTrackView { let v = HoverTrackView(); v.onChange = onChange; return v }
    func updateNSView(_ v: HoverTrackView, context: Context) { v.onChange = onChange }
}

extension View {
    func alwaysHover(_ f: @escaping (Bool) -> Void) -> some View { background(AlwaysHover(onChange: f)) }
}
