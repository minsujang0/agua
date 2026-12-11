import AppKit
import SwiftUI

// MARK: 고정 알림 창
//
// 알림 모아보기를 오른쪽 아래(바 바로 위)에 별도 창으로 늘 띄워 둔다. 바깥을 눌러도 닫히지 않는다.
// 보통 모드: 채널마다 유리 카드 한 장(앱 아이콘·채널명·AI 요약이나 최근 알림 두 줄).
// 얇은 모드: 좁은 유리 한 장에 채널마다 한 줄(아이콘·이름·개수).
// 켜기: 알림 패널 위 메뉴의 핀 버튼, 또는 `aguactl notifs pin|unpin|thin|wide`. 켜 둔 상태는 다시 켜도 남는다.

enum NotifPinPrefs {
    static let pinned = "notifPinned"
    static let thin = "notifPinThin"
}

enum NotifPinHost {
    static var panel: GlassPanel?
    static var isPinned: Bool { UserDefaults.standard.bool(forKey: NotifPinPrefs.pinned) }
    static var thin: Bool { UserDefaults.standard.bool(forKey: NotifPinPrefs.thin) }

    static func size(thin: Bool) -> NSSize { thin ? NSSize(width: 250, height: 380) : NSSize(width: 340, height: 520) }

    /// 앱을 켤 때 고정해 둔 상태면 다시 띄운다
    static func restore() { if isPinned { show() } }

    static func setPinned(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: NotifPinPrefs.pinned)
        if on { show() } else { panel?.dismiss() }
    }

    static func setThin(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: NotifPinPrefs.thin)
        guard isPinned else { return }
        // 크기가 바뀌니 창을 새로 띄운다(내용은 아래로 붙어 있어 자리가 그대로인 것처럼 보인다)
        panel?.orderOut(nil); panel = nil
        show(animated: false)
    }

    static func show(animated: Bool = true) {
        if let p = panel, p.isVisible { reposition(); return }
        let sz = size(thin: thin)
        let p = GlassPanel(NotifPinView(), size: sz, corner: 22, bare: true)
        p.sticky = true
        // 전체 화면 앱 위로는 띄우지 않는다(바도 전체 화면에서는 숨는다)
        p.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        // 다른 패널(알림 모아보기·시작 메뉴)보다 한 단계 아래: 그것들이 열리면 이 창을 덮는다
        p.level = .floating
        p.onClose = { [weak p] in if panel === p { panel = nil } }
        panel = p
        p.present(at: frame(for: sz), animated: animated)
    }

    /// 주 화면 오른쪽 아래, 바 바로 위
    static func frame(for sz: NSSize) -> NSRect {
        let screen = NSScreen.screens.first ?? NSScreen.main!
        return NSRect(x: screen.frame.maxX - sz.width - 12, y: screen.frame.minY + AppDelegate.barHeight + 6,
                      width: sz.width, height: sz.height)
    }

    /// 화면 배치가 바뀌면 자리를 다시 맞춘다(바 checkPanels가 부른다)
    static func reposition() {
        guard let p = panel, p.isVisible, !p.closing else { return }
        let want = Glass.windowFrame(for: frame(for: size(thin: thin)))
        if abs(p.frame.minX - want.minX) > 1 || abs(p.frame.minY - want.minY) > 1 { p.setFrame(want, display: true) }
    }
}

struct NotifPinView: View {
    @ObservedObject var nc = NotifCenter.shared
    @ObservedObject var ai = NotifSummarizer.shared
    @ObservedObject var prior = NotifPrior.shared
    @ObservedObject var mute = NotifMute.shared
    @AppStorage(NotifPinPrefs.thin) var thin = false

    var channels: [NotifChannel] {
        _ = nc.readRevision; _ = prior.revision; _ = mute.until
        let chans = nc.unreadChannels.filter { !$0.items.allSatisfy { nc.isDismissed($0) } }
        let pr = Dictionary(uniqueKeysWithValues: chans.map { ($0.key, NotifPrior.shared.priority($0, attention: ai.summary($0)?.0.attention ?? 0)) })
        return chans.sorted { pr[$0.key]! > pr[$1.key]! }
    }

