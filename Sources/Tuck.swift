import AppKit
import SwiftUI

// MARK: - 접는 칸
// 앱 줄 오른쪽 끝의 접히는 구역. 잘 안 쓰는 앱을 넣어 두면 평소에는 손잡이(‹)만 보이고, 누르면 그 자리에서 옆으로 펼쳐진다.
// 예: [A][B][C] ‹  → 누르면 → [A][B][C] │ [시스템 설정][Docker] ›
// 마우스가 나가고 4초 지나면 저절로 접힌다. 앱을 손잡이 위로 끌어 놓으면 들어가고, 펼친 앱을 왼쪽 앱 줄로 끌면 나온다.

final class TuckHost: ObservableObject {
    static let shared = TuckHost()
    static let shownKey = "tuckShown"
    static let frameKey = "tuck:section"
    static let autoClose: TimeInterval = 4

    /// 펼쳐진 바(바의 왼쪽 x로 구분, 접혀 있으면 nil)
    @Published private(set) var openBar: CGFloat?
    /// 구역 안에 마우스가 있거나 앱을 끄는 중이면 접지 않는다
    var inside = false { didSet { if inside != oldValue { arm() } } }
    var dragging = false { didSet { if dragging != oldValue { arm() } } }
    private var work: DispatchWorkItem?

    func toggle(_ bar: CGFloat) { set(openBar == bar ? nil : bar) }

    private func set(_ bar: CGFloat?) {
        PreviewController.shared.hide()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) { openBar = bar }
        arm()
    }

    private func arm(after s: TimeInterval = autoClose) {
        work?.cancel(); work = nil
        guard openBar != nil, !inside, !dragging else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 창 미리보기를 보는 중이면 기다린다
            if PreviewController.shared.isVisible { self.arm(); return }
            self.set(nil)
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    /// 마우스 없이 펼쳐 본다(저절로 접힌다)
    func peek() { set(NSScreen.screens.first?.frame.minX ?? 0) }
}

/// 접는 칸 손잡이
struct TuckHandle: View {
    let open: Bool
    let drop: Bool
    let badge: Bool
    let front: Bool     // 접힌 앱이 지금 앞에 있다
    var toggle: () -> Void
    @ObservedObject var model = BarModel.shared
    @State private var hover = false

    var body: some View {
        let h: CGFloat = model.pillTheme ? (30 * BarLook.k).rounded() : 28
        ZStack {
            Capsule().fill(drop ? Color.accentColor.opacity(0.55) : Color.white.opacity(hover ? 0.22 : front ? 0.18 : 0.08))
            Image(systemName: drop ? "plus" : "chevron.compact.left")
                .font(.system(size: drop ? 11 : 17, weight: .semibold))
                .rotationEffect(.degrees(open && !drop ? 180 : 0))
                .foregroundStyle(.white.opacity(hover || drop ? 1 : 0.75))
        }
        .frame(width: 18, height: h)
        .overlay(alignment: .topTrailing) {
            if badge { Circle().fill(Color.red).frame(width: 8, height: 8).offset(x: 2, y: -2) }
        }
        .scaleEffect(drop ? 1.15 : 1)
        .frame(width: 26, height: model.pillTheme ? BarLook.cellH : 40)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture { toggle() }
        .animation(.easeOut(duration: 0.15), value: hover)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: drop)
        .help(open ? "접기" : "접어 둔 앱 펼치기")
        .contextMenu {
            Button("모두 꺼내기") { model.tucked = [] }.disabled(model.tucked.isEmpty)
            Button("접는 칸 숨기기") { model.tucked = []; UserDefaults.standard.set(false, forKey: TuckHost.shownKey) }
        }
    }
}
