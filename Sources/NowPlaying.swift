import AppKit
import SwiftUI
import CoreImage

// MARK: - 지금 재생 중(음악)
// macOS 15.4부터 MediaRemote는 Apple 서명 프로세스만 읽을 수 있다. 그래서 번들 안의 작은 라이브러리를
// /usr/bin/perl이 불러 대신 읽고(Helper/NowPlaying.m), 바뀔 때마다 JSON 한 줄을 보낸다. 재생 명령은 표준 입력으로.

final class NowPlaying: ObservableObject {
    static let shared = NowPlaying()

    @Published private(set) var title = ""
    @Published private(set) var artist = ""
    @Published private(set) var album = ""
    @Published private(set) var playing = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var art: NSImage?
    @Published private(set) var artHash = ""
    @Published private(set) var bundle = ""
    /// 앨범아트 대표색(물결·페이드 연출에 씀)
    @Published private(set) var accent = Color(red: 0.45, green: 0.5, blue: 1.0)
    @Published private(set) var helperOK = false
    @Published private(set) var accentNS = NSColor(red: 0.45, green: 0.5, blue: 1.0, alpha: 1)

    private var elapsed: Double = 0
    private var stamp: Double = 0
    private var rate: Double = 0
    private var proc: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var restarts = 0

    var hasTrack: Bool { !title.isEmpty }

    /// 지금 시점의 재생 위치(초)
    func position(at now: Date = Date()) -> Double {
        guard stamp > 0 else { return elapsed }
        let p = elapsed + (playing ? (now.timeIntervalSince1970 - stamp) * max(rate, playing ? 1 : 0) : 0)
        return duration > 0 ? min(max(p, 0), duration) : max(p, 0)
    }

    func start() {
        guard proc == nil,
              let lib = Bundle.main.path(forResource: "libnowplaying", ofType: "dylib"),
              let pl = Bundle.main.path(forResource: "nowplaying", ofType: "pl") else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [pl, lib]
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.proc = nil
                self.helperOK = false
                self.restarts += 1
                // 연달아 죽으면 간격을 늘리되 포기하지는 않는다(예전엔 20번 뒤 멈춰서, 그 뒤로 곡 정보가 영영 안 떴다)
                let delay: Double = self.restarts < 20 ? 3 : 60
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.start() }
            }
        }
        do { try p.run() } catch { return }
        proc = p
        input = inp.fileHandleForWriting
    }

    /// 재생 위치를 옮긴다. 도우미 응답을 기다리지 않고 화면부터 맞춘다.
    func seek(to t: Double) {
        let t = duration > 0 ? min(max(t, 0), duration) : max(t, 0)
        send("seek \(t)")
        elapsed = t
        stamp = Date().timeIntervalSince1970
        objectWillChange.send()
    }

    func send(_ cmd: String) {
        if let input, proc?.isRunning == true {
            try? input.write(contentsOf: Data((cmd + "\n").utf8))
        } else {
            // 도우미가 없으면 미디어 키로
            let key: Int32 = cmd == "next" ? 17 : cmd == "prev" ? 18 : 16
            BarModel.shared.mediaKey(key)
        }
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            apply(o)
        }
    }

    private func apply(_ o: [String: Any]) {
        helperOK = o["error"] == nil
        restarts = 0
        let t = (o["title"] as? String) ?? ""
        if t != title { title = t }
        artist = (o["artist"] as? String) ?? ""
        album = (o["album"] as? String) ?? ""
        playing = (o["playing"] as? Bool) ?? false
        duration = (o["duration"] as? Double) ?? 0
        elapsed = (o["elapsed"] as? Double) ?? 0
        stamp = (o["timestamp"] as? Double) ?? Date().timeIntervalSince1970
        rate = (o["rate"] as? Double) ?? (playing ? 1 : 0)
        bundle = (o["bundle"] as? String) ?? ""
        let h = (o["artHash"] as? String) ?? ""
        if let b64 = o["art"] as? String, let data = Data(base64Encoded: b64), let img = NSImage(data: data) {
            art = img
            if let c = Self.averageNSColor(img) {
                accentNS = c
                accent = Color(.sRGB, red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent), opacity: 1)
            }
        } else if h.isEmpty {
            art = nil
        }
        if h != artHash { artHash = h }
    }

    /// 앨범아트의 대표색. 평균을 내면 여러 색이 섞여 탁한 회분홍·회갈색이 되므로,
    /// 24×24로 줄인 뒤 색상(hue)을 12칸으로 나눠 '선명도(채도×명도)'가 가장 많이 쌓인 칸의 색을 고른다.
    /// 예: 검은 정장 사진에 빨간 로고가 있으면 평균은 (80,66,72) 회분홍이지만, 이 방식은 빨강을 고른다.
    /// 선명한 색이 거의 없는 흑백 아트는 평균색으로 돌아간다.
    static func averageNSColor(_ img: NSImage) -> NSColor? {
        let n = 24
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: n * n * 4)
        var weight = [CGFloat](repeating: 0, count: 12)
        var sum = [(h: CGFloat, s: CGFloat, v: CGFloat)](repeating: (0, 0, 0), count: 12)
        var avg = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0))
        for i in 0..<(n * n) {
            let c = NSColor(srgbRed: CGFloat(px[i * 4]) / 255, green: CGFloat(px[i * 4 + 1]) / 255, blue: CGFloat(px[i * 4 + 2]) / 255, alpha: 1)
            avg.r += c.redComponent; avg.g += c.greenComponent; avg.b += c.blueComponent
            let (h, s, v) = (c.hueComponent, c.saturationComponent, c.brightnessComponent)
            guard s > 0.25, v > 0.25 else { continue }
            let w = s * v, k = Int(h * 12) % 12
            weight[k] += w
            sum[k].h += h * w; sum[k].s += s * w; sum[k].v += v * w
        }
        let total = CGFloat(n * n)
        let c: NSColor
        if let k = weight.indices.max(by: { weight[$0] < weight[$1] }), weight[k] > total * 0.02 {
            let w = weight[k]
            c = NSColor(hue: sum[k].h / w, saturation: max(0.45, sum[k].s / w), brightness: max(0.7, sum[k].v / w), alpha: 1)
        } else {
            let a = NSColor(srgbRed: avg.r / total, green: avg.g / total, blue: avg.b / total, alpha: 1)
            c = NSColor(hue: a.hueComponent, saturation: min(1, a.saturationComponent * 1.3 + 0.15),
                        brightness: max(0.7, a.brightnessComponent), alpha: 1)
        }
        return c.usingColorSpace(.sRGB) ?? c
    }

    /// 재생 중인 앱이 바의 이 아이콘인가. 정확한 번들 일치, 또는 웹앱(같은 브라우저 계열)이면 창 제목에 곡 제목이 있는 쪽.
    func owns(_ item: AppItem) -> Bool {
        guard hasTrack, !bundle.isEmpty, let b = WidgetHost.shared.bundleID(item.path) else { return false }
        if b == bundle { return true }
        if b.hasPrefix(bundle + ".app.") || bundle.hasPrefix(b + ".") {
            return item.windows.contains { $0.title.localizedCaseInsensitiveContains(title) }
                || item.name.localizedCaseInsensitiveContains("music")
        }
        return false
    }

    var sourceApp: URL? {
        guard !bundle.isEmpty else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    }
}

