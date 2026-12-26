import AppKit
import SwiftUI

// MARK: - 시스템 글래스 표면
// SessionDock(chat-sessions/src/Dock.swift CardView)에서 실측으로 찾은 설정을 그대로 쓴다.
//  - macOS 26+의 NSGlassEffectView는 NSVisualEffectView 재질과 달리 뒤를 '굴절'시킨다. 어떤 재질·투명도 조합도 이 느낌이 안 난다.
//  - tintColor는 색을 입히지 않고 어둡게만 한다 → nil.
//  - style 0 = 보통(Regular) 글래스, 1 = 거의 투명(Clear).
//  - _adaptiveAppearance 기본값 2는 뒤 배경 밝기를 따라 카드마다 밝기가 달라진다(어두운 배경 위에선 회색). 1로 고정.
//  - appearance를 시스템 라이트/다크에 고정해 뒤 배경을 따라 뒤집히지 않게 한다.
//  - 글래스는 그림자를 스스로 그린다. 창 그림자를 또 얹으면 그 그림자를 굴절시켜 회색이 된다 → 창 그림자 끔.
// 비활성 앱이어도 흐려지지 않는다(NSPopover·NSVisualEffectView .followsWindowActiveState와 다름).

/// 바·패널 글래스. 창이 늘 '키 창 모습'이라고 답하므로(KeyLook), 키 상태가 바뀔 때마다 그 값을 다시 읽어 밝은 모습을 유지한다.
@available(macOS 26.0, *)
final class SteadyGlass: NSGlassEffectView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshKeyLook()
    }
    func refreshKeyLook() {
        let sel = Selector(("_windowChangedKeyState"))
        if responds(to: sel) { perform(sel) }
    }
}

/// 창이 키 창이 아니어도 '활성(키) 모습'으로 그려지게 하는 답들. Liquid Glass는 이 판정으로 밝은 모습과 회색으로 가라앉은 모습을 고른다.
/// BarPanel·GlassPanel에 같은 내용을 넣는다(Swift는 NSPanel 하위 클래스끼리 구현을 공유할 수 없어 매크로 대신 복사).

enum Glass {
    static let available = NSClassFromString("NSGlassEffectView") != nil

    /// 설정: 글래스 종류(0 보통, 1 투명)
    static let styleKey = "glassStyle"
    /// 기본은 투명(Clear). 설정에서 보통(또렷)으로 바꿀 수 있다.
    static var clearStyle: Bool { (UserDefaults.standard.object(forKey: styleKey) as? Int ?? 1) == 1 }
    static var isDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 글래스 둘레 여백. 글래스는 바깥에 테두리 광택과 그림자를 그리는데, 창이 글래스 크기와 딱 맞으면
    /// 그게 창 경계에서 잘려 모서리에 회색 호·얼룩이 남는다. 여백은 투명이라 클릭은 뒤로 넘어간다.
    static let margin: CGFloat = 18

    /// 투명 글래스 밑 젖빛 블러 세기(0이면 끔). 설정에서 고른다.
    static let frostKey = "glassFrost"
    static var frost: CGFloat { CGFloat(UserDefaults.standard.object(forKey: frostKey) as? Double ?? 1) }
    static let frostLevels: [(String, Double)] = [("없음", 0), ("살짝", 0.6), ("흐릿하게", 1)]

    /// 글래스 크기(frame)에 여백을 더한 창 크기
    static func windowFrame(for glass: NSRect) -> NSRect { glass.insetBy(dx: -margin, dy: -margin) }

