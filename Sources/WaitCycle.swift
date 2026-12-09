import AppKit
import ApplicationServices
import SwiftUI

// MARK: - 대기 세션 순회
// ⌥Esc를 누를 때마다 입력을 기다리는 AI 세션(Claude·Codex·agy)을 하나씩 연다. 다 돌면 처음 보던 창으로 돌아온다.
// ⌥⇧Esc는 언제든 처음 창으로 바로 돌아간다.
// 예: VS Code에서 일하다 ⌥Esc → 세션 A, ⌥Esc → 세션 B, ⌥Esc → "다 봤습니다" 표시와 함께 VS Code의 그 창으로.
// 순회 중에 답을 보내 '작업 중'이 된 세션은 목록에서 빠지고, 새로 대기에 들어온 세션은 다음 차례에 끼어든다.
// 한 번 연 세션(순회든 바 목록 클릭이든)은 새 답이 올 때까지 순회에 다시 나오지 않는다.
// 예: A를 열어 보기만 하고 답을 안 보냈다 → 다음 순회에서 A는 건너뛴다. A에 답을 보내고 그 답이 끝나면 → 다시 나온다.

enum WaitCyclePrefs {
    static let enabled = "waitCycleEnabled"
    static let includeScanned = "waitCycleIncludeScanned"
    /// 연 세션 id → 그때의 기록 시각(updated). 기록 시각이 바뀌면(새 답) 다시 대기로 본다. 껐다 켜도 남는다.
    static let seen = "waitCycleSeen"
}

final class WaitCycle {
    static let shared = WaitCycle()

    /// 처음 누른 순간의 앞 창. 앱만 기억하고 창을 못 읽으면 앱만 앞으로 가져온다.
    private var originApp: NSRunningApplication?
    private var originWindow: AXUIElement?
    private var visited: Set<String> = []
    private var lastPress = Date.distantPast
    /// 마지막으로 세션을 연 앱. 링크를 늦게 처리하며 스스로 앞으로 나오는 경우가 있어 돌아간 뒤 잠깐 지켜본다.
    private var lastOpened = ""
    /// 마지막으로 누른 지 이만큼 지나면 새 순회로 본다(원래 창도 그때 다시 기억한다)
    static let idleReset: TimeInterval = 600

    var enabled: Bool { UserDefaults.standard.object(forKey: WaitCyclePrefs.enabled) as? Bool ?? true }
    var inCycle: Bool { originApp != nil && Date().timeIntervalSince(lastPress) < Self.idleReset }

    private var sessions: SessionsWidget? {
        WidgetHost.shared.widgets.first { $0.id == "sessions" } as? SessionsWidget
    }

    /// 지금 대기 중인 세션. 최근에 끝난 것부터(방금 답을 마친 세션이 가장 궁금하다).
    /// Claude·Codex는 훅으로 들어온 세션만 돈다. 스캔으로만 잡힌 것은 예약 작업([매일] …)이 대부분이라 순회를 길게 만든다.
    /// agy는 훅이 없어 스캔으로만 잡히므로 그대로 둔다.
    func waiting() -> [ChatSession] {
        let scanned = UserDefaults.standard.bool(forKey: WaitCyclePrefs.includeScanned)
        let seen = seenMap
        return (sessions?.sessions ?? [])
            .filter { $0.state == "waiting" && (scanned || !$0.scanned || $0.tool == "agy") }
            .filter { s in seen[s.id].map { s.updated > $0 } ?? true }
            .sorted { $0.updated > $1.updated }
    }

    private var seenMap: [String: Double] {
        UserDefaults.standard.dictionary(forKey: WaitCyclePrefs.seen) as? [String: Double] ?? [:]
    }

    /// 세션을 열었다고 적는다. 지금 대기 중인 세션만 적는다(작업 중인 세션은 어차피 순회에 안 나온다).
    /// 6시간 넘은 기록은 바에서도 안 보이므로 지운다.
    func markSeen(_ s: ChatSession) {
        guard s.state == "waiting" else { return }
        let cutoff = Date().timeIntervalSince1970 - SessionsWidget.reach
        var m = seenMap.filter { $0.value > cutoff }
        m[s.id] = s.updated
        UserDefaults.standard.set(m, forKey: WaitCyclePrefs.seen)
        SessionWatch.shared.touched()
    }


