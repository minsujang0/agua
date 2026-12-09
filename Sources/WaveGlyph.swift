import AppKit
import QuartzCore
import SwiftUI

// MARK: - 시작 버튼 그림: 앱 아이콘처럼 유리 알약 안에 물이 찰랑인다
// 평소: 물결이 천천히 옆으로 흐르고 수면이 살짝 오르내린다.
// 호버: 물결이 빨라지고 높아진다. 누르면: 물이 한쪽으로 쏠렸다 돌아온다(출렁).
// 애니메이션은 모두 CoreAnimation 레이어 애니메이션이라 렌더 서버가 돌린다. 메인 스레드는 매 프레임 일하지 않는다.
// 손쉬운 사용의 '동작 줄이기'가 켜져 있으면 평소 물결은 멈춰 둔다.

final class WaveGlyphView: NSView {
    private let shell = CALayer()        // 유리 알약(테두리·옅은 바탕)
    private let tank = CALayer()         // 물 담는 그릇(알약 모양으로 잘림, 출렁일 때 기울어짐)
    private let water = CAGradientLayer()// 물 색
    private let waveMask = CAShapeLayer()// 물결 모양(옆으로 흐름)
    private let shine = CALayer()        // 위쪽 반사광
    private var built = false
    private(set) var hovering = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // 누르기·호버는 SwiftUI가 받는다

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        build()
        CATransaction.commit()
    }

    private var waveLength: CGFloat { bounds.width * 0.9 }

    private func build() {
        let b = bounds
        guard b.width > 4, let root = layer else { return }
        let h = b.height
        if !built {
            built = true
            shell.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
            shell.borderWidth = 1
            shell.backgroundColor = NSColor(srgbRed: 0.78, green: 0.92, blue: 1, alpha: 0.38).cgColor
            shell.masksToBounds = true
            root.addSublayer(shell)
            shell.addSublayer(tank)
            water.colors = [NSColor(srgbRed: 0.35, green: 0.80, blue: 1.0, alpha: 1).cgColor,
                            NSColor(srgbRed: 0.10, green: 0.45, blue: 0.95, alpha: 1).cgColor]
            water.startPoint = CGPoint(x: 0.5, y: 0); water.endPoint = CGPoint(x: 0.5, y: 1)
            water.mask = waveMask
            waveMask.fillColor = NSColor.black.cgColor
            tank.addSublayer(water)
            shine.backgroundColor = NSColor.white.withAlphaComponent(0.55).cgColor
            root.addSublayer(shine)
        }
        shell.frame = b
        shell.cornerRadius = h / 2
        // 기울여도 모서리가 비지 않게 그릇을 알약보다 넉넉히 잡는다
        tank.frame = b.insetBy(dx: -b.width * 0.2, dy: -h * 0.3)
        // 물: 그릇 폭 + 물결 한 주기만큼 넓게 그려 두고 옆으로 한 주기씩 민다(이음매 없이 반복)
        let L = waveLength
        water.frame = CGRect(x: 0, y: 0, width: tank.bounds.width + L, height: tank.bounds.height)
        waveMask.frame = water.bounds
        waveMask.path = Self.wavePath(width: water.bounds.width, height: water.bounds.height,
                                      level: tank.bounds.height * 0.5 + h * 0.02, amp: h * 0.11, length: L)
        shine.frame = CGRect(x: b.width * 0.18, y: h * 0.14, width: b.width * 0.34, height: max(1.5, h * 0.13))
        shine.cornerRadius = shine.bounds.height / 2
        startIdle()
    }

    /// 수면 높이 level(위에서부터), 진폭 amp, 주기 length인 사인 물결 아래를 채운 경로(위쪽 원점)
    static func wavePath(width: CGFloat, height: CGFloat, level: CGFloat, amp: CGFloat, length: CGFloat) -> CGPath {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: height))
        var x: CGFloat = 0
        while x <= width {
            p.addLine(to: CGPoint(x: x, y: level + sin(x / length * 2 * .pi) * amp))
            x += 2
        }
        p.addLine(to: CGPoint(x: width, y: height))
        p.closeSubpath()
        return p
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func startIdle() {
        guard water.animation(forKey: "flow") == nil, !reduceMotion else { return }
        let x0 = water.bounds.width / 2
        let flow = CABasicAnimation(keyPath: "position.x")
        flow.fromValue = x0; flow.toValue = x0 - waveLength
        flow.duration = 3.2; flow.repeatCount = .infinity
        water.add(flow, forKey: "flow")
        let bob = CABasicAnimation(keyPath: "transform.translation.y")
        bob.fromValue = -bounds.height * 0.03; bob.toValue = bounds.height * 0.03
        bob.duration = 2.3; bob.autoreverses = true; bob.repeatCount = .infinity
        bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        tank.add(bob, forKey: "bob")
    }

    /// 애니메이션 속도를 끊김 없이 바꾼다(지금 시점을 기준으로 시간축만 갈아 끼움)
    private func setSpeed(_ l: CALayer, _ s: Float) {
        let now = l.convertTime(CACurrentMediaTime(), from: nil)
        l.timeOffset = now
        l.beginTime = CACurrentMediaTime()
        l.speed = s
    }

    func setHover(_ on: Bool) {
        guard on != hovering else { return }
        hovering = on
        setSpeed(water, on ? 2.6 : 1)
        // 물결 높이: 수면 레이어를 세로로 늘려 진폭을 키운다
        let a = CABasicAnimation(keyPath: "transform.scale.y")
        a.fromValue = (water.presentation()?.value(forKeyPath: "transform.scale.y") as? CGFloat) ?? (on ? 1 : 1.5)
        a.toValue = on ? 1.5 : 1
        a.duration = 0.35
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        water.setValue(on ? 1.5 : 1, forKeyPath: "transform.scale.y")
        water.add(a, forKey: "amp")
    }

    /// 눌렀을 때: 물이 오른쪽으로 쏠렸다가 왼쪽으로, 잦아들며 제자리
    func slosh() {
        let k = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        k.values = [0, 0.32, -0.22, 0.12, -0.05, 0]
        k.keyTimes = [0, 0.18, 0.42, 0.64, 0.84, 1]
        k.duration = 0.9
        k.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 5)
        tank.add(k, forKey: "slosh")
    }
}

