// AppBar — macOS용 Windows 스타일 작업 표시줄
import AppKit
import SwiftUI
import ApplicationServices
import ServiceManagement

// MARK: - 바 항목

/// 알약 테마 크기. iOS 26 탭바 비율을 따른다:
/// 렌즈(선택 캡슐)는 알약 위아래에 4pt만 남기고 꽉 차며 가로로 긴 캡슐(60×48), 아이콘 34pt.
/// 칸(52)은 렌즈보다 조금 좁아서 렌즈가 칸 사이 틈까지 살짝 덮는다.
/// 크기는 설정의 바 크기 배율(BarModel.barScale)을 곱한다.
enum BarLook {
    static var k: CGFloat { CGFloat(BarModel.shared.barScale) }
    static var cellW: CGFloat { (52 * k).rounded() }
    static var cellH: CGFloat { (48 * k).rounded() }
    static var lensW: CGFloat { (60 * k).rounded() }
    static var lensH: CGFloat { (48 * k).rounded() }
    static var inset: CGFloat { (4 * k).rounded() }
    static var icon: CGFloat { (34 * k).rounded() }
}

struct AppButton: View {
    let item: AppItem
    let barFrame: CGRect
    @ObservedObject var model = BarModel.shared
    @ObservedObject var widgets = WidgetHost.shared
    @State private var hover = false
    @State private var localFrame = CGRect.zero

    var isFront: Bool { item.running?.processIdentifier == model.frontPID && !(item.running?.isHidden ?? true) }
    /// 알약 테마: 아이콘을 크게(34pt), 버튼은 거의 아이콘 크기로 붙여 독처럼 보이게
    var pill: Bool { model.pillTheme }
    var iconSize: CGFloat { pill ? BarLook.icon : 28 }
    var cellW: CGFloat { pill ? BarLook.cellW : 44 }
    var cellH: CGFloat { pill ? BarLook.cellH : 40 }
    var anchor: CGRect {
        CGRect(x: barFrame.minX + localFrame.minX, y: barFrame.maxY, width: localFrame.width, height: 0)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if model.pillTheme {
                Capsule().fill(Color.white.opacity(hover && !isFront ? 0.10 : 0))
                    .frame(width: BarLook.lensW - 6, height: BarLook.lensH - 4)
                    .frame(width: cellW, height: cellH)
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(isFront ? 0.16 : hover ? 0.10 : 0))
                    .frame(width: 44, height: 40)
            }
            Image(nsImage: item.icon)
                .resizable()
                .frame(width: iconSize, height: iconSize)
                .padding(.bottom, pill ? (6 * BarLook.k).rounded() : 7)
                .scaleEffect(pill && hover ? 1.08 : 1, anchor: .bottom)
                .animation(.spring(response: 0.3, dampingFraction: 0.6), value: hover)
                .overlay(alignment: .topTrailing) {
                    if let b = item.badge {
                        Text(b)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(Capsule().fill(Color.red))
                            .offset(x: 6, y: -3)
                    }
                }
                .overlay(alignment: .topLeading) {
                    // 위젯 배지(예: 작업 중인 AI 세션 수). 앱 자체 배지와 겹치지 않게 왼쪽 위.
                    let bs = widgets.badges(for: item)
                    if let b = bs.first {
                        Text(b.text)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(Capsule().fill(b.color))
                            .overlay(Capsule().stroke(Color.black.opacity(0.25), lineWidth: 0.5))
                            .offset(x: -6, y: -3)
                            .help(bs.map(\.help).joined(separator: "\n"))
                    }
                }
            if item.running != nil {
                WindowDots(count: item.windows.count, front: isFront)
                    .padding(.bottom, 2)
            }
        }
        .frame(width: cellW, height: cellH)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { localFrame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in localFrame = f }
        })
        .contentShape(Rectangle())
        .alwaysHover { inside in
            hover = inside
            PreviewController.shared.iconHover(item, anchor: anchor, inside: inside)
        }
        .onTapGesture { if !BarDrag.justEnded { model.click(item, anchor: anchor) } }
        .help(PreviewController.shared.isVisible ? "" : item.name)
        .contextMenu { menu }
    }

    @ViewBuilder var menu: some View {
        let acts = widgets.actions(for: item)
        if !acts.isEmpty {
            Section("액션") {
                ForEach(acts) { a in Button { a.run() } label: { Label(a.title, systemImage: a.symbol) } }
            }
            Divider()
        }
        if let app = item.running {
            if !item.windows.isEmpty {
                ForEach(item.windows) { w in
                    Button((w.minimized ? "◦ " : "") + w.title) { model.focus(w, app: app) }
                }
                Divider()
            }
            Button("새 창") { model.launch(item.path) }
            Button(app.isHidden ? "보이기" : "가리기") { _ = app.isHidden ? app.unhide() : app.hide(); model.refreshSoon() }
            if !item.windows.isEmpty {
                Button("모든 창 최소화") { item.windows.forEach { model.minimize($0) } }
            }
        } else {
            Button("열기") { model.launch(item.path) }
        }
        Divider()
        Button(item.pinned ? "작업 표시줄에서 고정 해제" : "작업 표시줄에 고정") { model.togglePin(item.path) }
        Button(item.pinned ? "오른쪽에 구분선 추가" : "고정하고 오른쪽에 구분선 추가") { model.addDivider(after: item.path) }
        Button(model.stash.contains(item.path) ? "미디어 상자에서 꺼내기" : "미디어 상자에 넣기") { model.toggleStash(item.path) }
        Button(model.tucked.contains(item.path) ? "접는 칸에서 꺼내기" : "접는 칸에 넣기") { model.toggleTuck(item.path) }
        if !item.pinned && model.hideEmptyApps {
            Toggle("창이 없어도 항상 표시", isOn: Binding(
                get: { model.alwaysShow.contains(item.path) },
                set: { model.setAlwaysShow(item.path, $0) }))
        }
        Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }
        if let app = item.running {
            Divider()
            Button("종료") { app.terminate() }
            Button("강제 종료") { app.forceTerminate() }
        }
    }
}