enum MusicPrefs {
    static let trayInfo = "musicTrayInfo"
    /// 평소엔 아트·재생 버튼만 두고 마우스를 올리면 곡 정보·이전/다음을 편다
    static let trayCompact = "musicTrayCompact"
    static let wave = "musicWave"
    static let artFade = "musicArtFade"
    /// 앨범아트 번짐이 알약 폭의 몇 %에서 완전히 투명해지는지(0.3~1)
    static let artSpread = "musicArtSpread"
    /// 미디어 카드 배경에 흐린 앨범아트
    static let cardBackdrop = "mediaCardBackdrop"
    /// 미디어 카드 아래 볼륨 줄
    static let cardVolume = "mediaCardVolume"
}

func timeString(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "-:--" }
    let i = Int(s)
    return i >= 3600 ? String(format: "%d:%02d:%02d", i / 3600, i / 60 % 60, i % 60) : String(format: "%d:%02d", i / 60, i % 60)
}

// MARK: 트레이(바 오른쪽)

/// 트레이 음악 플레이어(Spotify 미니 플레이어 참고)
/// [앨범아트] [이퀄라이저·제목/아티스트] [이전 · ●재생 · 다음], 앨범 색으로 은은하게 물든 캡슐 + 맨 아래 얇은 진행선.
struct NowPlayingTray: View {
    @ObservedObject var np = NowPlaying.shared
    @AppStorage(MusicPrefs.trayInfo) var showInfo = true
    @AppStorage(MusicPrefs.artFade) var artFade = true
    @AppStorage(MusicPrefs.wave) var wave = true
    @AppStorage(MusicPrefs.trayCompact) var compact = true
    @State private var hover = false
    @State private var expanded = false
    @Environment(\.trayRoomy) var roomy
    @State private var collapseWork: DispatchWorkItem?
    @State private var frame = CGRect.zero
    /// 곡 정보·이전/다음을 보이나(자동 접기를 껐거나, 이 바에 자리가 넉넉하거나, 마우스가 올라와 있을 때)
    var open: Bool { !compact || roomy || expanded }
    /// 배경에 큰 아트가 깔려 있나(재생·정지 공통): 그동안은 캡슐 색칠과 작은 썸네일을 빼서 겹치지 않게 한다
    var flowing: Bool { wave && np.hasTrack }

    var body: some View {
        if showInfo && np.hasTrack { player } else { bareControls }
    }

    /// 곡이 없을 때(또는 곡 정보 끔): 조작 버튼만
    var bareControls: some View {
        HStack(spacing: 2) {
            TrayButton(symbol: "backward.fill") { np.send("prev") }
            TrayButton(symbol: np.hasTrack ? (np.playing ? "pause.fill" : "play.fill") : "playpause.fill") { np.send("toggle") }
            TrayButton(symbol: "forward.fill") { np.send("next") }
        }
    }

    var player: some View {
        HStack(spacing: open ? 10 : 6) {
            info
            HStack(spacing: 4) {
                if open {
                    SpotButton(symbol: "backward.fill", size: 12) { np.send("prev") }
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
                PlayCircle(playing: np.playing) { np.send("toggle") }
                if open {
                    SpotButton(symbol: "forward.fill", size: 12) { np.send("next") }
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
        }
        .padding(.leading, 5).padding(.trailing, 6)
        .frame(height: 44)
        .background(
            // 앨범 색 틴트 없이 옅은 유리막만 둔다(재생 중이든 멈췄든 같다).
            Capsule(style: .continuous).fill(Color.white.opacity(hover ? 0.14 : 0.08))
        )
        .overlay(alignment: .bottom) { progress }
        .clipShape(Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        .animation(.easeInOut(duration: 0.6), value: np.accent)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: open)
        .alwaysHover { h in
            hover = h
            // 펴기는 바로, 접기는 잠깐 기다린다(가장자리에서 들락거릴 때 깜빡이지 않게)
            collapseWork?.cancel()
            if h { expanded = true } else {
                let w = DispatchWorkItem { expanded = false }
                collapseWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
            }
        }
        .help(open ? "" : "\(np.title) — \(np.artist)")
    }

    var info: some View {
        HStack(spacing: 9) {
            ZStack {
                if let a = np.art {
                    Image(nsImage: a).resizable().aspectRatio(contentMode: .fill)
                        .id(np.artHash)
                        .transition(.opacity.combined(with: .scale(scale: 1.08)))
                } else {
                    LinearGradient(colors: [np.accent, np.accent.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").font(.system(size: 14, weight: .semibold))
                }
            }
            .frame(width: 34, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1.5)
            // 재생 중엔 배경 왼쪽 끝에 큰 아트가 깔리므로 작은 썸네일은 감춘다(자리는 그대로 둬서 글자가 안 움직이게)
            .opacity(flowing ? 0 : 1)
            .animation(.easeInOut(duration: 0.5), value: flowing)
            .scaleEffect(hover ? 1.05 : 1)
            .animation(artFade ? .easeInOut(duration: 0.9) : nil, value: np.artHash)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: hover)

            if open {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    if np.playing {
                        EqualizerBars(on: true, color: NSColor.white).frame(width: 11, height: 10)
                            .transition(.scale(scale: 0.3, anchor: .leading).combined(with: .opacity))
                    }
                    Text(np.title).font(.system(size: 12, weight: .bold)).lineLimit(1)
                }
                Text(np.artist.isEmpty ? np.album : np.artist)
                    .font(.system(size: 10.5, weight: .medium)).foregroundColor(.white.opacity(0.62)).lineLimit(1)
            }
            .frame(maxWidth: 165, alignment: .leading)
            .fixedSize()   // 제목 길이만큼만 차지(최대 165pt). 짧은 곡명일 때 가운데가 휑하지 않게
            .animation(.easeOut(duration: 0.2), value: np.playing)
            .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
        }
        .contentShape(Rectangle())
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in frame = f }
        })
        .onTapGesture { AppDelegate.shared.toggleMediaCard(from: frame) }
        .help("\(np.title) — \(np.artist)")
    }

    /// 맨 아래 얇은 진행선(Spotify 미니 플레이어처럼). Core Animation이 남은 시간 동안 끝까지 선형으로 그려 부드럽고 CPU를 안 쓴다.
    var progress: some View {
        ProgressLine(position: np.position(), duration: np.duration, playing: np.playing, stamp: np.artHash + np.title)
            .frame(height: 2)
            .padding(.horizontal, 18)
            .padding(.bottom, 2)
            .opacity(np.duration > 0 ? 1 : 0)
            .allowsHitTesting(false)
    }
}