    /// 글래스 위에 SwiftUI 내용을 얹은 뷰. 패널 contentView로 쓴다(둘레에 margin만큼 투명 여백).
    /// dark: nil이면 시스템 라이트/다크를 따르고, 값을 주면 그 모습으로 고정한다(앨범아트 배경을 까는 미디어 카드는 늘 어둡게).
    static func host<V: View>(_ root: V, corner: CGFloat, clear: Bool = Glass.clearStyle, dark: Bool? = nil) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        func pin(_ v: NSView) {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: margin),
                v.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -margin),
                v.topAnchor.constraint(equalTo: container.topAnchor, constant: margin),
                v.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -margin),
            ])
        }
        // 바깥 그림자: 흰 배경 위에서도 패널 윤곽이 보이게 한다(시작 메뉴 카드와 같은 LiftBox).
        pin(LiftBox(corner: corner, lift: true))
        // 젖빛 층: 투명 글래스는 뒤를 거의 안 흐려서 뒤 글씨가 내용 글자와 겹쳐 읽힌다.
        // 글래스 밑에 강한 블러를 한 겹 깔아 뒤 형태는 뭉개고 색·밝기만 비치게 한다(글래스의 테두리 광택은 그대로).
        if clear && Glass.available {
            let f = NSVisualEffectView()
            f.material = .fullScreenUI
            f.blendingMode = .behindWindow
            f.state = .active
            f.wantsLayer = true
            f.layer?.cornerRadius = corner
            f.layer?.cornerCurve = .continuous
            f.layer?.masksToBounds = true
            f.alphaValue = Glass.frost
            pin(f)
        }
        pin(glassView(root, corner: corner, clear: clear, dark: dark ?? isDark))
        // 가는 테두리는 글래스 위에 얹어야 보인다. 클릭은 통과시킨다(LiftBox.hitTest).
        let rim = LiftBox(corner: corner, lift: false); rim.addRim(); pin(rim)
        return container
    }

    /// 글래스 없이 투명한 바탕에 SwiftUI만 얹는다. 카드마다 GlassCard를 따로 까는 화면(시작 메뉴)에 쓴다.
    static func bareHost<V: View>(_ root: V) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        let hosting = FirstMouseHostingView(rootView: AnyView(root))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: margin),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -margin),
            hosting.topAnchor.constraint(equalTo: container.topAnchor, constant: margin),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -margin),
        ])
        return container
    }

    private static func glassView<V: View>(_ root: V, corner: CGFloat, clear: Bool, dark: Bool) -> NSView {
        let hosting = FirstMouseHostingView(rootView: AnyView(root))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        if #available(macOS 26.0, *) {
            let g = SteadyGlass(frame: .zero)
            g.setValue(corner, forKey: "cornerRadius")
            g.setValue(nil, forKey: "tintColor")
            g.setValue(clear ? 1 : 0, forKey: "style")
            g.setValue(1, forKey: "_adaptiveAppearance")
            g.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            g.setValue(hosting, forKey: "contentView")
            return g
        }
        let e = NSVisualEffectView()
        e.material = .menu
        e.blendingMode = .behindWindow
        e.state = .active
        e.wantsLayer = true
        e.layer?.cornerRadius = corner
        e.layer?.cornerCurve = .continuous
        e.layer?.masksToBounds = true
        hosting.frame = e.bounds
        hosting.autoresizingMask = [.width, .height]
        e.addSubview(hosting)
        return e
    }

    /// 글래스 패널 공통 설정
    static func prepare(_ p: NSPanel) {
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = !available
    }
}

/// SwiftUI 배경으로 까는 글래스 면(알약 바). 바는 흰 아이콘을 쓰므로 어두운 글래스로 고정한다.
struct GlassSurface: NSViewRepresentable {
    var corner: CGFloat
    /// nil이면 설정(보통/투명)을 따른다. 선택 렌즈처럼 늘 또렷해야 하는 곳은 0(보통)을 준다.
    var style: Int? = nil
    /// 바는 흰 아이콘이라 어두운 글래스. 선택 렌즈는 밝은 글래스로 띄운다.
    var dark = true
    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26.0, *) {
            let g = SteadyGlass(frame: .zero)
            g.setValue(corner, forKey: "cornerRadius")
            g.setValue(nil, forKey: "tintColor")
            g.setValue(style ?? (Glass.clearStyle ? 1 : 0), forKey: "style")
            g.setValue(1, forKey: "_adaptiveAppearance")
            g.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            return g
        }
        let e = NSVisualEffectView()
        e.material = .hudWindow
        e.blendingMode = .behindWindow
        e.state = .active
        e.appearance = NSAppearance(named: .darkAqua)
        e.wantsLayer = true
        e.layer?.cornerRadius = corner
        e.layer?.cornerCurve = .continuous
        e.layer?.masksToBounds = true
        return e
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