struct WaveGlyph: NSViewRepresentable {
    var hover: Bool
    var splash: Int     // 바뀔 때마다 한 번 출렁인다
    final class Coordinator { var splash = 0 }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WaveGlyphView {
        context.coordinator.splash = splash
        return WaveGlyphView(frame: .zero)
    }
    func updateNSView(_ v: WaveGlyphView, context: Context) {
        v.setHover(hover)
        if splash != context.coordinator.splash {
            context.coordinator.splash = splash
            v.slosh()
        }
    }
}

// MARK: - 시작 버튼 전체를 채우는 물(앨범아트 바 배경과 같은 말투)
// 동그란 유리 버튼 전체가 물이다. 앱 아이콘 색(하늘·파랑·흰빛)의 흐릿한 덩어리 세 개가 천천히 떠다니며 섞이고,
// 아래쪽엔 반투명 물결 두 겹이 서로 반대로 흐른다. 전체를 옅게 둬서 뒤 유리가 비친다.
// 호버: 흐름이 빨라지고 진해진다. 누르면: 물결이 출렁하고 덩어리가 톡 튄다.
// 모두 CoreAnimation 레이어 애니메이션이라 메인 스레드는 매 프레임 일하지 않는다. '동작 줄이기'면 멈춘 모습으로 둔다.

final class WaterOrbView: NSView {
    private let clip = CALayer()
    private let content = CALayer()          // 속도·밝기를 한꺼번에 바꾸는 틀
    private var blobs: [CAGradientLayer] = []
    private let waves = CALayer()             // 물결 두 겹(출렁일 때 기울어짐)
    private var waveLayers: [CAShapeLayer] = []
    private let gloss = CAGradientLayer()     // 위쪽 유리 반사
    private var builtSize: CGSize = .zero
    private(set) var hovering = false

    static let blobColors: [NSColor] = [
        NSColor(srgbRed: 0.55, green: 0.90, blue: 1.00, alpha: 1),   // 하늘
        NSColor(srgbRed: 0.25, green: 0.65, blue: 1.00, alpha: 1),   // 파랑(밝게)
        NSColor(srgbRed: 0.85, green: 0.97, blue: 1.00, alpha: 0.8),   // 물빛 흰색
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard bounds.width > 4, bounds.size != builtSize, let root = layer else { return }
        builtSize = bounds.size
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        build(in: root)
        CATransaction.commit()
    }