/// 진행선: 바뀔 때(곡·재생 상태·탐색)만 다시 맞추고, 그 사이는 레이어 애니메이션 하나로 끝까지 흘러간다.
struct ProgressLine: NSViewRepresentable {
    var position: Double
    var duration: Double
    var playing: Bool
    var stamp: String
    final class V: NSView {
        let track = CALayer(), fill = CALayer()
        var key = ""
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            track.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            fill.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
            fill.anchorPoint = .zero
            layer?.addSublayer(track); layer?.addSublayer(fill)
        }
        required init?(coder: NSCoder) { fatalError() }
        var state: (Double, Double, Bool) = (0, 0, false)
        override func layout() { super.layout(); apply(force: true) }
        func apply(force: Bool = false) {
            let (pos, dur, playing) = state
            let w = bounds.width, h = bounds.height
            track.frame = bounds; track.cornerRadius = h / 2; fill.cornerRadius = h / 2
            guard dur > 0, w > 0 else { fill.bounds = .zero; return }
            let r = CGFloat(min(max(pos / dur, 0), 1))
            CATransaction.begin(); CATransaction.setDisableActions(true)
            fill.position = .zero
            fill.removeAnimation(forKey: "run")
            fill.bounds = CGRect(x: 0, y: 0, width: w * r, height: h)
            CATransaction.commit()
            guard playing, r < 1 else { return }
            let a = CABasicAnimation(keyPath: "bounds.size.width")
            a.fromValue = w * r; a.toValue = w
            a.duration = dur - pos
            a.timingFunction = CAMediaTimingFunction(name: .linear)
            a.fillMode = .forwards; a.isRemovedOnCompletion = false
            fill.add(a, forKey: "run")
        }
    }
    func makeNSView(context: Context) -> NSView { V() }
    func updateNSView(_ nv: NSView, context: Context) {
        guard let v = nv as? V else { return }
        // 같은 곡·같은 재생 상태면 흐르던 애니메이션을 그대로 둔다(1초 이상 어긋날 때만 다시 맞춘다)
        let key = "\(stamp)|\(playing)|\(Int(duration))"
        let drift = abs(v.state.0 + (playing ? 0 : 0) - position)
        if key == v.key && drift < 1.5 { return }
        v.key = key
        v.state = (position, duration, playing)
        v.apply()
    }
}

/// 흰 원 안 검은 재생 버튼(Spotify 재생 버튼)
struct PlayCircle: View {
    let playing: Bool
    let action: () -> Void
    @State private var hover = false
    @State private var press = false
    var body: some View {
        Image(systemName: playing ? "pause.fill" : "play.fill")
            .font(.system(size: 12, weight: .black))
            .foregroundColor(.black)
            .offset(x: playing ? 0 : 1)
            .frame(width: 30, height: 30)
            .background(Circle().fill(Color.white))
            .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
            .scaleEffect(press ? 0.9 : hover ? 1.08 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hover)
            .animation(.spring(response: 0.2, dampingFraction: 0.6), value: press)
            .contentShape(Circle())
            .alwaysHover { hover = $0 }
            .onTapGesture {
                press = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { press = false }
                action()
            }
            .help(playing ? "일시정지" : "재생")
    }
}

/// 이전·다음 버튼: 평소엔 옅고, 호버하면 하얗게 커진다
struct SpotButton: View {
    let symbol: String
    var size: CGFloat = 12
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: size, weight: .semibold))
            .foregroundColor(.white.opacity(hover ? 1 : 0.72))
            .scaleEffect(hover ? 1.1 : 1)
            .animation(.easeOut(duration: 0.12), value: hover)
            .frame(width: 24, height: 30)
            .contentShape(Rectangle())
            .alwaysHover { hover = $0 }
            .onTapGesture(perform: action)
    }
}

/// 재생 중 막대 3개가 출렁이는 이퀄라이저(Core Animation이라 CPU를 거의 안 쓴다). 멈추면 낮게 가라앉는다.
struct EqualizerBars: NSViewRepresentable {
    var on: Bool
    var color: NSColor
    final class V: NSView {
        var bars: [CALayer] = []
        override func layout() {
            super.layout()
            let w = bounds.width, h = bounds.height, bw = (w - 4) / 3
            for (i, b) in bars.enumerated() {
                b.anchorPoint = CGPoint(x: 0.5, y: 0)
                b.bounds = CGRect(x: 0, y: 0, width: bw, height: h)
                b.position = CGPoint(x: CGFloat(i) * (bw + 2) + bw / 2, y: 0)
                b.cornerRadius = bw / 2
            }
        }
    }
    func makeNSView(context: Context) -> NSView {
        let v = V()
        v.wantsLayer = true
        for _ in 0..<3 {
            let b = CALayer()
            v.layer?.addSublayer(b)
            v.bars.append(b)
        }
        return v
    }
    func updateNSView(_ nv: NSView, context: Context) {
        guard let v = nv as? V else { return }
        // 높이 단계(0~1)를 막대마다 다르게 늘어놓고, 길이도 서로 달라 겹치는 리듬이 반복처럼 안 보인다
        let steps: [[CGFloat]] = [
            [0.35, 0.9, 0.5, 1.0, 0.3, 0.75, 0.45, 0.35],
            [0.8, 0.4, 1.0, 0.55, 0.85, 0.3, 0.95, 0.8],
            [0.5, 1.0, 0.3, 0.7, 0.4, 0.95, 0.6, 0.5],
        ]
        let durations: [Double] = [1.9, 2.3, 1.7]
        for (i, b) in v.bars.enumerated() {
            b.backgroundColor = color.cgColor
            if on {
                // 이미 출렁이고 있으면 그대로 둔다(화면이 갱신될 때마다 다시 걸면 막대가 처음으로 튀어 끊겨 보인다)
                guard b.animation(forKey: "eq") == nil else { continue }
                let a = CAKeyframeAnimation(keyPath: "transform.scale.y")
                a.values = steps[i]
                a.duration = durations[i]
                a.calculationMode = .cubic
                a.repeatCount = .infinity
                b.transform = CATransform3DMakeScale(1, steps[i][0], 1)
                b.add(a, forKey: "eq")
            } else {
                b.removeAnimation(forKey: "eq")
                b.transform = CATransform3DMakeScale(1, 0.3, 1)
            }
        }
    }
}

// MARK: 미디어 카드(트레이의 곡 정보를 누르면)

/// 트레이 곡 정보를 누르면 뜨는 미디어 카드.
/// 배경에 흐린 앨범아트를 깔아 카드가 곡 색을 띠고(설정 mediaCardBackdrop), 진행 막대는 끌어서 옮길 수 있다.
/// 예: 3:10짜리 곡에서 막대 가운데를 누르면 1:35로 이동, 끄는 동안엔 위치 숫자가 따라 바뀌고 손을 뗄 때 한 번만 보낸다.
struct MediaCard: View {
    @ObservedObject var np = NowPlaying.shared
    @ObservedObject var sys = SystemState.shared
    @AppStorage(MusicPrefs.cardBackdrop) var backdrop = true
    @AppStorage(MusicPrefs.cardVolume) var showVolume = true
    var close: () -> Void
    @State private var artHover = false

