import AppKit
import SwiftUI

// MARK: - 숨김 상자
// 바 맨 오른쪽에 접혀 있는 동그라미. 마우스를 올리면 왼쪽으로 펼쳐져 넣어 둔 앱이 보이고, 벗어나면 다시 접힌다.
// 넣은 앱은 앱 알약에서 빠진다. 접힌 상태에서는 어떤 앱이 들었는지 드러내지 않는다(기호만 보인다).
// 예: YouTube·YouTube Music을 넣으면 평소엔 ⋯ 동그라미 하나, 마우스를 올리면 두 앱 아이콘.

struct StashBox: View {
    let barFrame: CGRect
    @ObservedObject var model = BarModel.shared
    @State private var open = false
    @State private var closing: DispatchWorkItem?

    var d: CGFloat { model.pillTheme ? BarView.pillHeight : 40 }
    var cellW: CGFloat { model.pillTheme ? BarLook.cellW : 44 }
    var pad: CGFloat { model.pillTheme ? (BarLook.lensW - BarLook.cellW) / 2 + BarLook.inset : 4 }
    var expanded: Bool { open || model.stashPeek }

    var body: some View {
        if !model.stashItems.isEmpty {
            let n = CGFloat(model.stashItems.count)
            // 자리는 늘 접힌 크기만 차지하고, 펼친 모습은 그 위에 왼쪽으로 덮어 그린다.
            // 레이아웃 폭이 바뀌면 시계·음악이 밀리고 앱 알약까지 비켜 가서 바 전체가 출렁인다.
            Color.clear.frame(width: d, height: d)
                .overlay(alignment: .trailing) {
                    ZStack(alignment: .trailing) {
                        GlassSurface(corner: d / 2)
                        BarTintWash(corner: d / 2)
                        // 펼치면 뒤의 시계·배터리 글자가 비치지 않게 어둡게 깐다
                        Capsule().fill(Color(white: 0.13).opacity(expanded ? 0.94 : 0))
                        Image(systemName: "ellipsis")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: d, height: d)
                            .opacity(expanded ? 0 : 0.85)
                        if expanded {
                            HStack(spacing: 2) {
                                ForEach(model.stashItems) { AppButton(item: $0, barFrame: barFrame) }
                            }
                            .padding(.horizontal, pad)
                            .fixedSize()
                            .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .trailing)))
                        }
                    }
                    .frame(width: expanded ? max(d, n * cellW + (n - 1) * 2 + pad * 2) : d, height: d, alignment: .trailing)
                    .clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(expanded ? 0.22 : 0)).allowsHitTesting(false))
                    .contentShape(Capsule())
                    .alwaysHover { $0 ? show() : scheduleClose() }
                    .contextMenu { Button("모두 꺼내기") { model.stash = [] } }
                    .animation(.spring(response: 0.34, dampingFraction: 0.8), value: expanded)
                }
                .zIndex(1)
        }
    }

    func show() {
        closing?.cancel(); closing = nil
        open = true
    }

    /// 살짝 벗어났다 돌아와도 닫히지 않게 조금 기다린다. 넣어 둔 앱의 창 미리보기나 메뉴를 쓰는 동안은 열어 둔다.
    func scheduleClose() {
        closing?.cancel()
        let w = DispatchWorkItem {
            let pv = PreviewController.shared
            let busy = pv.menuOpen || (pv.isVisible && model.stashItems.contains { $0.path == pv.item?.path })
            if busy { scheduleClose() } else { open = false; closing = nil }
        }
        closing = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }
}