/// 창 개수 표시: 창 1개 = 막대 하나, 2개 이상 = 짧은 막대 2~3개. 앞에 있는 앱은 강조색.
struct WindowDots: View {
    let count: Int
    let front: Bool
    /// 앞에 있지 않은 앱의 점 색. 바(어두운 면)는 흰색, 시작 메뉴(밝은 면)는 어두운 색을 넘긴다.
    var idle: Color = Color.white.opacity(0.65)
    var body: some View {
        let n = max(1, min(count, 3))
        HStack(spacing: 2) {
            ForEach(0..<n, id: \.self) { _ in
                Capsule()
                    .fill(front ? Color.accentColor : idle)
                    .frame(width: front ? (n == 1 ? 14 : 7) : (n == 1 ? 6 : 4), height: 3)
            }
        }
        .opacity(count == 0 ? 0.4 : 1)   // 실행 중이지만 창 없음
        .animation(.easeOut(duration: 0.15), value: front)
        .animation(.easeOut(duration: 0.15), value: n)
    }
}

/// 드래그로 순서 바꾸기 직후 클릭이 같이 들어가는 걸 막는다.
enum BarDrag {
    static var endedAt = Date.distantPast
    static var justEnded: Bool { Date().timeIntervalSince(endedAt) < 0.25 }
}

struct EntryFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct DividerItem: View {
    let key: String
    @ObservedObject var model = BarModel.shared
    @State private var hover = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.white.opacity(hover ? 0.10 : 0))
                .frame(width: 16, height: 36)
            Rectangle().fill(Color.white.opacity(hover ? 0.45 : 0.22)).frame(width: 1, height: model.pillTheme ? 28 : 26)
            if hover {
                // 호버하면 바로 지울 수 있는 작은 × 버튼
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.white, Color.red.opacity(0.9))
                    .offset(y: -15)
                    .onTapGesture { model.removeDivider(key) }
            }
        }
        .frame(width: 16, height: 40)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture(count: 2) { model.removeDivider(key) }
        .help("구분선 — 드래그로 이동, ×·더블클릭으로 제거")
        .contextMenu {
            Button("구분선 제거") { model.removeDivider(key) }
            Button("모든 구분선 제거") { model.removeAllDividers() }
        }
    }
}

// MARK: - 바

struct BarView: View {
    @ObservedObject var model = BarModel.shared
    @ObservedObject var stash = StashHost.shared
    @ObservedObject var tuck = TuckHost.shared
    @AppStorage(TuckHost.shownKey) var tuckShown = true
    let barFrame: CGRect
    var openStart: (CGRect) -> Void

    @State private var frames: [String: CGRect] = [:]
    @State private var dragKey: String?
    @State private var dragDX: CGFloat = 0
    @State private var dragX: CGFloat = 0
    @State private var lensStretch = false
    /// 알약 테마에서 이 바(화면)의 앱 알약·오른쪽 묶음 폭. 오른쪽 자리가 넉넉한지 바마다 따로 판정한다.
    @State private var appsW: CGFloat = 0
    @State private var rightW: CGFloat = 0
    @State private var roomy = true
    @State private var leftW: CGFloat = 0     // 가운데 정렬에서 앱 알약 왼쪽에 붙는 시작·AI 버튼 폭
    @State private var appsDX: CGFloat = 0    // 한쪽이 모자랄 때 앱 알약을 정중앙에서 옮기는 양
    @State private var tight = false          // 옮겨도 모자라면 AI 카드·회의 칩 글자를 줄인다