    // 시작 메뉴와 같은 짜임: 투명 패널 위에 유리 조각을 따로 띄운다(곡 정보 카드 · 동그란 버튼 줄 · 음량 막대).
    // 내용은 아래로 붙고 남는 위쪽은 투명이라 클릭이 뒤로 넘어간다.
    static let size = NSSize(width: 380, height: 330)
    static let sizeNoVolume = NSSize(width: 380, height: 272)

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 14) {
                header
                MediaScrubber(np: np)
            }
            .padding(18)
            .background {
                // 앨범아트를 흐리게 옅게 비춰 카드가 곡 색을 띠게 한다(유리 느낌은 그대로)
                if backdrop, np.art != nil {
                    // .fill 이미지는 정사각형으로 커지므로 투명 판 위 overlay로 얹어 카드 크기에 가둔다
                    Color.clear.overlay(Backdrop(np: np).opacity(Glass.isDark ? 0.55 : 0.4))
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
            }
            .glassCard(24)
            controls
            if showVolume { GlassVolume(st: sys).frame(height: 48) }
        }
        // 조각 사이·위쪽 빈 곳을 누르면 닫는다(시작 메뉴와 같다)
        .background(Color.clear.contentShape(Rectangle()).onTapGesture { close() })
        .onAppear { sys.refresh() }
    }

    var header: some View {
        HStack(alignment: .top, spacing: 16) {
            ZStack {
                if let a = np.art { Image(nsImage: a).resizable().aspectRatio(contentMode: .fill).id(np.artHash).transition(.opacity) }
                else { Ink.chip; Image(systemName: "music.note").font(.system(size: 34)).foregroundStyle(.secondary) }
                if artHover, np.sourceApp != nil {
                    Color.black.opacity(0.35)
                    Image(systemName: "arrow.up.forward.app").font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
                }
            }
            .frame(width: 112, height: 112)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: np.accent.opacity(0.55), radius: 16, y: 6)
            .scaleEffect(np.playing ? 1 : 0.9)
            .animation(.spring(response: 0.45, dampingFraction: 0.7), value: np.playing)
            .animation(.easeInOut(duration: 0.5), value: np.artHash)
            .contentShape(Rectangle())
            .alwaysHover { artHover = $0 }
            .onTapGesture { if let u = np.sourceApp { close(); BarModel.shared.launch(u.path) } }
            .help("재생 중인 앱 열기")

            VStack(alignment: .leading, spacing: 4) {
                if let u = np.sourceApp {
                    HStack(spacing: 5) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 14, height: 14)
                        Text(FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: ""))
                            .font(.system(size: 10.5, weight: .medium))
                        if np.playing {
                            EqualizerBars(on: true, color: NSColor.labelColor).frame(width: 10, height: 9)
                        }
                    }
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Ink.chip))
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text(np.title.isEmpty ? "재생 중인 곡 없음" : np.title)
                    .font(.system(size: 16, weight: .bold)).lineLimit(2)
                Text(np.artist).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                if !np.album.isEmpty {
                    Text(np.album).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            .frame(height: 112, alignment: .leading)
        }
    }

    /// 동그란 유리 버튼 줄. 가운데 재생 버튼만 넓고 채워져 있다(시작 메뉴의 켜진 토글과 같은 말투).
    var controls: some View {
        HStack(spacing: 10) {
            RoundGlassButton(symbol: "gobackward.10", help: "10초 뒤로") { np.seek(to: np.position() - 10) }
            RoundGlassButton(symbol: "backward.fill", help: "이전 곡") { np.send("prev") }
            GlassPlayButton(playing: np.playing) { np.send("toggle") }
            RoundGlassButton(symbol: "forward.fill", help: "다음 곡") { np.send("next") }
            RoundGlassButton(symbol: "goforward.10", help: "10초 앞으로") { np.seek(to: np.position() + 10) }
        }
    }

    var volume: some View {
        HStack(spacing: 10) {
            Image(systemName: sys.muted ? "speaker.slash.fill" : "speaker.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(width: 16).contentShape(Rectangle()).onTapGesture { sys.toggleMute() }.help(sys.muted ? "음소거 해제" : "음소거")
            Slider(value: Binding(get: { sys.muted ? 0 : sys.volume }, set: { sys.setVolume($0) }), in: 0...100)
                .controlSize(.mini).tint(.primary)
            Image(systemName: "speaker.wave.3.fill").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
    }

    /// 흐린 앨범아트 + 아래로 갈수록 어두운 막. 곡마다 한 번만 굽는다.
    struct Backdrop: View {
        @ObservedObject var np: NowPlaying
        static var cache: (String, NSImage)?
        var image: NSImage? {
            if let c = Self.cache, c.0 == np.artHash { return c.1 }
            guard let a = np.art, let cg = a.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let b = ArtFlowLayer.View.bakeBlur(cg) else { return nil }
            let img = NSImage(cgImage: b, size: NSSize(width: b.width, height: b.height))
            Self.cache = (np.artHash, img)
            return img
        }
        var body: some View {
            ZStack {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).scaleEffect(1.3).blur(radius: 18)
                        .id(np.artHash).transition(.opacity)
                }
                // 어두운 모습에서만 아래쪽을 눌러 글자가 읽히게 한다(밝은 유리 위에선 탁해진다)
                if Glass.isDark {
                    LinearGradient(colors: [.black.opacity(0.18), .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                }
            }
            .animation(.easeInOut(duration: 0.8), value: np.artHash)
            .allowsHitTesting(false)
        }
    }
}

/// 미디어 카드 가운데 재생 버튼: 넓은 유리 알약을 진하게 채운다(켜진 토글과 같은 말투). 누르면 살짝 눌린다.
struct GlassPlayButton: View {
    let playing: Bool
    let action: () -> Void
    @State private var hover = false
    @State private var down = false
    var body: some View {
        Image(systemName: playing ? "pause.fill" : "play.fill")
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
            .contentTransition(.symbolEffect(.replace))
            .frame(maxWidth: .infinity).frame(height: 48)
            .background(Capsule().fill(Color.primary.opacity(hover ? 0.92 : 0.82)))
            .glassCard(24)
            .scaleEffect(down ? 0.94 : hover ? 1.03 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hover)
            .animation(.spring(response: 0.2, dampingFraction: 0.6), value: down)
            .contentShape(Capsule())
            .alwaysHover { hover = $0 }
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in down = true }
                .onEnded { _ in down = false; action() })
            .help(playing ? "일시정지" : "재생")
    }
}

/// 흰 원 안의 재생/일시정지(누르면 살짝 눌림)
struct BigPlayButton: View {
    let playing: Bool
    let action: () -> Void
    @State private var hover = false
    @State private var down = false
    var body: some View {
        ZStack {
            Circle().fill(Color.white.opacity(hover ? 1 : 0.92))
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                .offset(x: playing ? 0 : 1.5)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: 50, height: 50)
        .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        .scaleEffect(down ? 0.9 : hover ? 1.05 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hover)
        .animation(.spring(response: 0.2, dampingFraction: 0.6), value: down)
        .contentShape(Circle())
        .alwaysHover { hover = $0 }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in down = true }
            .onEnded { _ in down = false; action() })
        .help(playing ? "일시정지" : "재생")
    }
}

/// 끌어서 옮기는 진행 막대. 올리면 두꺼워지고 손잡이가 나온다.
struct MediaScrubber: View {
    @ObservedObject var np: NowPlaying
    @State private var hover = false
    @State private var drag: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let dur = np.duration
            let pos = drag ?? np.position(at: ctx.date)
            let frac = dur > 0 ? min(max(pos / dur, 0), 1) : 0
            VStack(spacing: 5) {
                GeometryReader { g in
                    let h: CGFloat = hover || drag != nil ? 7 : 4
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.18)).frame(height: h)
                        Capsule().fill(Color.primary.opacity(0.85)).frame(width: max(h, g.size.width * frac), height: h)
                        Circle().fill(Color.white).frame(width: 13, height: 13)
                            .shadow(color: .black.opacity(0.3), radius: 2)
                            .offset(x: g.size.width * frac - 6.5)
                            .opacity(hover || drag != nil ? 1 : 0)
                    }
                    .frame(height: 16)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in if dur > 0 { drag = Double(min(max(v.location.x / g.size.width, 0), 1)) * dur } }
                        .onEnded { _ in if let d = drag { np.seek(to: d) }; drag = nil })
                    .animation(.easeOut(duration: 0.15), value: hover)
                }
                .frame(height: 16)
                .alwaysHover { hover = $0 }
                HStack {
                    Text(timeString(pos))
                    Spacer()
                    Text(dur > 0 ? "-" + timeString(max(dur - pos, 0)) : "")
                }
                .font(.system(size: 10.5, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
            }
            .opacity(dur > 0 ? 1 : 0.4)
            .allowsHitTesting(dur > 0)
        }
    }
}