    /// 본 표시를 모두 지운다(aguactl waiting unseen).
    func clearSeen() { UserDefaults.standard.removeObject(forKey: WaitCyclePrefs.seen); SessionWatch.shared.touched() }

    /// 아직 안 본 세션인가(본 뒤 새 답이 왔으면 다시 안 본 것)
    func isUnseen(_ s: ChatSession) -> Bool { seenMap[s.id].map { s.updated > $0 } ?? true }
    var seenCount: Int { seenMap.count }
    /// 세션을 '봤다'고 적힌 시점의 세션 updated 값(없으면 nil)
    func seenAt(_ id: String) -> Double? { seenMap[id] }
    /// 지금 알고 있는 모든 세션(작업 중·대기·스캔 포함)
    var allSessions: [ChatSession] { sessions?.sessions ?? [] }

    /// 다음 대기 세션을 연다. 남은 게 없으면 원래 창으로 돌아간다. 돌려주는 값은 aguactl 응답용.
    @discardableResult
    func next() -> [String: Any] {
        if !inCycle { begin() }
        lastPress = Date()
        // 이번 순회에서 연 세션은 본 표시로 빠지므로, 남은 것 + 이미 연 것으로 차례를 센다.
        let all = waiting()
        guard let s = all.first(where: { !visited.contains($0.id) }) else {
            let had = !visited.isEmpty
            back(message: had ? "대기 세션을 다 봤습니다" : "기다리는 세션이 없습니다")
            return ["action": "back", "waiting": all.count]
        }
        visited.insert(s.id)
        let app = Self.appPath(for: s)
        lastOpened = app
        SessionsWidget.open(s, appPath: app)
        let left = all.filter { !visited.contains($0.id) }.count
        let tail = left > 0 ? "남은 대기 \(left)" : "⌥Esc 한 번 더 → 원래 창"
        WaitCycleHUD.shared.show(title: s.headline, detail: [s.project, tail].filter { !$0.isEmpty }.joined(separator: " · "),
                                 step: "\(visited.count)/\(visited.count + left)")
        return ["action": "open", "id": s.id, "tool": s.tool, "title": s.headline, "app": app, "left": left]
    }

    /// 순회를 끝내고 처음 창으로 돌아간다.
    @discardableResult
    func back(message: String = "원래 창으로 돌아왔습니다") -> [String: Any] {
        defer { reset() }
        guard let app = originApp, !app.isTerminated else {
            WaitCycleHUD.shared.show(title: message, detail: nil, step: nil)
            return ["action": "back", "origin": NSNull()]
        }
        refocus(app, window: originWindow)
        // Claude는 resume 링크를 처리한 뒤 1~2초 늦게 자기를 다시 앞으로 가져온다(실측). 그 사이 앞을 빼앗기면 한 번 더 돌려놓는다.
        let opened = lastOpened, w = originWindow
        for t in [0.5, 1.0, 1.6, 2.3] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                guard let self, !self.inCycle, !opened.isEmpty,
                      NSWorkspace.shared.frontmostApplication?.bundleURL?.path == opened else { return }
                self.refocus(app, window: w)
            }
        }
        WaitCycleHUD.shared.show(title: message, detail: app.localizedName, step: nil)
        return ["action": "back", "origin": app.localizedName ?? ""]
    }

    private func refocus(_ app: NSRunningApplication, window: AXUIElement?) {
        if let w = window {
            var wid = CGWindowID(0)
            _ = _AXUIElementGetWindow(w, &wid)
            let minimized: Bool = BarModel.attr(w, kAXMinimizedAttribute) ?? false
            let title: String = BarModel.attr(w, kAXTitleAttribute) ?? ""
            BarModel.shared.focus(WindowRef(id: "\(wid)", windowID: wid, title: title, minimized: minimized, element: w), app: app)
        } else {
            if app.isHidden { app.unhide() }
            app.activate(options: [])
        }
    }

    func reset() {
        originApp = nil
        originWindow = nil
        visited = []
    }

    private func begin() {
        reset()
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return }
        originApp = app
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        originWindow = BarModel.element(ax, kAXFocusedWindowAttribute)
    }

    /// 세션을 열 앱. 기록에 소유 앱이 있으면 그 앱, 없으면 바에서 그 세션을 품는 아이콘, 그래도 없으면 도구 기본 앱.
    static func appPath(for s: ChatSession) -> String {
        if !s.app.isEmpty { return s.app }
        if let w = WidgetHost.shared.widgets.first(where: { $0.id == "sessions" }) as? SessionsWidget,
           let item = BarModel.shared.appItems.first(where: { !w.list(for: $0).filter { $0.id == s.id }.isEmpty }) {
            return item.path
        }
        let bundle: String? = s.tool == "claude" ? "com.anthropic.claudefordesktop" : s.tool == "codex" ? "com.openai.codex" : nil
        if let bundle, let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) { return u.path }
        return ""
    }

    /// 키 탭에서 부른다. true면 키 입력을 삼킨다. ⌥Esc = 다음, ⌥⇧Esc = 원래 창으로.
    func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        guard enabled, type == .keyDown, e.getIntegerValueField(.keyboardEventKeycode) == 53 else { return false }
        let f = e.flags
        guard f.contains(.maskAlternate), !f.contains(.maskCommand), !f.contains(.maskControl) else { return false }
        if e.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
        DispatchQueue.main.async {
            if f.contains(.maskShift) {
                if self.inCycle { self.back() } else { WaitCycleHUD.shared.show(title: "돌아갈 창이 없습니다", detail: "⌥Esc로 순회를 시작하세요", step: nil) }
            } else { self.next() }
        }
        return true
    }
}