    /// 이 바가 있는 화면(AX 좌표: 주 화면 왼쪽 위 원점, 아래로 +y)
    var screenAX: CGRect? {
        let mid = CGPoint(x: barFrame.midX, y: barFrame.minY + 1)
        guard let sc = NSScreen.screens.first(where: { $0.frame.contains(mid) }),
              let main = NSScreen.screens.first else { return nil }
        let f = sc.frame
        return CGRect(x: f.minX, y: main.frame.maxY - f.maxY, width: f.width, height: f.height)
    }
    /// 이 바에 보일 항목. 화면별 표시가 켜져 있으면, 창이 있는 앱은 그 창이 있는 화면에만 보인다.
    var shown: [BarEntry] {
        guard model.appsPerScreen, NSScreen.screens.count > 1, let sf = screenAX else { return model.entries }
        let kept = model.entries.filter { e in
            guard case .app(let a) = e, a.running != nil else { return true }
            let placed = a.windows.filter { $0.frame != .zero }
            if placed.isEmpty { return true }
            return placed.contains { sf.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        }
        // 앞·뒤·연달아 남은 구분선은 걷어낸다
        var out: [BarEntry] = []
        for e in kept {
            if case .divider = e, out.isEmpty || { if case .divider = out.last! { return true }; return false }() { continue }
            out.append(e)
        }
        while let l = out.last, case .divider = l { out.removeLast() }
        return out
    }

    /// 드롭하면 들어갈 자리: 이 항목 앞(nil이면 맨 뒤)
    var dropTarget: String? {
        guard let k = dragKey else { return nil }
        let others = shown.map(\.id).filter { $0 != k }
        return others.first { (frames[$0]?.midX ?? .infinity) > dragX }
    }
    var tuckOpen: Bool { tuck.openBar == barFrame.minX }
    /// 끌고 있는 앱이 접는 칸 위에 있다
    var overTuck: Bool {
        guard let k = dragKey, !isDividerKey(k), let f = frames[TuckHost.frameKey] else { return false }
        return dragX >= f.minX
    }
    var insertionX: CGFloat? {
        guard let k = dragKey, !overTuck else { return nil }
        if let t = dropTarget, let f = frames[t] { return f.minX - 1 }
        let others = shown.map(\.id).filter { $0 != k }
        return others.last.flatMap { frames[$0] }.map { $0.maxX + 1 }
    }

    func dragGesture(_ key: String) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("bar"))
            .onChanged { v in
                if dragKey == nil {
                    dragKey = key
                    TuckHost.shared.dragging = true
                    PreviewController.shared.hide()
                    PreviewController.shared.suspended = true
                }
                dragDX = v.translation.width
                dragX = v.location.x
                let over = !isDividerKey(key) && StashHost.shared.mouseOnBox(barFrame.minX)
                let bar = over ? barFrame.minX : nil
                if StashHost.shared.dropBar != bar { StashHost.shared.dropBar = bar }
            }
            .onEnded { _ in
                if let k = dragKey, StashHost.shared.dropBar != nil {
                    if !model.stash.contains(k) { model.toggleStash(k) }   // 미디어 상자에 놓았다
                } else if let k = dragKey, overTuck {
                    if !model.tucked.contains(k) { model.toggleTuck(k) }   // 접는 칸에 놓았다
                } else if let k = dragKey {
                    let t = dropTarget
                    // 제자리면 아무것도 안 함
                    let ids = shown.map(\.id)
                    if let i = ids.firstIndex(of: k) {
                        let next = i + 1 < ids.count ? ids[i + 1] : nil
                        if t != next { model.place(k, before: t, order: ids) }
                    } else if model.tucked.contains(k) {
                        // 접는 칸에서 앱 줄로 끌어냈다
                        model.place(k, before: t, order: ids)
                        model.toggleTuck(k)
                    }
                }
                StashHost.shared.dropBar = nil
                dragKey = nil; dragDX = 0
                TuckHost.shared.dragging = false
                BarDrag.endedAt = Date()
                PreviewController.shared.suspended = false
            }
    }

    /// 앞 앱 아이콘 대표색(바 전체 틴트용). 앨범아트와 같은 '가장 선명한 색' 고르기를 쓰고, 무채색 아이콘(터미널·노션 등)은 흰빛으로 둔다.
    /// 예: 크롬·엣지는 파랑 계열, 카카오톡은 노랑, 터미널은 흰빛.
    static var tintCache: [String: Color] = [:]
    static func tint(for path: String) -> Color {
        if let c = tintCache[path] { return c }
        var c = Color.white
        if let n = NowPlaying.averageNSColor(BarModel.shared.icon(for: path)), n.saturationComponent > 0.3 {
            c = Color(nsColor: n)
        }
        tintCache[path] = c
        return c
    }

    /// 지금 앞에 있는 앱의 바 항목(알약 테마의 선택 캡슐이 따라간다)
    var frontEntryID: String? {
        (shown + (tuckOpen ? model.tuckedItems.map { .app($0) } : [])).first { e in
            if case .app(let a) = e, let r = a.running {
                return r.processIdentifier == model.frontPID && !r.isHidden
            }
            return false
        }?.id
    }

    /// 앱 줄의 항목 하나(끌어서 옮길 수 있다)
    func entryView(_ e: BarEntry) -> some View {
        Group {
            switch e {
            case .app(let a): AppButton(item: a, barFrame: barFrame)
            case .divider(let k): DividerItem(key: k)
            }
        }
        .background(GeometryReader { g in
            Color.clear.preference(key: EntryFrameKey.self, value: [e.id: g.frame(in: .named("bar"))])
        })
        .scaleEffect(dragKey == e.id ? 1.1 : 1)
        .opacity(dragKey == e.id ? 0.9 : 1)
        .offset(x: dragKey == e.id ? dragDX : 0)
        .zIndex(dragKey == e.id ? 1 : 0)
        .simultaneousGesture(dragGesture(e.id))
    }

    /// 접는 칸(Tuck.swift): 앱 줄 오른쪽 끝. 접히면 손잡이만, 펼치면 구분선 뒤로 넣어 둔 앱이 나온다.
    var tuckSection: some View {
        let items = model.tuckedItems
        return HStack(spacing: 2) {
            if tuckOpen {
                Rectangle().fill(Color.white.opacity(0.22)).frame(width: 1, height: 28).padding(.horizontal, 6)
                if items.isEmpty {
                    Text("잘 안 쓰는 앱을 여기로 끌어 놓으세요")
                        .font(.system(size: 11.5, weight: .medium)).opacity(0.75).fixedSize().padding(.horizontal, 6)
                        .transition(.opacity)
                }
                ForEach(items) { entryView(.app($0)).transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .trailing))) }
            }
            TuckHandle(open: tuckOpen, drop: overTuck && dragKey.map { !model.tucked.contains($0) } ?? false,
                       badge: !tuckOpen && items.contains { $0.badge != nil },
                       front: !tuckOpen && items.contains { $0.running?.processIdentifier == model.frontPID },
                       toggle: { tuck.toggle(barFrame.minX) })
        }
        .background(GeometryReader { g in
            Color.clear.preference(key: EntryFrameKey.self, value: [TuckHost.frameKey: g.frame(in: .named("bar"))])
        })
        .alwaysHover { tuck.inside = $0 }   // 누르기 전에 이미 들어와 있으므로 접혀 있을 때도 적어 둔다
        .zIndex(dragKey.map { model.tucked.contains($0) } ?? false ? 1 : 0)
    }

    @ViewBuilder var appsGroup: some View {
            // 알약 테마에서는 시작·에이전트가 알약 밖 동그란 버튼으로 따로 뜬다(pillBody)
            if !model.pillTheme {
                StartButton(open: openStart)
                AgentButton()
                Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1, height: 24).padding(.horizontal, 4)
            }
            HStack(spacing: 2) {
                ForEach(shown) { entryView($0) }
                if tuckShown || !model.tucked.isEmpty { tuckSection }
            }
            .background(alignment: .topLeading) {
                // 알약 테마: 앞 앱 뒤에 캡슐 하나가 깔리고, 앱을 바꾸면 통통 튀며 미끄러져 옮겨 간다
                if model.pillTheme {
                    let f = frontEntryID.flatMap { frames[$0] }
                    // iOS 26 탭바처럼 선택 표시 자체가 글래스 렌즈다: 알약 글래스 위에 보통(또렷) 글래스 조각을 한 겹 더 얹는다.
                    // 시스템이 굴절·테두리 광택을 그리므로 직접 칠한 캡슐보다 자연스럽다.
                    GlassSurface(corner: BarLook.lensH / 2, style: 0, dark: false)
                        .frame(width: BarLook.lensW, height: BarLook.lensH)
                        // 옮겨 가는 동안 가로로 늘었다가(젤리처럼) 제자리에서 돌아온다
                        .scaleEffect(x: lensStretch ? 1.16 : 1, y: lensStretch ? 0.9 : 1)
                        .offset(x: (f?.midX ?? 0) - BarLook.lensW / 2, y: (f?.midY ?? 0) - BarLook.lensH / 2)
                        .opacity(f == nil || dragKey != nil ? 0 : 1)
                        .animation(.spring(response: 0.38, dampingFraction: 0.72), value: f?.minX)
                        .animation(.easeOut(duration: 0.15), value: f == nil)
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "bar")
            .onPreferenceChange(EntryFrameKey.self) { frames = $0 }
            .onChange(of: frontEntryID) { old, new in
                guard model.pillTheme, old != nil, new != nil else { return }
                withAnimation(.easeOut(duration: 0.12)) { lensStretch = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.55)) { lensStretch = false }
                }
            }
            .overlay(alignment: .topLeading) {
                // 놓을 자리 표시
                if let x = insertionX, stash.dropBar == nil {
                    Capsule().fill(Color.accentColor).frame(width: 3, height: 30)
                        .offset(x: x - 1.5, y: 5)
                        .allowsHitTesting(false)
                }
            }
    }

    /// 미디어 상자(Stash.swift). 비어 있을 때는 앱을 끄는 동안만 놓을 자리로 나타난다.
    @ViewBuilder var mediaBox: some View {
        if !model.stashItems.isEmpty || (dragKey.map { !isDividerKey($0) } ?? false) { StashBox(barFrame: barFrame) }
    }

    @ViewBuilder var tray: some View {
            if !model.axTrusted {
                Button("접근성 권한 필요") {
                    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    AXIsProcessTrustedWithOptions(opts)
                }
                .buttonStyle(.borderless).foregroundColor(.yellow).font(.system(size: 11))
            }
            if !model.pillTheme { LiveChips(); mediaBox }   // 알약 테마는 트레이 알약 밖 따로 된 칩(pillBody)
            NowPlayingTray()
            if let b = model.battery {
                HStack(spacing: 3) {
                    Image(systemName: b.charging ? "battery.100.bolt" : b.percent > 60 ? "battery.75" : b.percent > 25 ? "battery.50" : "battery.25")
                    Text("\(b.percent)%")
                }
                .font(.system(size: 11)).padding(.horizontal, model.pillTheme ? 0 : 6)
                .contentShape(Rectangle())
                .onTapGesture { TrayPanelHost.toggle(.battery) }
                .help("배터리 자세히")
            }
            VStack(alignment: .trailing, spacing: 0) {
                Text(Self.timeFmt.string(from: model.now)).font(.system(size: 11, weight: .medium))
                Text(Self.dateFmt.string(from: model.now)).font(.system(size: 10)).opacity(0.75)
            }
            .padding(.horizontal, model.pillTheme ? 0 : 8)
            .contentShape(Rectangle())
            .onTapGesture { TrayPanelHost.toggle(.clock) }
            // Windows의 '바탕 화면 보기'(알약 테마에서는 가장자리에 선이 덩그러니 남아 뺀다)
            if !model.pillTheme {
            Rectangle().fill(Color.white.opacity(0.0001)).frame(width: 8, height: 40)
                .overlay(alignment: .leading) { Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1, height: 24) }
                .onTapGesture { NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.forEach { $0.hide() } }
                .help("바탕 화면 보기")
            }
    }

    static let timeFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "a h:mm"; return f }()
    static let dateFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "M월 d일 (E)"; return f }()

    var body: some View {
        if model.pillTheme { pillBody } else { classicBody }
    }

    static var pillHeight: CGFloat { (56 * BarLook.k).rounded() }

    /// 알약 테마(B 분리형): 앱 알약과 트레이 알약이 화면 아래에 떠 있다. 알약 바깥은 투명이라 클릭이 뒤 창으로 간다.
    var pillBody: some View {
        let apps = HStack(spacing: 0) { appsGroup }
            .padding(.horizontal, (BarLook.lensW - BarLook.cellW) / 2 + BarLook.inset)   // 끝 앱의 렌즈도 알약 안쪽 4pt에 들어오게
            .frame(height: Self.pillHeight)
            .background(ZStack { GlassSurface(corner: Self.pillHeight / 2); BarTintWash(corner: Self.pillHeight / 2) })
            .contextMenu { barMenu }
        // 음악 캡슐(44pt)이 알약(56pt) 안에서 위·아래·왼쪽 모두 6pt. 항목 사이 12pt, 시계 오른쪽은 알약 곡률만큼 16pt.
        let trayPill = HStack(spacing: 12) { tray }
            .padding(.leading, max(3, (Self.pillHeight - 44) / 2)).padding(.trailing, 16)
            .frame(height: Self.pillHeight)
            .background(ZStack {
                GlassSurface(corner: Self.pillHeight / 2)
                BarTintWash(corner: Self.pillHeight / 2, music: true)
                AmbienceLayer(corner: Self.pillHeight / 2)
            })
            .contextMenu { barMenu }
        // [● 시작] [● 에이전트] [앱 알약]: iOS 26 탭바 옆에 따로 뜬 검색 버튼처럼 동그란 글래스 버튼을 알약 밖에 둔다
        let leading = HStack(spacing: 8) {
            StartButton(open: openStart)
            AgentButton()
            apps.padding(.leading, 2)
        }
        // 칩(회의·진행·결정)은 트레이 알약 왼쪽에 따로 뜬 유리 캡슐이다. 트레이 안에 넣으면 칩이 늘 때 재생 정보가 밀려 줄어든다.
        let right = HStack(spacing: 8) { LiveChips(standalone: true); mediaBox; trayPill }
            .environment(\.trayRoomy, roomy)
            .environment(\.barTight, tight)
            .measureWidth { rightW = $0; judgeRoom() }
        return ZStack {
            if model.centered {
                // 앱 알약만 바 정중앙에 둔다. 시작·에이전트 버튼은 레이아웃에 안 잡히는 overlay로 알약 왼쪽에 붙어서,
                // 버튼이 늘어나도(AI 버튼이 결정 카드로 펴질 때 등) 왼쪽으로만 자라고 앱 알약은 움직이지 않는다.
                apps
                    .measureWidth { appsW = $0; judgeRoom() }
                    .overlay(alignment: .leading) {
                        HStack(spacing: 8) { StartButton(open: openStart); AgentButton() }
                            .fixedSize()
                            .environment(\.barTight, tight)
                            .measureWidth { leftW = $0; judgeRoom() }
                            .alignmentGuide(.leading) { d in d[.trailing] + 10 }
                    }
                    .offset(x: appsDX)
                    .frame(maxWidth: .infinity)
                HStack { Spacer(minLength: 0); right }
            } else {
                HStack(spacing: 10) { leading; Spacer(minLength: 0); right }
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 10).padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .environment(\.colorScheme, .dark)
    }

    /// 오른쪽 묶음과 가운데 앱 알약 사이 남는 폭으로 미디어를 펼칠지 정한다(이 바만).
    /// 펼친 미디어는 접은 것보다 약 220pt 넓어서, 펼칠 때는 그만큼 + 여유가 있어야 하고 접을 때는 거의 닿을 때만 접는다(왔다 갔다 안 하게).
    func judgeRoom() {
        guard appsW > 0, rightW > 0 else { return }
        let gap = model.centered ? barFrame.width / 2 - appsW / 2 - 10 - rightW : barFrame.width - 20 - 120 - appsW - rightW
        if roomy, gap < 24 { roomy = false }
        else if !roomy, gap > 220 + 48 { roomy = true }
        guard model.centered else { appsDX = 0; tight = false; return }
        // 정중앙에 두면 양쪽에 남는 폭(바 좌우 여백 10, 버튼·칩과 알약 사이 10씩).
        // 작은 화면에서 AI 카드나 칩이 길어지면 알약과 겹쳐 잘렸다(2056pt 노트북 화면, 2026-12-14).
        let half = barFrame.width / 2 - 10 - appsW / 2
        let freeL = half - 10 - leftW, freeR = half - 10 - rightW
        var dx: CGFloat = 0
        if freeR < 0, freeL > 0 { dx = -min(-freeR, freeL) }        // 오른쪽이 모자라면 왼쪽으로
        else if freeL < 0, freeR > 0 { dx = min(-freeL, freeR) }    // 왼쪽이 모자라면 오른쪽으로
        if abs(dx - appsDX) > 0.5 { withAnimation(.easeInOut(duration: 0.2)) { appsDX = dx } }
        // 옮겨도 모자라면 글자를 줄이고, 줄인 만큼(약 250pt) 넉넉해져야 다시 펼친다
        let total = freeL + freeR
        if !tight, total < 0 { tight = true }
        else if tight, total > 260 { tight = false }
    }

    @ViewBuilder var barMenu: some View {
        Button(model.centered ? "왼쪽 정렬(전체)로 전환" : "가운데 정렬로 전환") {
            withAnimation(.easeInOut(duration: 0.25)) { model.centered.toggle() }
        }
        Button(model.pillTheme ? "클래식 테마로 바꾸기" : "알약 테마로 바꾸기") { model.pillTheme.toggle() }
        Button("구분선 추가") { model.addDividerAtEnd() }
        Button("설정…") { AppDelegate.shared.openSettings() }
        Divider()
        Button("Agua 종료") { NSApp.terminate(nil) }
    }

    var classicBody: some View {
        ZStack {
            if model.centered {
                // 중앙: Windows 11처럼 시작 버튼+앱을 바 가운데로, 트레이는 오른쪽 고정
                HStack(spacing: 2) { appsGroup }
                    .frame(maxWidth: .infinity)
                HStack(spacing: 2) {
                    Spacer(minLength: 0)
                    tray
                }
            } else {
                // 전체: 왼쪽부터 채우는 기본 배치
                HStack(spacing: 2) {
                    appsGroup
                    Spacer(minLength: 8)
                    tray
                }
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ZStack {
            VisualEffect(material: .hudWindow).overlay(Color.black.opacity(0.25))
            AmbienceLayer()
        })
        .environment(\.colorScheme, .dark)
        .contextMenu { barMenu }
    }
}

/// 알약 테마의 시스템 버튼: 작은 원형 글래스 렌즈 위 흰 단색 글리프(iOS 26 제어 센터 버튼과 같은 문법).
/// glowing이면 글리프가 Apple Intelligence 색으로 물들어 천천히 흐른다('일하는 중' 표시).
/// 크게 움직이는 테두리는 쓰지 않는다: 매 프레임 넓은 면적이 바뀌면 WindowServer 합성 비용이 +5~21%p 든다.
/// 글리프 크기만 바뀌는 흐름은 +1.6%p로 측정 오차 수준이다.
struct GlassCircleButton: View {
    let symbol: String
    var symbolSize: CGFloat = 15
    var hover: Bool
    var glowing = false
    /// 기호 대신 물결 알약(앱 아이콘과 같은 그림)을 그린다. 시작 버튼용.
    var wave = false
    var splash = 0
    /// 알약과 같은 높이의 동그라미, 알약과 같은 글래스
    var d: CGFloat { BarView.pillHeight }
    static let aiColors = [Color(red: 1, green: 0.62, blue: 0.04), Color(red: 1, green: 0.22, blue: 0.37),
                           Color(red: 0.75, green: 0.35, blue: 0.95), Color(red: 0.35, green: 0.78, blue: 0.98)]
    var body: some View {
        ZStack {
            GlassSurface(corner: d / 2)
                .frame(width: d, height: d)
            BarTintWash(corner: d / 2)
                .frame(width: d, height: d)
            if wave {
                WaterOrb(hover: hover, splash: splash)
                    .frame(width: d - 2, height: d - 2)
            } else if glowing {
                FlowingSymbol(symbol: symbol, size: symbolSize * BarLook.k)
                    .frame(width: d, height: d)
                    .transition(.opacity)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: symbolSize * BarLook.k, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .scaleEffect(hover ? 1.08 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: hover)
        .animation(.easeInOut(duration: 0.4), value: glowing)
        .frame(width: d, height: d)
    }
}

/// SF Symbol 모양으로 오린 그라데이션. 색 배열을 한 칸씩 밀어 색이 글리프 위를 흐르게 한다.
/// Core Animation이 render server에서 보간하므로 앱 CPU는 0이고, 바뀌는 면적은 글리프(약 20pt)뿐이다.
struct FlowingSymbol: NSViewRepresentable {
    let symbol: String
    let size: CGFloat
    static let palette: [NSColor] = [NSColor(srgbRed: 1, green: 0.62, blue: 0.04, alpha: 1), NSColor(srgbRed: 1, green: 0.22, blue: 0.37, alpha: 1),
                                     NSColor(srgbRed: 0.75, green: 0.35, blue: 0.95, alpha: 1), NSColor(srgbRed: 0.35, green: 0.78, blue: 0.98, alpha: 1)]
    final class V: NSView {
        let grad = CAGradientLayer(), mask = CALayer()
        var symbol = "", size: CGFloat = 0
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            grad.startPoint = CGPoint(x: 0, y: 1)
            grad.endPoint = CGPoint(x: 1, y: 0)
            grad.colors = FlowingSymbol.palette.map(\.cgColor)
            mask.contentsGravity = .center
            grad.mask = mask
            layer?.addSublayer(grad)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func setSymbol(_ name: String, _ sz: CGFloat) {
            guard name != symbol || sz != size else { return }
            symbol = name; size = sz
            let cfg = NSImage.SymbolConfiguration(pointSize: sz, weight: .semibold)
            mask.contents = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
            needsLayout = true
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            mask.contentsScale = w.backingScaleFactor
            // 팔레트를 한 칸씩 돌린 배열을 차례로 지나 처음으로 돌아온다(한 바퀴 4초)
            let p = FlowingSymbol.palette.map(\.cgColor)
            let steps = (0...p.count).map { k in (0..<p.count).map { p[($0 + k) % p.count] } }
            let a = CAKeyframeAnimation(keyPath: "colors")
            a.values = steps
            a.duration = 4
            a.repeatCount = .infinity
            a.calculationMode = .linear
            grad.add(a, forKey: "flow")
        }
        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            // 그라데이션은 글리프 크기만큼만: 바뀌는 면적을 줄인다
            let s = (size * 1.3).rounded()
            let r = CGRect(x: bounds.midX - s / 2, y: bounds.midY - s / 2, width: s, height: s)
            grad.frame = r
            mask.frame = CGRect(origin: .zero, size: r.size)
            CATransaction.commit()
        }
    }
    func makeNSView(context: Context) -> NSView { let v = V(); v.setSymbol(symbol, size); return v }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? V)?.setSymbol(symbol, size) }
}