/// 떠 있는 유리 카드 한 장(SwiftUI 배경용). 패널 글래스와 같은 설정: 시스템 라이트/다크, 투명 스타일이면 밑에 젖빛 층.
struct GlassCard: NSViewRepresentable {
    var corner: CGFloat
    /// nil이면 설정(보통/투명)을 따른다. 0(보통)은 더 또렷한 유리 — 선택 렌즈에 쓴다.
    var style: Int? = nil
    /// 바깥 그림자와 가는 테두리. 흰 배경 위에서도 카드 윤곽이 보이게 한다. 선택 렌즈는 끈다.
    var lift = true
    func makeNSView(context: Context) -> NSView {
        let box = LiftBox(corner: corner, lift: lift)
        func fill(_ v: NSView) { v.frame = box.bounds; v.autoresizingMask = [.width, .height]; box.addSubview(v) }
        let clear = style.map { $0 == 1 } ?? Glass.clearStyle
        if clear && Glass.available {
            let f = NSVisualEffectView()
            f.material = .fullScreenUI
            f.blendingMode = .behindWindow
            f.state = .active
            f.wantsLayer = true
            f.layer?.cornerRadius = corner
            f.layer?.cornerCurve = .continuous
            f.layer?.masksToBounds = true
            f.alphaValue = Glass.frost
            fill(f)
        }
        if #available(macOS 26.0, *) {
            let g = SteadyGlass(frame: .zero)
            g.setValue(corner, forKey: "cornerRadius")
            g.setValue(nil, forKey: "tintColor")
            g.setValue(clear ? 1 : 0, forKey: "style")
            g.setValue(1, forKey: "_adaptiveAppearance")
            g.appearance = NSAppearance(named: Glass.isDark ? .darkAqua : .aqua)
            fill(g)
        } else {
            let e = NSVisualEffectView()
            e.material = .menu
            e.blendingMode = .behindWindow
            e.state = .active
            e.wantsLayer = true
            e.layer?.cornerRadius = corner
            e.layer?.cornerCurve = .continuous
            e.layer?.masksToBounds = true
            fill(e)
        }
        box.addRim()
        return box
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

/// 글래스 카드 바탕 상자: 밖으로 부드러운 그림자, 안쪽 가장자리에 가는 테두리.
/// 투명 글래스는 흰 배경과 거의 같은 색이 돼서 윤곽이 사라지는데, 그림자와 테두리가 그 경계를 그려 준다.
final class LiftBox: NSView {
    let corner: CGFloat, lift: Bool
    private let rim = CALayer()
    /// 그림자는 카드 바깥에만 그린다. 안쪽까지 그리면 투명 글래스 너머로 비쳐 카드가 탁해진다.
    private let shade = CALayer(), shadeMask = CAShapeLayer()
    init(corner: CGFloat, lift: Bool) {
        self.corner = corner; self.lift = lift
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        if lift {
            shade.shadowColor = NSColor.black.cgColor
            shade.shadowOpacity = Glass.isDark ? 0.45 : 0.18
            shade.shadowRadius = 12
            shade.shadowOffset = CGSize(width: 0, height: -4)
            shadeMask.fillRule = .evenOdd
            shade.mask = shadeMask
            shade.zPosition = -10
            layer?.addSublayer(shade)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    /// 장식일 뿐이라 클릭·호버는 아래(또는 위) 내용으로 넘긴다.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// 테두리는 글래스 위에 올라가야 보이므로 서브뷰를 다 깐 뒤 맨 위에 붙인다.
    func addRim() {
        rim.cornerRadius = corner
        rim.cornerCurve = .continuous
        rim.borderWidth = 0.5
        rim.borderColor = (Glass.isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).cgColor
        rim.zPosition = 10
        layer?.addSublayer(rim)
    }
    override func layout() {
        super.layout()
        // 크기 바뀜을 애니메이션하지 않는다. 암시적 애니메이션이 켜져 있으면 패널이 뜰 때 테두리·그림자가 0에서 커지며 깜빡인다.
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        rim.frame = bounds
        guard lift else { return }
        let card = CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil)
        shade.frame = bounds
        shade.shadowPath = card
        let m = CGMutablePath()
        m.addRect(bounds.insetBy(dx: -40, dy: -40))
        m.addPath(card)
        shadeMask.path = m
    }
}

extension View {
    /// 유리 카드 위에 얹기
    func glassCard(_ corner: CGFloat = 20) -> some View { background(GlassCard(corner: corner)) }
    /// 호버·선택 때만 또렷한 유리 렌즈를 깐다(회색 면 대신). 바의 선택 렌즈와 같은 말투.
    func glassLens(_ on: Bool, corner: CGFloat = 12) -> some View {
        background {
            if on { GlassCard(corner: corner, style: 0, lift: false).transition(.opacity.animation(.easeOut(duration: 0.12))) }
        }
    }
}

/// 글래스 위 공통 색(시스템 라이트/다크를 그대로 따른다)
enum Ink {
    static let hover = Color.primary.opacity(0.08)
    static let press = Color.primary.opacity(0.14)
    static let chip = Color.primary.opacity(0.06)
    static let line = Color.primary.opacity(0.10)
}

/// 바 위에 뜨는 글래스 패널(시작 메뉴, 미디어 카드 등). 키 입력을 받을 수 있고 앱을 활성화하지 않는다.
final class GlassPanel: NSPanel {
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
    private var monitors: [Any] = []
    var onClose: (() -> Void)?
    /// 닫히기 시작할 때(onClose는 닫힘 애니메이션이 끝난 뒤)
    var onDismiss: (() -> Void)?
    /// 고정 창(알림 고정 등): 바깥 클릭·Esc로 닫히지 않고, 열 때 키 창이 되지 않는다
    var sticky = false

