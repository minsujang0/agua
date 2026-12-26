import AppKit
import SwiftUI

// MARK: - 미디어 상자
// 바 오른쪽, 알림·회의 칩과 음악·시계 알약 사이에 뜬 네모난 유리 버튼. 누르면 바 위로 격자가 열려 넣어 둔 앱이 보인다.
// 넣은 앱은 앱 줄에서 빠진다.
// 예: 앱 2개면 2×1, 4개면 2×2, 9개면 3×3 격자.

struct StashBox: View {
    let barFrame: CGRect
    @ObservedObject var model = BarModel.shared
    @ObservedObject var host = StashHost.shared
    @State private var frame = CGRect.zero
    @State private var hover = false

    var pill: Bool { model.pillTheme }
    /// 옆 칩(알림·회의)과 같은 높이. 둥근 알약인 칩들과 구분되게 모서리만 둥근 네모로 둔다.
    var h: CGFloat { pill ? (BarView.pillHeight * 0.78).rounded() : 32 }
    var w: CGFloat { (h * 1.18).rounded() }
    func anchor(_ f: CGRect) -> CGRect { CGRect(x: barFrame.minX + f.minX, y: barFrame.maxY, width: f.width, height: 0) }

    var body: some View {
        let drop = host.dropBar == barFrame.minX   // 앱을 끌어 이 칸 위에 올렸다
        let on = drop || host.openBar == barFrame.minX
        ZStack {
            let shape = RoundedRectangle(cornerRadius: h * 0.32, style: .continuous)
            if pill { GlassSurface(corner: h * 0.32) }
            shape.fill(Color.white.opacity(on ? 0.24 : hover ? 0.12 : pill ? 0 : 0.09))
            shape.strokeBorder(drop ? Color.accentColor : Color.white.opacity(on ? 0.3 : 0.1), lineWidth: drop ? 2 : 1)
            Image(systemName: drop ? "plus" : "play.square.stack.fill")
                .font(.system(size: h * 0.46, weight: .semibold))
                .foregroundStyle(.white.opacity(on || hover ? 1 : 0.88))
        }
        .frame(width: w, height: h)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { frame = g.frame(in: .global); host.boxes[barFrame.minX] = anchor(frame) }
                .onChange(of: g.frame(in: .global)) { _, f in frame = f; host.boxes[barFrame.minX] = anchor(f) }
                .onDisappear { host.boxes[barFrame.minX] = nil }
        })
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture { host.toggle(barFrame.minX) }
        .help("미디어 상자")
        .contextMenu { Button("모두 꺼내기") { model.stash = [] } }
        .scaleEffect(drop ? 1.1 : 1)
        .animation(.easeOut(duration: 0.15), value: on)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: drop)
    }
}

/// 격자 패널을 열고 닫는다. 칸을 다시 누르거나, 바깥을 누르거나, Esc를 누르면 닫힌다.
final class StashHost: ObservableObject {
    static let shared = StashHost()
    /// 격자가 열린 바(바의 왼쪽 x로 구분, 닫혀 있으면 nil)
    @Published private(set) var openBar: CGFloat?
    /// 앱을 끌어 칸 위에 올려 둔 바
    @Published var dropBar: CGFloat?
    private(set) var anchor = CGRect.zero
    /// 바마다 칸 자리(화면 좌표)
    var boxes: [CGFloat: CGRect] = [:]
    private var panel: GlassPanel?
    /// 격자를 닫은 클릭의 번호. 칸을 눌러 닫을 때는 누르는 순간 '바깥 클릭'으로 먼저 닫히므로, 같은 클릭의 탭이 다시 열지 않게 한다.
    private var closeClick: Int?

    func toggle(_ bar: CGFloat) {
        if let n = closeClick, n == NSApp.currentEvent?.eventNumber { closeClick = nil; return }
        closeClick = nil
        if openBar == bar { close() } else { open(bar) }
    }