struct CardButton: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: size))
            .frame(width: size + 22, height: size + 22)
            .glassLens(hover, corner: (size + 22) / 2)
            .contentShape(Circle())
            .alwaysHover { hover = $0 }
            .onTapGesture(perform: action)
    }
}

// MARK: 바 배경 연출

/// 재생 중이면 크게 흐린 앨범아트가 바 배경에 늘어뜨려져 천천히 흐르고, 곡이 바뀌면 앨범아트가 바 전체에 '샤~' 번졌다가 사라진다.
struct MusicAmbience: View {
    @ObservedObject var np = NowPlaying.shared
    @AppStorage(MusicPrefs.wave) var wave = true
    @AppStorage(MusicPrefs.artFade) var artFade = true
    @AppStorage(MusicPrefs.artSpread) var spread = 0.85
    @State private var flash: Double = 0
    @State private var sweep: CGFloat = -0.4
    @State private var flashArt: NSImage?

    var body: some View {
        ZStack {
            if artFade, let a = flashArt {
                // .fill 이미지는 정사각형으로 커져 ZStack을 키운다 → 투명 판 위 overlay로 얹어 바 크기에 가둔다
                Color.clear.overlay(
                    Image(nsImage: a).resizable().aspectRatio(contentMode: .fill).blur(radius: 30)
                )
                .clipped()
                .opacity(flash)
                GeometryReader { g in
                    LinearGradient(colors: [.clear, np.accent.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: g.size.width * 0.35)
                        .offset(x: g.size.width * sweep)
                        .opacity(flash > 0.01 ? 1 : 0)
                }
            }
            // 멈추면 물결을 완전히 걷어낸다: 레이어 쪽 페이드에 더해 뷰 자체도 투명하게(멈춘 물결이 얼어붙어 남지 않게)
            // 곡이 있으면 재생·정지 모두 같은 배치로 보인다. 정지는 어둡게, 재생은 밝게 + 숨쉬기
            ArtFlowLayer(art: np.art, stamp: np.artHash, on: wave && np.hasTrack, spread: spread, playing: np.playing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.6), value: np.playing)
        .onChange(of: np.artHash) { _, h in
            // 앨범아트가 흐르는 중이면 그 레이어가 새 아트로 스르르 바뀌므로 번쩍임은 생략한다
            guard artFade, !(wave && np.hasTrack), !h.isEmpty, let a = np.art else { return }
            flashArt = a
            sweep = -0.4
            withAnimation(.easeOut(duration: 0.5)) { flash = 0.55 }
            withAnimation(.easeInOut(duration: 1.6)) { sweep = 1.1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                withAnimation(.easeIn(duration: 1.4)) { flash = 0 }
            }
        }
    }
}

/// 재생 중 배경: 알약 왼쪽 끝에 앨범아트를 알약 높이로 꽉 채워 놓고, 그 오른쪽 끝자락을 알약 끝까지 가로로 늘여
/// 오른쪽으로 갈수록 점점 더 흐리게(가변 블러, 굽기) 이어 붙인다. 투명해지는 정도는 굽지 않고 그라데이션 마스크로 둬서
/// '알약 폭의 몇 %에서 사라지나'(설정의 번짐 길이)를 바로 바꿀 수 있다.
/// 예: 번짐 85%면 띠가 알약 폭 85% 지점에서 완전히 투명해지고, 40%면 아트 바로 옆에서 짧게 사라진다.
/// 애니메이션: 재생 시작·곡 전환 때 투명 경계가 왼쪽에서 오른쪽으로 스윽 쓸고 지나가며 드러나고(1.1초, 곡 전환은 새 아트로 교차 페이드),
/// 재생 중엔 경계가 ±8%로 7초에 한 번 숨쉬듯 밀려났다 돌아온다(초당 20프레임).
struct ArtFlowLayer: NSViewRepresentable {
    let art: NSImage?
    let stamp: String
    let on: Bool
    var spread: Double = 0.85
    var playing = true

    final class View: NSView {
        private let base = CALayer()        // 흐린 아트를 알약 전체에 옅게
        private let smear = CALayer()       // 아트 끝자락을 늘인 띠(알약 전체 너비)
        private let smearMask = CAGradientLayer()
        private let flow = CALayer()        // 띠 + 몽글몽글 덩어리를 담고 투명도 마스크를 한 번에 씌우는 틀
        private var blobs: [CAGradientLayer] = []   // 아트 대표색으로 칠한 흐릿한 원형 덩어리
        private let art = CALayer()         // 왼쪽 끝 정사각 아트
        private let artFade = CAGradientLayer()
        private let shade = CAGradientLayer()
        private var stamp = ""
        private var image: CGImage?
        private var bakedWidth: CGFloat = 0
        var spread: CGFloat = 0.85 { didSet { if abs(spread - oldValue) > 0.001 { applySpread() } } }
        var on = false { didSet { if on != oldValue { toggle() } } }
        /// 멈추면 같은 모습 그대로 어둡게(55%) 두고 숨쉬기만 멈춘다. 재생하면 밝아지며 다시 숨쉰다.
        var playing = false { didSet { if playing != oldValue { setPlaying() } } }
        static let fps = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        /// 늘일 색 띠: 아트 오른쪽 몇 %를 뽑나
        static let sample: CGFloat = 0.5
        /// 띠가 시작하는 곳(아트 한 변 대비). 아트 위 30% 지점부터 겹쳐 시작해 아트가 띠 속으로 녹아든다.
        static let lead: CGFloat = 0.3

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.opacity = 0
            base.contentsGravity = .resizeAspectFill
            base.opacity = 0.32
            smear.contentsGravity = .resize
            smearMask.startPoint = CGPoint(x: 0, y: 0.5); smearMask.endPoint = CGPoint(x: 1, y: 0.5)
            smearMask.colors = [NSColor.white.cgColor, NSColor.white.withAlphaComponent(0.85).cgColor, NSColor.white.withAlphaComponent(0).cgColor]
            flow.mask = smearMask
            flow.masksToBounds = true
            flow.addSublayer(smear)
            // 몽글몽글: 가운데가 진하고 가장자리로 사라지는 원형 그라데이션 5개. 서로 겹치며 떠다니다 섞인다
            for _ in 0..<5 {
                let b = CAGradientLayer()
                b.type = .radial
                b.startPoint = CGPoint(x: 0.5, y: 0.5); b.endPoint = CGPoint(x: 1, y: 1)
                b.opacity = 0.75
                flow.addSublayer(b)
                blobs.append(b)
            }
            art.contentsGravity = .resizeAspectFill
            art.masksToBounds = true
            artFade.startPoint = CGPoint(x: 0, y: 0.5); artFade.endPoint = CGPoint(x: 1, y: 0.5)
            artFade.colors = [NSColor.white.cgColor, NSColor.white.cgColor, NSColor.white.withAlphaComponent(0).cgColor]
            artFade.locations = [0, 0.4, 1]
            art.mask = artFade
            shade.startPoint = CGPoint(x: 0, y: 0.5); shade.endPoint = CGPoint(x: 1, y: 0.5)
            shadeColors(1)
            shade.locations = [0, 0.35, 1]
            for l in [base, flow, art, shade] { layer?.addSublayer(l) }
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// 띠는 아트 30% 지점부터 시작하므로, '알약 폭의 spread%'를 띠 좌표로 바꾼 마스크 위치
        private func stops(_ sp: CGFloat) -> [NSNumber] {
            let h = bounds.height, w = bounds.width - h * View.lead
            guard w > 1 else { return [0, 0.3, 1] }
            let end = min(1, max(0.05, (bounds.width * sp - h * View.lead) / w))
            return [0, NSNumber(value: Double(end * 0.35)), NSNumber(value: Double(end))]
        }