    convenience init<V: View>(_ root: V, size: NSSize, corner: CGFloat = 18, bare: Bool = false, dark: Bool? = nil) {
        self.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                  backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        Glass.prepare(self)
        if let dark { appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
        contentView = bare ? Glass.bareHost(root) : Glass.host(root, corner: corner, dark: dark)
    }

    /// 바깥을 누르거나 Esc를 누르면 닫힌다.
    /// 아래 가운데를 축으로 줄이고 내린 변환(열릴 때 시작점, 닫힐 때 끝점)
    private func shrunk(_ scale: CGFloat, drop: CGFloat) -> CATransform3D {
        // 레이어 변환은 anchorPoint를 축으로 걸린다. AppKit이 contentView 레이어의 anchorPoint·뒤집힘을 정하므로
        // 실제 값을 읽어 '아래 가운데(바 쪽)'를 축으로 줄이고, 화면 아래쪽으로 drop만큼 내린다.
        // 축을 가정해서 계산하면 닫힐 때 패널이 줄지 않고 옆으로 튀며 커졌다 사라진다(녹화로 확인).
        guard let l = contentView?.layer else { return CATransform3DIdentity }
        let b = l.bounds
        let flipped = l.isGeometryFlipped || (contentView?.isFlipped ?? false)
        let ax = b.width * l.anchorPoint.x, ay = b.height * l.anchorPoint.y
        let px = b.width / 2, py = flipped ? b.height : 0
        let down: CGFloat = flipped ? drop : -drop
        var t = CATransform3DMakeTranslation(px - ax, py - ay + down, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, ax - px, ay - py, 0)
    }


    /// frame은 글래스(보이는 카드) 크기. 창은 둘레 여백만큼 크게 잡는다.
    func present(at frame: NSRect, animated: Bool = true) {
        closing = false
        closingSince = nil
        setFrame(Glass.windowFrame(for: frame), display: true)
        alphaValue = animated ? 0 : 1
        orderFrontRegardless()
        if !sticky { makeKey() }
        // 글자 많은 패널은 비침을 주지 않는다(뒤 글씨가 섞여 읽기 어렵다) → 끝 alpha는 1
        NSAnimationContext.runAnimationGroup { c in c.duration = 0.16; c.timingFunction = .init(name: .easeOut); animator().alphaValue = 1 }
        // 바에서 튀어 오르듯: 92%·18pt 아래에서 스프링으로 제자리(살짝 넘쳤다 돌아옴)
        if let v = contentView {
            v.wantsLayer = true
            if let l = v.layer {
                // 닫을 때 붙인 축소 애니메이션(끝 상태 유지)을 떼야 한다. 남아 있으면 다시 쓰는 패널이 열림 애니메이션 끝에 96%로 줄어든다.
                l.removeAnimation(forKey: "out")
                let a = CASpringAnimation(keyPath: "transform")
                a.fromValue = shrunk(0.92, drop: 18)
                a.toValue = CATransform3DIdentity
                a.mass = 1; a.stiffness = 260; a.damping = 20; a.initialVelocity = 2
                a.duration = a.settlingDuration
                l.transform = CATransform3DIdentity
                l.add(a, forKey: "pop")
            }
        }
        closeClick = nil
        if sticky { return }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.closeClick = nil
            self?.dismiss()
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] e in
            guard let self else { return e }
            if e.type == .keyDown, e.keyCode == 53 { self.dismiss(); return nil }
            if e.type != .keyDown, e.window !== self, !(e.window is GlassPanel) {
                if !self.closing { self.closeClick = e.eventNumber }
                self.dismiss()
            }
            return e
        }) { monitors.append(l) }
    }