struct StartButton: View {
    var open: (CGRect) -> Void
    @State private var hover = false
    @State private var splash = 0
    @State private var frame = CGRect.zero   // 바 안에서의 위치(중앙 모드에서는 가운데로 이동)
    var body: some View {
        Group {
            if BarModel.shared.pillTheme {
                GlassCircleButton(symbol: "square.grid.2x2.fill", symbolSize: 19, hover: hover, wave: true, splash: splash)
            } else {
                WaveGlyph(hover: hover, splash: splash)
                    .frame(width: 30, height: 17)
                    .frame(width: 44, height: 40)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hover ? 0.12 : 0)))
            }
        }
            .contentShape(Rectangle())
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { frame = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in frame = f }
            })
            .alwaysHover { hover = $0 }
            .onTapGesture { splash += 1; open(frame) }
            .help("시작")
    }
}

struct TrayButton: View {
    let symbol: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 11))
            .frame(width: 26, height: 28)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(hover ? 0.12 : 0)))
            .contentShape(Rectangle())
            .alwaysHover { hover = $0 }
            .onTapGesture(perform: action)
    }
}

struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

// MARK: - 창 / 앱 델리게이트

final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    // Liquid Glass는 창이 '활성 모습'(키 창)일 때만 밝게, 아니면 회색으로 가라앉아 그려진다.
    // 이 패널은 키 창이 아니어도(호버 오버레이는 키를 받지 않는다) 늘 활성 모습으로 그려지게 한다.
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
    @objc func hasKeyAppearance() -> Bool { true }
    @objc func _hasMainAppearance() -> Bool { true }
    @objc func hasMainAppearance() -> Bool { true }
    /// 키 상태가 바뀌면 글래스가 흐린 모습으로 바뀌기 전에 다시 밝은 모습을 읽게 한다
    private func refreshGlass() {
        guard #available(macOS 26.0, *) else { return }
        func walk(_ v: NSView) { (v as? SteadyGlass)?.refreshKeyLook(); v.subviews.forEach(walk) }
        DispatchQueue.main.async { [weak self] in if let c = self?.contentView { walk(c) } }
    }
    override func becomeKey() { super.becomeKey(); refreshGlass() }
    override func resignKey() { super.resignKey(); refreshGlass() }
    override func orderFrontRegardless() { super.orderFrontRegardless(); refreshGlass() }


    /// 클릭 뒤에도 키보드를 계속 받을지(창 선택 오버레이의 숫자키·Esc)
    var keepsKeyAfterClick = false
    private var prevFront: NSRunningApplication?

    // 키 창이 아닌 패널을 누르면 첫 클릭이 '창 활성화'로 소비되고 SwiftUI 탭이 안 불린다(두 번 눌러야 동작).
    // 마우스를 누르는 순간 키 창으로 만들어 첫 클릭이 바로 버튼에 가게 한다.
    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown && !isKeyWindow {
            prevFront = NSWorkspace.shared.frontmostApplication
            makeKey()
        }
        super.sendEvent(e)
        if e.type == .leftMouseUp { returnFocusSoon() }
    }

    /// 클릭이 다른 앱을 앞으로 가져오지 않았다면(예: 구분선 ×, 미디어 버튼) 키보드를 원래 앱에 돌려준다.
    private func returnFocusSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            // 이 클릭이 다른 앱·창으로 전환을 요청했다면(활성화가 늦게 끝나도) 돌려주지 않는다
            guard let self, self.isVisible, self.isKeyWindow, !self.keepsKeyAfterClick, !NSApp.isActive,
                  Date().timeIntervalSince(BarModel.shared.lastSwitchRequest) > 1.5 else { return }
            self.resignKey()
            if let p = self.prevFront, !p.isTerminated, p == NSWorkspace.shared.frontmostApplication {
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(p.processIdentifier),
                                             kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let shared = AppDelegate()
    /// 클래식 44pt, 알약은 알약 56pt + 아래 여백 8pt + 위 여유 6pt
    static var barHeight: CGFloat { BarModel.shared.pillTheme ? BarView.pillHeight + 14 : 44 }
    var panels: [BarPanel] = []
    var startQuery = ""
    var startPanel: GlassPanel?
    var startClosedAt = Date.distantPast
    var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        _ = BarModel.shared
        WidgetHost.shared.boot()
        _ = RecentApps.shared
        NowPlaying.shared.start()
        buildPanels()
        // aguactl(에이전트·스크립트)이 보내는 설정 변경·열기 명령을 받는다. SettingsSpec.swift 참고.
        ControlChannel.install()
        Self.migrateLoginItem()
        WindowSwitcher.shared.syncTap()
        // 시작 메뉴 데이터(레포·최근 파일·일정·음량)를 미리 받아 둔다. 첫 열기부터 카드가 뒤늦게 튀어나오지 않게.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { StartLive.shared.prewarm(); self.prewarmStartPanel() }
        FullscreenWatcher.shared.start()
        _ = AgentInbox.shared
        MeetingClock.shared.start()
        NotifCenter.shared.start()
        ReadSync.shared.start()
        NotifPinHost.restore()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.buildPanels()
            FullscreenWatcher.shared.update()
            WindowFitter.shared.fitAll()
            // 배치 변경 알림 순간의 화면 좌표가 아직 옛 값일 때가 있다. 조금 뒤에 한 번 더 맞춘다.
            for d in [0.6, 2.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self?.checkPanels() } }
        }
        // 잠자기·화면 깨움 뒤에는 배치 변경 알림 없이 창만 옮겨져 있을 수 있다
        for n in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.checkPanels() }
            }
        }
        // 그래도 어긋난 채로 남지 않게 5초마다 확인한다(맞으면 아무것도 안 한다)
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkPanels() }
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
        }
        if BarModel.shared.thumbnailsEnabled && !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
    }

    /// 바가 화면 수만큼 있고 각자 자기 화면 맨 아래에 붙어 있는지 보고, 아니면 다시 만든다.
    /// 예: 왼쪽 모니터를 위아래로 옮긴 뒤 바가 그 모니터 가운데에 떠 있던 일(배치 변경 알림 때 좌표가 옛 값이었다).
    func checkPanels() {
        let screens = NSScreen.screens
        let ok = panels.count == screens.count && zip(panels, screens).allSatisfy { p, sc in
            let f = sc.frame
            let want = NSRect(x: f.minX, y: f.minY, width: f.width, height: Self.barHeight)
            return abs(p.frame.minX - want.minX) < 1 && abs(p.frame.minY - want.minY) < 1 && abs(p.frame.width - want.width) < 1
        }
        NotifPinHost.reposition()
        if ok { return }
        NSLog("Agua: 바 위치가 화면과 어긋나 다시 배치합니다")
        buildPanels()
        FullscreenWatcher.shared.update()
    }

    func buildPanels() {
        panels.forEach { $0.close() }
        panels = NSScreen.screens.map { screen in
            let f = screen.frame
            let rect = NSRect(x: f.minX, y: f.minY, width: f.width, height: Self.barHeight)
            let p = BarPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = !BarModel.shared.pillTheme   // 알약은 글래스가 그림자를 직접 그린다
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.contentView = FirstMouseHostingView(rootView: BarView(barFrame: rect, openStart: { [weak self, weak p] f in
                guard let p else { return }
                self?.toggleStart(in: p, from: f)
            }))
            p.setFrame(rect, display: true)
            p.orderFrontRegardless()
            return p
        }
    }

    /// 바깥(aguactl start)에서 시작 메뉴 열기. query가 있으면 검색창에 채워서 연다.
    func openStart(query: String) {
        guard let p = panels.first(where: { $0.screen == NSScreen.main }) ?? panels.first else { return }
        let open = { [weak self] in
            guard let self else { return }
            self.startQuery = query
            self.startClosedAt = .distantPast
            self.toggleStart(in: p, from: .zero)
        }
        if let sp = startPanel, sp.isVisible {
            sp.dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: open)
        } else { open() }
    }

    /// 바깥(aguactl media)에서 미디어 카드 열기: 트레이 알약 위쪽 가운데 근처에 띄운다.
    func openMediaCard() {
        if let mp = mediaPanel, mp.isVisible { return }
        guard let p = panels.first(where: { $0.screen == NSScreen.main }) ?? panels.first else { return }
        mediaClosedAt = .distantPast
        presentMediaCard(bar: p, anchorX: p.frame.width * 0.72)
    }

    func makeStartPanel() -> GlassPanel {
        let sp = GlassPanel(StartMenu(close: { [weak self] in self?.startPanel?.dismiss() }), size: StartMenu.size, corner: 22, bare: true)
        sp.onClose = { [weak self] in self?.startClosedAt = Date(); StartMenuSession.shared.closed() }
        startPanel = sp
        return sp
    }

    /// 앱이 뜬 뒤 화면 밖에서 시작 패널을 한 번 그려 둔다. 첫 열기도 다시 열기만큼 빠르게.
    func prewarmStartPanel() {
        guard startPanel == nil else { return }
        let sp = makeStartPanel()
        sp.alphaValue = 0
        sp.setFrame(Glass.windowFrame(for: NSRect(x: -20000, y: -20000, width: StartMenu.size.width, height: StartMenu.size.height)), display: true)
        sp.contentView?.layoutSubtreeIfNeeded()
    }

    func toggleStart(in panel: BarPanel, from button: CGRect) {
        PreviewController.shared.hide()
        if let sp = startPanel, sp.isVisible { sp.dismiss(); return }
        // 바깥 클릭 감시가 먼저 닫은 직후 같은 클릭으로 다시 열리지 않게
        if Date().timeIntervalSince(startClosedAt) < 0.3 { return }
        let size = StartMenu.size
        defer { startQuery = "" }
        // 한 번 만든 패널을 계속 쓴다. 매번 새로 만들면 SwiftUI 첫 배치에 100ms 안팎이 걸려 열 때 멈칫한다.
        let sp = startPanel ?? makeStartPanel()
        StartMenuSession.shared.opened(query: startQuery)
        let screen = panel.screen ?? NSScreen.main!
        let mid = panel.frame.minX + (button.width > 0 ? button.midX : 28)
        var x = mid - size.width / 2
        x = min(max(x, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        sp.present(at: NSRect(x: x, y: panel.frame.maxY + 2, width: size.width, height: size.height))
        startPanel = sp
    }

    var agentPanel: GlassPanel?
    var agentClosedAt = Date.distantPast

    /// 에이전트 버튼: 세션 패널을 버튼 위에 연다
    func toggleAgents(from frame: CGRect) {
        PreviewController.shared.hide()
        if let ap = agentPanel, ap.isVisible { ap.dismiss(); return }
        if Date().timeIntervalSince(agentClosedAt) < 0.3 { return }
        let mouse = NSEvent.mouseLocation
        guard let bar = panels.first(where: { $0.frame.insetBy(dx: 0, dy: -2).contains(mouse) }) ?? panels.first else { return }
        let size = NSSize(width: 440, height: 620)
        let ap = GlassPanel(AgentPanel(close: { [weak self] in self?.agentPanel?.dismiss() }), size: size, corner: 22, bare: true)
        ap.onClose = { [weak self] in self?.agentClosedAt = Date(); self?.agentPanel = nil }
        let screen = bar.screen ?? NSScreen.main!
        var x = bar.frame.minX + frame.midX - size.width / 2
        x = min(max(x, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        ap.present(at: NSRect(x: x, y: bar.frame.maxY + 10, width: size.width, height: size.height))
        agentPanel = ap
    }

    var mediaPanel: GlassPanel?
    var mediaClosedAt = Date.distantPast

    /// 트레이의 곡 정보를 누르면 그 위에 미디어 카드를 연다
    func toggleMediaCard(from frame: CGRect) {
        PreviewController.shared.hide()
        if let mp = mediaPanel, mp.isVisible { mp.dismiss(); return }
        if Date().timeIntervalSince(mediaClosedAt) < 0.3 { return }
        let mouse = NSEvent.mouseLocation
        guard let bar = panels.first(where: { $0.frame.insetBy(dx: 0, dy: -2).contains(mouse) }) ?? panels.first else { return }
        presentMediaCard(bar: bar, anchorX: frame.midX)
    }

    private func presentMediaCard(bar: BarPanel, anchorX: CGFloat) {
        let size = (UserDefaults.standard.object(forKey: MusicPrefs.cardVolume) as? Bool ?? true) ? MediaCard.size : MediaCard.sizeNoVolume
        // 시작 메뉴처럼 투명 패널 위에 유리 조각을 띄운다(카드 모습은 시스템 라이트/다크를 따른다)
        let mp = GlassPanel(MediaCard(close: { [weak self] in self?.mediaPanel?.dismiss() }), size: size, corner: 24, bare: true)
        mp.onClose = { [weak self, weak mp] in self?.mediaClosedAt = Date(); if self?.mediaPanel === mp { self?.mediaPanel = nil } }
        let screen = bar.screen ?? NSScreen.main!
        var x = bar.frame.minX + anchorX - size.width / 2
        x = min(max(x, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        mp.present(at: NSRect(x: x, y: bar.frame.maxY + 10, width: size.width, height: size.height))
        mediaPanel = mp
    }

    /// 앱 이름을 AppBar→Agua로 바꾸며 번들 경로가 바뀌었다. 로그인 항목이 옛 경로를 가리키지 않게,
    /// 예전 앱에서 켜 둔 상태였으면(이 번들 ID로 등록돼 있으면) 새 경로로 다시 등록한다. 한 번만.
    static func migrateLoginItem() {
        let key = "loginItemMigratedAgua"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let svc = SMAppService.mainApp
        guard svc.status == .enabled || svc.status == .requiresApproval else { return }
        try? svc.unregister()
        try? svc.register()
    }

    func openSettings() {
        startPanel?.dismiss()
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Agua 설정"
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: SettingsView())
            w.center()
            // 설정 창을 닫으면 다시 Dock 아이콘 없는 앱으로
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
                NSApp.setActivationPolicy(.accessory)
            }
            settingsWindow = w
        }
        // 우클릭 메뉴가 닫히며 포커스가 앞 앱으로 돌아간 뒤에 띄워야 한 번에 앞으로 온다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            // accessory 앱은 활성화 요청이 자주 무시된다 → 설정 창이 떠 있는 동안만 일반 앱으로
            NSApp.setActivationPolicy(.regular)
            AppDelegate.forceActivate()
            self?.settingsWindow?.makeKeyAndOrderFront(nil)
            self?.settingsWindow?.orderFrontRegardless()
        }
    }

    /// macOS 14+의 NSApp.activate()는 앞 앱이 양보해야만 활성화된다(협조형).
    /// 바는 비활성 패널이라 양보가 안 와서 몇 번 눌러야 떴다 → 예전 방식으로 강제 활성화.
    static func forceActivate() {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
    }
}

dumpSchemaIfAsked()
let app = NSApplication.shared
app.delegate = AppDelegate.shared
app.setActivationPolicy(.accessory)
app.run()


/// 바 전체 틴트: 지금 앞에 있는 앱 아이콘의 대표색을 모든 글래스 조각(시작·에이전트 버튼, 앱 알약, 트레이 알약)에 옅게 입힌다.
/// 아래쪽이 진하고(32%) 위로 갈수록 옅어지는(10%) 세로 그라데이션이라, 유리 윗면 광택은 그대로 살아 있다.
/// 예: Slack을 앞에 두면 바 전체가 보랏빛, 카카오톡이면 노란빛, 터미널처럼 무채색 아이콘이면 흰빛이 아주 옅게 돈다.
/// music: 트레이 알약(재생 위젯 자리)은 앞 앱 색을 쓰지 않는다. 곡이 멈춰 있으면 그 곡의 앨범 대표색을 입히고,
/// 재생 중이면(배경에 앨범아트가 흐르므로) 아무 색도 입히지 않는다. 곡이 없어도 색이 없다.
struct BarTintWash: View {
    @ObservedObject var model = BarModel.shared
    @ObservedObject var np = NowPlaying.shared
    let corner: CGFloat
    var music = false
    var body: some View {
        let path = NSRunningApplication(processIdentifier: model.frontPID)?.bundleURL?.path
        let c: Color = music
            ? (np.hasTrack && !np.playing ? np.accent : .clear)
            : (path.map { BarView.tint(for: $0) } ?? .clear)
        RoundedRectangle(cornerRadius: corner, style: .continuous)
            .fill(LinearGradient(colors: [c.opacity(0.10), c.opacity(0.32)], startPoint: .top, endPoint: .bottom))
            .animation(.easeInOut(duration: 0.6), value: music ? "\(np.playing)\(np.artHash)" : (path ?? ""))
            .allowsHitTesting(false)
    }
}


private struct BarTightKey: EnvironmentKey { static let defaultValue = false }
private struct TrayRoomyKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// 이 바의 트레이에 미디어를 펼칠 자리가 있나
    var trayRoomy: Bool { get { self[TrayRoomyKey.self] } set { self[TrayRoomyKey.self] = newValue } }
    /// 바에 자리가 모자라 AI 카드·회의 칩을 짧게 줄여야 하나
    var barTight: Bool { get { self[BarTightKey.self] } set { self[BarTightKey.self] = newValue } }
}

extension View {
    /// 폭을 잴 때마다 알려 준다
    func measureWidth(_ f: @escaping (CGFloat) -> Void) -> some View {
        background(GeometryReader { g in
            Color.clear.onAppear { f(g.size.width) }.onChange(of: g.size.width) { _, w in f(w) }
        })
    }
}