    var body: some View {
        let chans = channels
        let shown = Array(chans.prefix(thin ? 8 : 5))
        // 내용은 아래(바 쪽)로 붙이고 남는 위쪽은 투명이라 클릭이 뒤 창으로 간다
        VStack(alignment: .trailing, spacing: thin ? 6 : 8) {
            Spacer(minLength: 0)
            header(total: nc.unread.count, more: chans.count - shown.count)
            if shown.isEmpty {
                Text("새 알림 없음").font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 9).pinCard(16)
            } else if thin {
                VStack(spacing: 0) { ForEach(shown) { thinRow($0) } }
                    .padding(.vertical, 4).pinCard(16)
            } else {
                ForEach(shown) { card($0) }
            }
        }
        .padding(6)
        .animation(.easeOut(duration: 0.2), value: shown.map(\.sig))
    }

    func header(total: Int, more: Int) -> some View {
        HStack(spacing: 10) {
            Text(total > 0 ? "알림 \(total)" : "알림").fontWeight(.semibold)
            if more > 0 { Text("+\(more)").foregroundStyle(.primary.opacity(0.6)) }
            Spacer(minLength: 0)
            iconButton(thin ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                       help: thin ? "넓게" : "얇게") { NotifPinHost.setThin(!thin) }
            if total > 0 { iconButton("checkmark", help: "모두 읽음") { nc.markAllRead() } }
            iconButton("rectangle.stack", help: "모아보기 열기") { NotifPanelHost.toggle(from: .zero) }
            iconButton("pin.slash", help: "고정 풀기") { NotifPinHost.setPinned(false) }
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 12).frame(height: 28)
        .pinCard(14)
    }

    func iconButton(_ sym: String, help: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: sym).font(.system(size: 10.5, weight: .semibold)).frame(width: 18, height: 18).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(.primary.opacity(0.7)).help(help)
    }

    /// 보여 줄 한두 줄: 최신 AI 요약이 있으면 그것, 없으면 최근 알림
    func preview(_ ch: NotifChannel) -> String {
        if let (s, fresh) = ai.summary(ch), fresh, !s.summary.isEmpty { return s.summary }
        guard let n = ch.items.first else { return "" }
        let who = n.subtitle.isEmpty || n.subtitle == ch.name ? n.title : n.subtitle
        return who.isEmpty || who == ch.name ? n.body : "\(who): \(n.body)"
    }

    func card(_ ch: NotifChannel) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(nsImage: NotifCenter.appIcon(ch.bundle)).resizable().frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(ch.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if ch.items.count > 1 { CountBadge(n: ch.items.count) }
                    Spacer(minLength: 4)
                    if let d = ch.items.first?.date { Text(NotifCard.time(d)).font(.system(size: 11)).foregroundStyle(.primary.opacity(0.6)) }
                }
                Text(preview(ch)).font(.system(size: 12)).foregroundStyle(.primary.opacity(0.78)).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .pinCard(18)
        .contentShape(Rectangle())
        .onTapGesture { if let n = ch.items.first { nc.open(n) } }
        .contextMenu { menu(ch) }
        .modifier(PinDismiss(inset: 6) { nc.dismiss(ch.items) })
    }

    func thinRow(_ ch: NotifChannel) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: NotifCenter.appIcon(ch.bundle)).resizable().frame(width: 16, height: 16)
            Text(ch.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
            Spacer(minLength: 4)
            CountBadge(n: ch.items.count)
        }
        .padding(.horizontal, 12).frame(height: 28)
        .contentShape(Rectangle())
        .onTapGesture { if let n = ch.items.first { nc.open(n) } }
        .help(preview(ch))
        .contextMenu { menu(ch) }
        .modifier(PinDismiss(inset: 8, centered: true) { nc.dismiss(ch.items) })
    }

    @ViewBuilder func menu(_ ch: NotifChannel) -> some View {
        Button("열기") { if let n = ch.items.first { nc.open(n) } }
        Button("모아보기에서 보기") { NotifPanelHost.toggle(from: .zero, channel: ch.key) }
        Button("읽음으로") { nc.markRead(ch) }
        Button("치우기") { nc.dismiss(ch.items) }
    }
}

/// 고정 창 줄·카드 치우기: 오른쪽으로 밀거나, 마우스를 올리면 뜨는 ×를 누른다(채널 알림 전부, 알림 센터에서도 닫힌다)
private struct PinDismiss: ViewModifier {
    var inset: CGFloat
    var centered = false
    let onDismiss: () -> Void
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: centered ? .trailing : .topTrailing) {
                if hover {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                            .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 0.5))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.primary.opacity(0.75)).help("치우기")
                    .padding(centered ? .trailing : [.top, .trailing], inset)
                    .transition(.opacity)
                }
            }
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
            .swipeToDismiss(onDismiss)
    }
}

private struct CountBadge: View {
    let n: Int
    var body: some View {
        Text("\(n)").font(.system(size: 10, weight: .semibold)).monospacedDigit()
            .padding(.horizontal, 6).frame(minWidth: 18, minHeight: 16)
            .background(Capsule().fill(Color.primary.opacity(0.14)))
    }
}

private extension View {
    /// 고정 창 카드: 유리 위에 창 배경색 면을 깔아 바탕화면이 비쳐도 글씨가 또렷하게
    func pinCard(_ corner: CGFloat) -> some View {
        background(RoundedRectangle(cornerRadius: corner, style: .continuous).fill(Color(nsColor: .windowBackgroundColor).opacity(0.72)))
            .glassCard(corner)
    }
}