    /// 닫히는 중(애니메이션 0.12초). 바깥 클릭 감시와 버튼 탭이 연달아 닫기를 부르면 두 번째는 무시한다.
    /// 무시하지 않으면 닫힘 애니메이션이 중간에 처음부터 다시 시작돼 덜컹인다(버튼을 눌러 닫을 때).
    private(set) var closing = false
    /// 닫힘을 시작한 때. 닫힘 완료 콜백이 안 와서 closing이 남는 경우를 알아본다.
    private(set) var closingSince: Date?
    /// 이 앱 안의 클릭(바의 알약 등)으로 닫혔으면 그 mouseDown의 eventNumber. 짝이 되는 mouseUp도 같은 번호다.
    /// 그래서 그 클릭의 탭이 '닫기 클릭'인지, 닫힌 뒤 새로 누른 클릭인지 시간 대신 번호로 가른다.
    private(set) var closeClick: Int?

    func dismiss() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        guard isVisible, !closing else { return }
        closing = true
        closingSince = Date()
        onDismiss?()
        if let l = contentView?.layer {
            let a = CABasicAnimation(keyPath: "transform")
            a.fromValue = CATransform3DIdentity
            a.toValue = shrunk(0.96, drop: 8)
            a.duration = 0.14
            a.timingFunction = CAMediaTimingFunction(name: .easeIn)
            a.fillMode = .forwards; a.isRemovedOnCompletion = false
            l.add(a, forKey: "out")
        }
        NSAnimationContext.runAnimationGroup({ c in c.duration = 0.14; c.timingFunction = .init(name: .easeIn); animator().alphaValue = 0
        }) { [weak self] in
            self?.closing = false
            self?.closingSince = nil
            self?.orderOut(nil)
            self?.onClose?()
        }
    }


}

/// 패널 안 항목이 차례로 떠오르게 한다(index마다 30ms 늦게, 아래 10pt에서 스프링으로)
private struct StaggerVisibleKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// 다시 쓰는 패널이 보이는 중인가. 닫히면(false) 항목을 소리 없이 숨겨 두고, 열리면(true) 거기서부터 떠오른다.
    /// 열 때 숨기고 다시 띄우면 이전 모습이 한 프레임 보였다가 줄어드는 글리치가 생긴다.
    var staggerVisible: Bool { get { self[StaggerVisibleKey.self] } set { self[StaggerVisibleKey.self] = newValue } }
}

struct StaggerIn: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.staggerVisible) private var visible
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 10)
            .scaleEffect(shown ? 1 : 0.97, anchor: .top)
            .onAppear { if visible { rise() } }
            .onChange(of: visible) { _, v in
                if v { rise() } else {
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { shown = false }
                }
            }
    }
    private func rise() {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78).delay(0.04 + Double(min(index, 12)) * 0.03)) { shown = true }
    }
}

extension View {
    func staggerIn(_ index: Int) -> some View { modifier(StaggerIn(index: index)) }
}