// MARK: - 순회 안내 표시
// 화면 위쪽 가운데에 1.8초 떴다 사라지는 작은 글래스 알약. 클릭을 받지 않고 포커스도 뺏지 않는다.

final class WaitCycleHUDModel: ObservableObject {
    @Published var title = ""
    @Published var detail: String?
    @Published var step: String?
    @Published var symbol: String?
    @Published var tint: Color?
}

struct WaitCycleHUDView: View {
    @ObservedObject var m: WaitCycleHUDModel
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: m.symbol ?? (m.step == nil ? "arrow.uturn.backward.circle.fill" : "bubble.left.and.text.bubble.right.fill"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(m.tint ?? Color(red: 0.30, green: 0.62, blue: 1.0))
            VStack(alignment: .leading, spacing: 1) {
                Text(m.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if let d = m.detail, !d.isEmpty {
                    Text(d).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let s = m.step {
                Text(s).font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Ink.chip))
            }
        }
        .padding(.horizontal, 14)
        .frame(width: WaitCycleHUD.size.width, height: WaitCycleHUD.size.height)
    }
}

final class WaitCycleHUD {
    static let shared = WaitCycleHUD()
    static let size = NSSize(width: 380, height: 50)
    private let model = WaitCycleHUDModel()
    private var panel: GlassPanel?
    private var hideWork: DispatchWorkItem?

    func show(title: String, detail: String?, step: String?, symbol: String? = nil, tint: Color? = nil) {
        model.title = title; model.detail = detail; model.step = step; model.symbol = symbol; model.tint = tint
        let p = panel ?? {
            let p = GlassPanel(WaitCycleHUDView(m: model), size: Self.size, corner: 25)
            p.ignoresMouseEvents = true
            panel = p
            return p
        }()
        // 마우스가 있는 화면(지금 보고 있는 곳). NSScreen.main은 Agua의 키 창 기준이라 엉뚱한 모니터에 뜰 수 있다.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let v = screen.visibleFrame
        let rect = NSRect(x: v.midX - Self.size.width / 2, y: v.maxY - Self.size.height - 18,
                          width: Self.size.width, height: Self.size.height)
        if !p.isVisible {
            p.setFrame(Glass.windowFrame(for: rect), display: true)
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { c in c.duration = 0.14; p.animator().alphaValue = 1 }
        } else {
            p.setFrame(Glass.windowFrame(for: rect), display: true)
            p.alphaValue = 1
        }
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak p] in
            guard let p else { return }
            NSAnimationContext.runAnimationGroup({ c in c.duration = 0.25; p.animator().alphaValue = 0 }) { p.orderOut(nil) }
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: w)
    }
}