        override func layout() {
            super.layout()
            let h = bounds.height
            CATransaction.begin(); CATransaction.setDisableActions(true)
            base.frame = bounds.insetBy(dx: -10, dy: -10)
            art.frame = CGRect(x: 0, y: 0, width: h, height: h)
            artFade.frame = art.bounds
            flow.frame = CGRect(x: h * View.lead, y: 0, width: max(0, bounds.width - h * View.lead), height: h)
            smear.frame = flow.bounds
            smearMask.frame = flow.bounds
            for (i, b) in blobs.enumerated() {
                let d = h * [2.2, 1.7, 2.6, 1.5, 2.0][i]
                b.bounds = CGRect(x: 0, y: 0, width: d, height: d)
                b.position = blobHome(i)
            }
            smearMask.locations = stops(spread)
            shade.frame = bounds
            CATransaction.commit()
            if abs(bounds.width - bakedWidth) > 1 { rebake() }
            if on, playing, art.animation(forKey: "breathe") == nil { breathe() }
        }

        private func applySpread() {
            CATransaction.begin(); CATransaction.setAnimationDuration(0.4)
            smearMask.locations = stops(spread)
            CATransaction.commit()
            if on, playing { stopMotion(); breathe() }
        }

        func setArt(_ img: NSImage?, _ s: String) {
            guard s != stamp else { return }
            let changed = !stamp.isEmpty
            stamp = s
            image = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            let animate = changed && on && window != nil
            rebake(crossfade: animate)
            if animate { reveal() }
        }

        private func rebake(crossfade: Bool = false) {
            let scale = window?.backingScaleFactor ?? 2
            bakedWidth = bounds.width
            let h = bounds.height
            guard let cg = image, h > 0, bounds.width > h else { return }
            let sm = View.bakeSmear(cg, width: (bounds.width - h * View.lead) * scale, height: h * scale)
            let bl = View.bakeBlur(cg)
            CATransaction.begin()
            if crossfade { CATransaction.setAnimationDuration(0.9) } else { CATransaction.setDisableActions(true) }
            art.contents = cg
            smear.contents = sm
            base.contents = bl
            let pal = View.palette(cg)
            // 밝은 아트(흰 배경 등) 위에서도 흰 글자가 읽히게: 아트가 밝을수록 그림자막을 진하게(평균 밝기 0.3 → 1.0배, 0.9 → 2.6배)
            shadeColors(1 + max(0, View.luminance(cg) - 0.3) * 2.7)
            for (i, b) in blobs.enumerated() {
                let c = pal[i % pal.count]
                b.colors = [c.withAlphaComponent(0.95).cgColor, c.withAlphaComponent(0.45).cgColor, c.withAlphaComponent(0).cgColor]
                b.locations = [0, 0.4, 1]
            }
            CATransaction.commit()
        }

        /// 투명 경계가 아트 끝에서 오른쪽 목표 지점까지 스윽 쓸고 나간다
        private func reveal() {
            let to = stops(spread)
            let a = CABasicAnimation(keyPath: "locations")
            a.fromValue = [0, 0, 0.02]
            a.toValue = to
            a.duration = 1.1
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            // 숨쉬기 위에 덮어 1.1초 동안만 이긴다(같은 keyPath는 나중에 붙은 애니메이션이 우선). 끝나면 숨쉬기가 끊김 없이 이어진다
            smearMask.add(a, forKey: "reveal")
        }

        /// 재생 중 움직임 세 가지(모두 Core Animation, 초당 30프레임):
        /// 1) 늘어진 색 띠가 위아래로 천천히 흐른다: 띠 이미지의 보이는 범위(contentsRect)를 세로로 옮겨, 아트 속 색 줄무늬가 오르내린다(18초 왕복)
        /// 2) 투명 경계가 ±15% 밀려났다 돌아온다(10초 왕복)
        /// 3) 왼쪽 아트가 1.0↔1.12로 아주 천천히 줌한다(22초 왕복)
        private func breathe() {
            func loop(_ l: CALayer, _ key: String, _ from: Any, _ to: Any, _ period: Double) {
                let a = CABasicAnimation(keyPath: key)
                a.fromValue = from; a.toValue = to
                a.duration = period / 2
                a.autoreverses = true
                a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                a.preferredFrameRateRange = View.fps
                l.add(a, forKey: "breathe")
            }
            loop(smearMask, "locations", stops(max(0.3, spread - 0.15)), stops(min(1, spread + 0.15)), 10)
            loop(smear, "contentsRect", NSValue(rect: NSRect(x: 0, y: 0, width: 1, height: 0.62)),
                 NSValue(rect: NSRect(x: 0, y: 0.38, width: 1, height: 0.62)), 18)
            loop(art, "transform.scale", 1.0, 1.12, 22)
            // 덩어리마다 다른 주기로 띠 안을 크게 돌며(가로 폭의 ±25%, 세로 ±높이) 부풀었다 줄어든다 → 색이 서로 밀고 섞이며 흐른다
            let w = flow.bounds.width, h = flow.bounds.height
            for (i, b) in blobs.enumerated() {
                let home = blobHome(i)
                let rx = w * 0.25, ry = h * 0.9
                let ph = Double(i) * 1.3
                let path = CGMutablePath()
                for k in 0...24 {
                    let t = Double(k) / 24 * 2 * .pi
                    let p = CGPoint(x: home.x + rx * CGFloat(sin(t + ph)), y: home.y + ry * CGFloat(sin(2 * t + ph * 1.7)))
                    k == 0 ? path.move(to: p) : path.addLine(to: p)
                }
                let m = CAKeyframeAnimation(keyPath: "position")
                m.path = path
                m.calculationMode = .cubicPaced
                m.duration = [9.0, 12.0, 7.5, 10.5, 8.5][i]
                m.repeatCount = .infinity
                m.preferredFrameRateRange = View.fps
                b.add(m, forKey: "breathe")
                let z = CABasicAnimation(keyPath: "transform.scale")
                z.fromValue = 0.7; z.toValue = 1.35
                z.duration = [3.1, 4.3, 2.7, 3.7, 4.9][i]
                z.autoreverses = true; z.repeatCount = .infinity
                z.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                z.preferredFrameRateRange = View.fps
                b.add(z, forKey: "breatheScale")
            }
        }