    /// 끌고 있는 마우스가 이 바의 칸 위인가(칸 둘레 6pt까지 받아 준다)
    func mouseOnBox(_ bar: CGFloat) -> Bool {
        guard let a = boxes[bar] else { return false }
        let m = NSEvent.mouseLocation
        return m.x > a.minX - 6 && m.x < a.maxX + 6 && m.y < a.minY + 6 && m.y > a.minY - AppDelegate.barHeight - 6
    }

    func open(_ bar: CGFloat) {
        let items = BarModel.shared.stashItems
        guard openBar != bar, !items.isEmpty, let a = boxes[bar] else { return }
        close()
        PreviewController.shared.hide()
        let size = StashGrid.size(items.count)
        let p = GlassPanel(StashGrid(), size: size, corner: 24, bare: true)
        p.onDismiss = { [weak self, weak p] in
            guard let self, let p, self.panel === p else { return }
            self.closeClick = p.closeClick
            self.panel = nil; self.openBar = nil
        }
        let sc = NSScreen.screens.first { $0.frame.contains(CGPoint(x: a.midX, y: a.minY - 1)) } ?? NSScreen.screens[0]
        let x = min(max(a.midX - size.width / 2, sc.frame.minX + 8), sc.frame.maxX - size.width - 8)
        p.present(at: NSRect(x: x, y: sc.frame.minY + AppDelegate.barHeight + 8, width: size.width, height: size.height))
        panel = p; anchor = a; openBar = bar
    }

    func close() { panel?.dismiss() }

    /// 마우스 없이 3초 열어 본다
    func peek() {
        guard let b = boxes[0] != nil ? 0 : boxes.keys.first else { return }
        open(b)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.close() }
    }
}

struct StashGrid: View {
    @ObservedObject var model = BarModel.shared
    static let cell = CGSize(width: 96, height: 88), pad: CGFloat = 12, gap: CGFloat = 4

    /// 정사각형에 가깝게. 예: 2 → 2×1, 3·4 → 2×2, 5·6 → 3×2, 9 → 3×3 (가로 최대 5)
    static func columns(_ n: Int) -> Int { min(5, max(1, Int(Double(n).squareRoot().rounded(.up)))) }
    static func size(_ n: Int) -> NSSize {
        let c = columns(n), r = (max(1, n) + c - 1) / c
        return NSSize(width: CGFloat(c) * cell.width + CGFloat(c - 1) * gap + pad * 2,
                      height: CGFloat(r) * cell.height + CGFloat(r - 1) * gap + pad * 2)
    }

    var body: some View {
        let n = model.stashItems.count
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cell.width), spacing: Self.gap), count: Self.columns(n)),
                  alignment: .leading, spacing: Self.gap) {
            ForEach(model.stashItems) { StashTile(item: $0) }
        }
        .padding(Self.pad)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassCard(24)
        .onChange(of: model.stash) { StashHost.shared.close() }   // 넣고 빼면 격자 크기가 달라진다
    }
}

struct StashTile: View {
    let item: AppItem
    @ObservedObject var model = BarModel.shared
    @State private var hover = false

    var body: some View {
        VStack(spacing: 5) {
            Image(nsImage: item.icon).resizable().frame(width: 48, height: 48)
                .scaleEffect(hover ? 1.08 : 1)
                .overlay(alignment: .topTrailing) {
                    if let b = item.badge {
                        Text(b).font(.system(size: 9, weight: .bold)).foregroundColor(.white)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(Capsule().fill(Color.red)).offset(x: 5, y: -3)
                    }
                }
            Text(item.name).font(.system(size: 11, weight: .medium)).lineLimit(1).padding(.horizontal, 4)
            WindowDots(count: item.windows.count, front: false, idle: Color.primary.opacity(0.45))
                .opacity(item.running == nil ? 0 : 1)
        }
        .frame(width: StashGrid.cell.width, height: StashGrid.cell.height)
        .glassLens(hover, corner: 16)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: hover)
        .onTapGesture {
            let a = StashHost.shared.anchor
            StashHost.shared.close()
            model.click(item, anchor: a)   // 창이 여러 개면 칸 위에 창 고르기가 뜬다
        }
        .help(item.name)
        .contextMenu { AppButton(item: item, barFrame: .zero).menu }
    }
}