    private func build(in root: CALayer) {
        let b = bounds, d = b.width
        clip.frame = b
        clip.cornerRadius = d / 2
        clip.masksToBounds = true
        root.addSublayer(clip)
        content.frame = b
        content.opacity = 0.82
        clip.addSublayer(content)
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // 흐릿한 색 덩어리: 버튼보다 조금 큰 원형 그라데이션이 원 안을 천천히 맴돈다
        blobs = Self.blobColors.enumerated().map { i, c in
            let g = CAGradientLayer()
            g.type = .radial
            g.colors = [c.withAlphaComponent(c.alphaComponent * 0.85).cgColor, c.withAlphaComponent(0).cgColor]
            g.startPoint = CGPoint(x: 0.5, y: 0.5); g.endPoint = CGPoint(x: 1, y: 1)
            let s = d * [1.05, 0.95, 0.8][i]
            g.bounds = CGRect(x: 0, y: 0, width: s, height: s)
            g.position = CGPoint(x: d * [0.35, 0.65, 0.5][i], y: d * [0.4, 0.62, 0.3][i])
            content.addSublayer(g)
            if !still {
                // 원 안을 도는 경로(덩어리마다 반지름·방향·속도가 달라 섞임이 반복돼 보이지 않게)
                let r = d * [0.18, 0.22, 0.15][i]
                let path = CGMutablePath()
                path.addEllipse(in: CGRect(x: g.position.x - r, y: g.position.y - r * 0.8, width: 2 * r, height: 1.6 * r))
                let orbit = CAKeyframeAnimation(keyPath: "position")
                orbit.path = path
                orbit.calculationMode = .paced
                orbit.duration = [9.0, 12.0, 7.5][i]
                orbit.repeatCount = .infinity
                if i == 1 { orbit.speed = -1 }
                g.add(orbit, forKey: "orbit")
                let br = CABasicAnimation(keyPath: "transform.scale")
                br.fromValue = 0.9; br.toValue = 1.12
                br.duration = [4.2, 5.1, 3.6][i]; br.autoreverses = true; br.repeatCount = .infinity
                br.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                g.add(br, forKey: "breathe")
            }
            return g
        }

        // 물결 두 겹: 아래 절반을 채우고 서로 반대로 흐른다
        waves.frame = b.insetBy(dx: -d * 0.25, dy: -d * 0.2)
        content.addSublayer(waves)
        let L = d * 0.85
        waveLayers = [(0.45, 0.10, 3.4, false, 0.55), (0.30, 0.07, 4.6, true, 0.50)].map { alpha, ampK, dur, reverse, levelK in
            let w = waves.bounds.width + L, h = waves.bounds.height
            let l = CAShapeLayer()
            l.anchorPoint = .zero
            l.frame = CGRect(x: 0, y: 0, width: w, height: h)
            l.path = WaveGlyphView.wavePath(width: w, height: h, level: d * 0.2 + d * levelK, amp: d * ampK, length: L)
            l.fillColor = NSColor(srgbRed: 0.35, green: 0.78, blue: 1.0, alpha: alpha).cgColor
            waves.addSublayer(l)
            if !still {
                let move = CABasicAnimation(keyPath: "position.x")
                move.fromValue = reverse ? -L : 0; move.toValue = reverse ? 0 : -L
                move.duration = dur; move.repeatCount = .infinity
                l.add(move, forKey: "flow")
            }
            return l
        }
        if !still {
            let bob = CABasicAnimation(keyPath: "transform.translation.y")
            bob.fromValue = -d * 0.025; bob.toValue = d * 0.025
            bob.duration = 2.6; bob.autoreverses = true; bob.repeatCount = .infinity
            bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            waves.add(bob, forKey: "bob")
        }

        // 위쪽 유리 반사: 물 위에 얇게 덮어 유리 안에 물이 든 느낌
        gloss.frame = b
        gloss.colors = [NSColor.white.withAlphaComponent(0.35).cgColor, NSColor.white.withAlphaComponent(0).cgColor]
        gloss.startPoint = CGPoint(x: 0.5, y: 0); gloss.endPoint = CGPoint(x: 0.5, y: 0.5)
        clip.addSublayer(gloss)
    }

    /// 속도를 끊김 없이 바꾼다(지금 시점 기준으로 시간축만 갈아 끼움)
    private func setSpeed(_ s: Float) {
        let now = content.convertTime(CACurrentMediaTime(), from: nil)
        content.timeOffset = now
        content.beginTime = CACurrentMediaTime()
        content.speed = s
    }

    func setHover(_ on: Bool) {
        guard on != hovering else { return }
        hovering = on
        setSpeed(on ? 2.4 : 1)
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = content.presentation()?.opacity ?? content.opacity
        a.toValue = on ? 1 : 0.82
        a.duration = 0.3
        content.opacity = on ? 1 : 0.82
        content.add(a, forKey: "glow")
    }

    /// 누르면: 물결이 좌우로 출렁이고, 덩어리가 톡 튀었다 가라앉는다
    func slosh() {
        let k = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        k.values = [0, 0.28, -0.2, 0.1, -0.04, 0]
        k.keyTimes = [0, 0.18, 0.42, 0.64, 0.84, 1]
        k.duration = 0.9
        waves.add(k, forKey: "slosh")
        for (i, g) in blobs.enumerated() {
            let p = CAKeyframeAnimation(keyPath: "transform.scale")
            p.values = [1, 1.25, 0.95, 1]
            p.keyTimes = [0, 0.3, 0.7, 1]
            p.duration = 0.6
            p.beginTime = CACurrentMediaTime() + Double(i) * 0.05
            g.add(p, forKey: "pop")
        }
    }
}

struct WaterOrb: NSViewRepresentable {
    var hover: Bool
    var splash: Int
    final class Coordinator { var splash = 0 }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WaterOrbView {
        context.coordinator.splash = splash
        return WaterOrbView(frame: .zero)
    }
    func updateNSView(_ v: WaterOrbView, context: Context) {
        v.setHover(hover)
        if splash != context.coordinator.splash {
            context.coordinator.splash = splash
            v.slosh()
        }
    }
}