        private func stopMotion() {
            for l in [smearMask, smear, art] { l.removeAnimation(forKey: "breathe") }
            for b in blobs { b.removeAnimation(forKey: "breathe"); b.removeAnimation(forKey: "breatheScale") }
        }

        /// 덩어리 기본 자리: 띠 앞쪽(아트 가까이)에 몰아 둔다. 뒤쪽은 투명해지는 구간이라 거기 둬도 안 보인다
        private func blobHome(_ i: Int) -> CGPoint {
            let w = flow.bounds.width, h = flow.bounds.height
            let xs: [CGFloat] = [0.12, 0.3, 0.48, 0.22, 0.4]
            let ys: [CGFloat] = [0.3, 0.75, 0.4, 0.9, 0.1]
            return CGPoint(x: w * xs[i] * max(0.5, spread), y: h * ys[i])
        }

        private func shadeColors(_ k: CGFloat) {
            shade.colors = [0.18, 0.08, 0.22].map { NSColor.black.withAlphaComponent(min(0.6, $0 * k)).cgColor }
        }

        /// 아트 평균 밝기(0~1)
        static func luminance(_ cg: CGImage) -> CGFloat {
            // 버퍼는 CGContext가 직접 잡게 둔다(&배열을 넘기면 init이 끝나는 순간 포인터가 무효가 되어 draw가 엉뚱한 메모리에 쓴다)
            guard let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return 0.5 }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            guard let raw = ctx.data else { return 0.5 }
            let px = raw.bindMemory(to: UInt8.self, capacity: 256)
            var sum: CGFloat = 0
            for i in 0..<64 { sum += 0.2126 * CGFloat(px[i * 4]) + 0.7152 * CGFloat(px[i * 4 + 1]) + 0.0722 * CGFloat(px[i * 4 + 2]) }
            return sum / 64 / 255
        }

        /// 아트 대표색 4개: 24×24로 줄여 색상 12칸 중 선명도가 많이 쌓인 순서로 고르고, 모자라면 밝은 회색·첫 색의 밝은 변형으로 채운다
        static func palette(_ cg: CGImage) -> [NSColor] {
            let n = 24
            guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = ctx.data
            else { return [.white] }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
            let px = data.bindMemory(to: UInt8.self, capacity: n * n * 4)
            var w = [CGFloat](repeating: 0, count: 12)
            var acc = [(h: CGFloat, s: CGFloat, v: CGFloat)](repeating: (0, 0, 0), count: 12)
            var light: (CGFloat, CGFloat) = (0, 0)   // 무채색 밝기 합, 개수
            for i in 0..<(n * n) {
                let c = NSColor(srgbRed: CGFloat(px[i * 4]) / 255, green: CGFloat(px[i * 4 + 1]) / 255, blue: CGFloat(px[i * 4 + 2]) / 255, alpha: 1)
                let (h, s, v) = (c.hueComponent, c.saturationComponent, c.brightnessComponent)
                if s < 0.2 { light.0 += v; light.1 += 1; continue }
                guard v > 0.2 else { continue }
                let k = Int(h * 12) % 12, ww = s * v
                w[k] += ww; acc[k].h += h * ww; acc[k].s += s * ww; acc[k].v += v * ww
            }
            var out: [NSColor] = w.indices.filter { w[$0] > CGFloat(n * n) * 0.01 }.sorted { w[$0] > w[$1] }.prefix(4).map { k in
                NSColor(hue: acc[k].h / w[k], saturation: min(1, max(0.5, acc[k].s / w[k] * 1.2)), brightness: max(0.75, acc[k].v / w[k]), alpha: 1)
            }
            // 회색도 sRGB로 만든다: NSColor(white:)는 회색 색공간이라 hueComponent를 읽으면 예외가 나고,
            // 그 예외가 SwiftUI 갱신 도중에 나면 바 전체가 이전 화면에 멈춘다(선명한 색 없는 아트에서 실제로 났다)
            if light.1 > 0 { let g = min(0.95, max(0.6, light.0 / light.1 + 0.25)); out.append(NSColor(srgbRed: g, green: g, blue: g, alpha: 1)) }
            if out.isEmpty { out = [NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)] }
            while out.count < 4 {
                let f = out[0]
                out.append(NSColor(hue: f.hueComponent, saturation: f.saturationComponent * 0.6, brightness: min(1, f.brightnessComponent + 0.15), alpha: 1))
            }
            return out
        }

        /// 아트 오른쪽 절반(sample)을 가로로 늘이고, 오른쪽으로 갈수록 블러를 키운다(0→22px). 투명도는 마스크가 맡는다.
        /// 22%만 뽑으면 아트 가장자리 한 줄 색만 늘어나 단조로웠다. 절반을 뽑으면 아트 안쪽 색 구성이 그대로 길게 이어진다.
        static func bakeSmear(_ cg: CGImage, width: CGFloat, height: CGFloat) -> CGImage? {
            let src = CIImage(cgImage: cg)
            let e = src.extent
            let k = View.sample
            let strip = src.cropped(to: CGRect(x: e.maxX - e.width * k, y: e.minY, width: e.width * k, height: e.height))
                .transformed(by: CGAffineTransform(translationX: -(e.maxX - e.width * k), y: -e.minY))
            let stretched = strip.transformed(by: CGAffineTransform(scaleX: width / (e.width * k), y: height / e.height))
            let out = CGRect(x: 0, y: 0, width: width, height: height)
            let ramp = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: width * 0.5, y: 0),
                "inputColor0": CIColor.black, "inputColor1": CIColor.white])!.outputImage!.cropped(to: out)
            let blurred = stretched.clampedToExtent()
                .applyingFilter("CIMaskedVariableBlur", parameters: ["inputMask": ramp, kCIInputRadiusKey: 22 * (height / 56)])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.35, kCIInputBrightnessKey: 0.03])
                .cropped(to: out)
            return CIContext().createCGImage(blurred, from: out)
        }

        /// 64px로 줄여 크게 흐린 바탕용 사본
        static func bakeBlur(_ cg: CGImage) -> CGImage? {
            let ci = CIImage(cgImage: cg)
            let sc = 64 / max(ci.extent.width, 1)
            let small = ci.transformed(by: CGAffineTransform(scaleX: sc, y: sc))
            let ext = small.extent
            let out = small.clampedToExtent().applyingGaussianBlur(sigma: 8)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.6])
                .cropped(to: ext)
            return CIContext().createCGImage(out, from: ext)
        }

        private var targetOpacity: Float { on ? (playing ? 1 : 0.55) : 0 }

        private func setPlaying() {
            guard on, let layer else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = targetOpacity
            fade.duration = 0.6
            layer.opacity = targetOpacity
            layer.add(fade, forKey: "fade")
            if playing { stopMotion(); breathe() } else { stopMotion() }
        }

        private func toggle() {
            guard let layer else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = targetOpacity
            fade.duration = on ? 0.4 : 0.8
            layer.opacity = targetOpacity
            layer.add(fade, forKey: "fade")
            if on {
                reveal()
            } else {
                // 다 사라지면 숨쉬기를 떼어 합성 비용을 0으로
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in
                    guard let self, !self.on else { return }
                    self.stopMotion(); self.smearMask.removeAllAnimations()
                }
            }
        }
    }

    func makeNSView(context: Context) -> View { let v = View(); v.spread = spread; v.playing = playing; v.setArt(art, stamp); v.on = on; return v }
    func updateNSView(_ v: View, context: Context) { v.spread = spread; v.playing = playing; v.setArt(art, stamp); v.on = on }
}

/// 물결: Core Animation 레이어 세 겹. 경로는 한 번만 만들고 가로 이동·높이 숨쉬기를 GPU 애니메이션으로 돌린다
/// (SwiftUI Canvas로 매 프레임 다시 그리면 바 두 장에서 CPU 10~18%였다).
struct WaveLayer: NSViewRepresentable {
    let color: NSColor
    let on: Bool

    final class View: NSView {
        private var shapes: [CAShapeLayer] = []
        private let specs: [(amp: CGFloat, wave: CGFloat, speed: CGFloat, alpha: CGFloat, lift: CGFloat, breathe: Double)] = [
            (7, 90, 0.9, 0.42, 12, 4.5), (5, 130, 1.4, 0.30, 16, 3.7), (3.5, 170, 2.1, 0.22, 20, 5.3)]
        var color: NSColor = .systemBlue { didSet { recolor() } }
        var on = false { didSet { if on != oldValue { toggle() } } }
        private var builtWidth: CGFloat = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.opacity = 0
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            if abs(bounds.width - builtWidth) > 1 { build() }
        }

        private func build() {
            builtWidth = bounds.width
            shapes.forEach { $0.removeFromSuperlayer() }
            shapes = specs.map { sp in
                let period = 2 * .pi * sp.wave
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 0, y: 0))
                var x: CGFloat = 0
                while x <= bounds.width + period + 10 {
                    path.addLine(to: CGPoint(x: x, y: sp.lift + sp.amp * sin(x / sp.wave)))
                    x += 10
                }
                path.addLine(to: CGPoint(x: x, y: 0))
                path.closeSubpath()
                let l = CAShapeLayer()
                l.path = path
                l.anchorPoint = .zero
                l.frame = CGRect(x: 0, y: 0, width: bounds.width + period + 10, height: sp.lift + sp.amp)
                l.fillColor = color.withAlphaComponent(sp.alpha).cgColor
                layer?.addSublayer(l)
                let move = CABasicAnimation(keyPath: "position.x")
                move.fromValue = 0; move.toValue = -period
                move.duration = 2 * .pi / Double(sp.speed)
                move.repeatCount = .infinity
                l.add(move, forKey: "move")
                let br = CABasicAnimation(keyPath: "transform.scale.y")
                br.fromValue = 0.55; br.toValue = 1.0
                br.duration = sp.breathe; br.autoreverses = true; br.repeatCount = .infinity
                br.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                l.add(br, forKey: "breathe")
                return l
            }
            // 꺼져 있으면 애니메이션을 멈춰 GPU도 쉬게 한다
            layer?.speed = on ? 1 : 0
        }

        private func recolor() {
            CATransaction.begin(); CATransaction.setAnimationDuration(1.2)
            for (l, sp) in zip(shapes, specs) { l.fillColor = color.withAlphaComponent(sp.alpha).cgColor }
            CATransaction.commit()
        }

        private func toggle() {
            guard let layer else { return }
            if on {
                // 멈춘 시점에서 이어서 재생
                let paused = layer.timeOffset
                layer.speed = 1; layer.timeOffset = 0; layer.beginTime = 0
                layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - paused
            }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = on ? 1 : 0
            fade.duration = 0.6
            layer.opacity = on ? 1 : 0
            layer.add(fade, forKey: "fade")
            if !on {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                    guard let self, !self.on, let l = self.layer else { return }
                    l.timeOffset = l.convertTime(CACurrentMediaTime(), from: nil); l.speed = 0
                }
            }
        }
    }

    func makeNSView(context: Context) -> View { let v = View(); v.color = color; v.on = on; return v }
    func updateNSView(_ v: View, context: Context) { v.color = color; v.on = on }
}

/// SwiftUI가 직접 그리는 Canvas는 호스팅 뷰 자체 레이어에 그려져, 형제인 블러 NSView 밑에 깔린다.
/// 그래서 연출을 별도 NSHostingView로 감싸 블러 위 서브뷰로 올린다. 클릭은 통과.
struct AmbienceLayer: NSViewRepresentable {
    /// 알약 바에서는 연출을 알약 모양으로 자른다
    var corner: CGFloat = 0
    final class PassThrough: NSHostingView<MusicAmbience> {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> NSView {
        let v = PassThrough(rootView: MusicAmbience())
        if corner > 0 {
            v.wantsLayer = true
            v.layer?.cornerRadius = corner
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true
        }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

// MARK: 위젯 4: 지금 재생(재생 중인 앱의 오버레이에 곡 카드와 조작)

final class MusicWidget: AppWidget {
    let id = "music"
    let name = "지금 재생"
    let summary = "음악을 트는 앱(YouTube Music 웹앱, Spotify, 음악 등)을 알아내 그 아이콘에 ♪ 배지를 달고, 호버하면 곡 정보와 재생 조작을 보여 줍니다."
    let symbol = "music.note"

    func start() { NowPlaying.shared.start() }
    func stop() {}

    func badge(for item: AppItem) -> WidgetBadge? {
        let np = NowPlaying.shared
        guard np.playing, np.owns(item) else { return nil }
        return WidgetBadge(text: "♪", color: np.accent, help: "\(np.title) — \(np.artist)")
    }

    func section(for item: AppItem) -> WidgetSection? {
        guard NowPlaying.shared.owns(item) else { return nil }
        return WidgetSection(id: id, height: { _ in 64 }, view: AnyView(MusicSectionView()))
    }

    func actions(for item: AppItem) -> [AppAction] {
        guard NowPlaying.shared.owns(item) else { return [] }
        let np = NowPlaying.shared
        return [
            AppAction(id: "music:toggle", title: np.playing ? "일시정지" : "재생", symbol: np.playing ? "pause.fill" : "play.fill",
                      origin: "지금 재생") { np.send("toggle") },
            AppAction(id: "music:next", title: "다음 곡", symbol: "forward.fill", origin: "지금 재생") { np.send("next") },
        ]
    }
}

struct MusicSectionView: View {
    @ObservedObject var np = NowPlaying.shared
    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let a = np.art { Image(nsImage: a).resizable().aspectRatio(contentMode: .fill) }
                else { Image(systemName: "music.note").foregroundStyle(.secondary) }
            }
            .frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(np.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text([np.artist, np.album].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 11))
                    .foregroundStyle(.secondary).lineLimit(1)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let pos = np.position(at: ctx.date)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.12))
                            Capsule().fill(np.accent).frame(width: np.duration > 0 ? g.size.width * pos / np.duration : 0)
                        }
                    }.frame(height: 3)
                }
            }
            CardButton(symbol: "backward.fill", size: 12) { np.send("prev") }
            CardButton(symbol: np.playing ? "pause.fill" : "play.fill", size: 16) { np.send("toggle") }
            CardButton(symbol: "forward.fill", size: 12) { np.send("next") }
        }
        .padding(.horizontal, 4)
    }
}

