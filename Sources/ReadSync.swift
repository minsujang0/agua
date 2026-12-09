import AppKit

/// Agua 밖에서 읽은 것을 Agua에도 읽음으로 맞춘다(역연동).
///
/// 알림 DB만으로는 안 된다. 알림 센터에서 지운 알림은 DB 행이 지워져 Agua에서도 이미 사라지지만,
/// Slack처럼 앱 안에서 읽어도 알림을 거둬 가지 않는 앱이 많다(Slack 행이 100개씩 쌓여 있었다).
/// 그래서 '지금 무엇을 보고 있는지'를 직접 본다. 2초마다:
///
/// 1. 원래 앱에서 그 대화를 봄: 앞 앱이 알림을 보낸 앱이고, 그 앱의 앞 창 제목에 채널 이름이 들어 있는 채로
///    2초 넘게 머물면 그 채널의 그 시각 이전 알림을 읽음으로.
///    예: Slack 창 제목 "product-main(채널) - Acme Inc. - Slack" → #product-main 알림 읽음.
///        Linear 창 제목 "AAI-791 [Calibration] …" → 제목에 AAI-791이 있는 Linear 알림 읽음.
/// 2. Claude 앱에서 세션을 봄: Claude·Parallelly 복제 앱이 앞에 있으면 접근성 트리에서 열린 세션 제목을 읽어
///    (사이드바 상태 제목 다음의 첫 제목 요소, 약 0.1초) 그 세션을 '봤다'로 적고 그 세션의 알림도 읽음으로.
/// 3. 에이전트 알림 ↔ 세션: 알림이 가리키는 세션(claude://resume?session=<id>, 또는 같은 제목)을
///    알림 뒤에 봤거나 다시 작업을 시작했으면(내가 답했다는 뜻) 알림을 읽음으로.
final class ReadSync {
    static let shared = ReadSync()
    private var timer: Timer?
    private var lastKey = ""
    private var since = Date()
    private var handledKey = ""
    private let axQueue = DispatchQueue(label: "agua.readsync", qos: .utility)
    private var axBusy = false
    /// 마지막으로 무엇을 왜 읽음 처리했는지(aguactl 검증용)
    private(set) var log: [String] = []

    static let claudeBundles: Set<String> = ["com.anthropic.claudefordesktop"]
    static func isClaudeApp(_ b: String) -> Bool { claudeBundles.contains(b) || Parallelly.isClone(b) }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func note(_ s: String) {
        log.append("\(Date().formatted(date: .omitted, time: .standard)) \(s)")
        if log.count > 30 { log.removeFirst(log.count - 30) }
    }

    func tick() {
        let nc = NotifCenter.shared
        syncAgentNotifs(nc)
        guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { lastKey = ""; return }
        let title = Self.focusedTitle(app) ?? ""
        let key = "\(app.processIdentifier)|\(title)"
        if key != lastKey { lastKey = key; since = Date(); return }   // 머무르기 시작
        guard Date().timeIntervalSince(since) >= 1.9, key != handledKey else { return }
        handledKey = key
        if Self.isClaudeApp(bundle) { viewedClaudeSession(app) } else { viewedWindow(bundle: bundle, appURL: app.bundleURL, title: title) }
    }

    // MARK: 1. 원래 앱에서 봄

    private func viewedWindow(bundle: String, appURL: URL?, title: String) {
        let nc = NotifCenter.shared
        let t = title.lowercased()
        guard t.count >= 2 else { return }
        let appName = NotifCenter.appName(bundle).lowercased()
        let cutoff = since
        var ids = Set<Int64>()
        var hit: [NotifChannel] = []
        for ch in NotifChannel.group(nc.unread.filter { $0.bundle == bundle || $0.routeApp == appURL }) {
            let toks = Self.tokens(ch).filter { $0.count >= 2 && $0 != appName }
            guard toks.contains(where: { t.contains($0) }) else { continue }
            let got = ch.items.filter { $0.date <= cutoff }.map(\.id)
            if !got.isEmpty { ids.formUnion(got); hit.append(ch) }
        }
        guard !ids.isEmpty else { return }
        for ch in hit { NotifPrior.shared.record(.expand, channel: ch.key, bundle: ch.bundle) }
        nc.markRead(ids: ids)
        note("앱에서 봄 \(NotifCenter.appName(bundle)) '\(title.prefix(40))' → \(hit.map(\.name).joined(separator: ", ")) \(ids.count)건")
    }

    /// 채널을 창 제목에서 알아볼 단서들(소문자)
    static func tokens(_ ch: NotifChannel) -> [String] {
        var out: [String] = []
        let name = ch.name.hasPrefix("#") ? String(ch.name.dropFirst()) : ch.name
        out.append(name.lowercased())
        // Linear·Jira 같은 이슈 키(AAI-791)
        for n in ch.items.prefix(5) {
            for s in [n.title, n.subtitle] {
                if let r = s.range(of: #"\b[A-Z][A-Z0-9]{1,9}-\d+\b"#, options: .regularExpression) { out.append(s[r].lowercased()) }
            }
        }
        return Array(Set(out))
    }

    static func focusedTitle(_ app: NSRunningApplication) -> String? {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.2)
        var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &w) == .success, let w else { return nil }
        var t: CFTypeRef?
        AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &t)
        return t as? String
    }

    // MARK: 2. Claude 앱에서 세션을 봄

    private func viewedClaudeSession(_ app: NSRunningApplication) {
        guard !axBusy else { return }
        axBusy = true
        let pid = app.processIdentifier, appPath = app.bundleURL?.path ?? ""
        axQueue.async {
            let title = Self.openSessionTitle(pid: pid)
            DispatchQueue.main.async {
                self.axBusy = false
                guard let title, !title.isEmpty else { return }
                // 같은 앱(경로)에서 돈 세션 중 제목이 같은 것
                let match = WaitCycle.shared.allSessions.first { $0.title == title && ($0.app.isEmpty || $0.app == appPath) }
                    ?? WaitCycle.shared.allSessions.first { $0.title == title }
                guard let s = match else { return }
                if WaitCycle.shared.isUnseen(s), s.state == "waiting" {
                    WaitCycle.shared.markSeen(s)
                    self.note("Claude에서 봄 '\(title.prefix(40))' → 세션 봄 처리")
                }
                self.syncAgentNotifs(NotifCenter.shared)
            }
        }
    }

    /// 열린 세션 제목: 사이드바의 상태 묶음 제목(유휴·작업 중 …) 다음에 깊게 나오는 첫 제목 요소.
    /// 화면 언어·앱 구조가 바뀌면 nil이 되어 아무 일도 안 한다.
    static func openSessionTitle(pid: pid_t) -> String? {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        func attr(_ e: AXUIElement, _ k: String) -> AnyObject? {
            var v: AnyObject?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
        }
        let groups: Set<String> = ["유휴", "작업 중", "검토 준비 완료", "입력 필요", "대기", "Idle", "Working", "Needs input", "Ready for review"]
        var afterSidebar = false, found: String?, visited = 0
        let deadline = Date().addingTimeInterval(0.6)
        func walk(_ e: AXUIElement, _ d: Int) {
            if found != nil || d > 34 || visited > 4000 || Date() > deadline { return }
            visited += 1
            if (attr(e, kAXRoleAttribute) as? String) == "AXHeading" {
                let t = (attr(e, kAXTitleAttribute) as? String) ?? (attr(e, kAXDescriptionAttribute) as? String) ?? ""
                if groups.contains(t) { afterSidebar = true }
                else if afterSidebar, d >= 24, !t.isEmpty { found = t; return }
            }
            for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(c, d + 1) }
        }
        guard let w = attr(ax, kAXFocusedWindowAttribute) else { return nil }
        walk(w as! AXUIElement, 0)
        return found
    }

    // MARK: 3. 에이전트 알림 ↔ 세션

    /// 알림이 가리키는 에이전트 세션
    static func session(for n: AppNotif) -> ChatSession? {
        let all = WaitCycle.shared.allSessions
        if let r = n.route, r.scheme == "claude",
           let sid = URLComponents(url: r, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "session" })?.value,
           let s = all.first(where: { $0.id == sid }) { return s }
        if claudeBundles.contains(n.bundle) || (!Parallelly.bundle.isEmpty && n.bundle == Parallelly.bundle) {
            return all.first { !$0.title.isEmpty && $0.title == n.title }
        }
        return nil
    }

    private func syncAgentNotifs(_ nc: NotifCenter) {
        var ids = Set<Int64>()
        for n in nc.unread where (!Parallelly.bundle.isEmpty && n.bundle == Parallelly.bundle) || Self.claudeBundles.contains(n.bundle) {
            guard let s = Self.session(for: n) else { continue }
            let at = n.date.timeIntervalSince1970
            // 알림 뒤에 그 세션을 봤다(봤을 때의 updated가 알림 시각 이후) 또는 다시 작업 중(내가 답했다)
            let seen = (WaitCycle.shared.seenAt(s.id) ?? 0) >= at - 30
            let resumed = s.state == "working" && s.updated > at + 5
            if seen || resumed { ids.insert(n.id) }
        }
        if !ids.isEmpty {
            nc.markRead(ids: ids)
            note("에이전트 세션 봄·재개 → 알림 \(ids.count)건 읽음")
        }
    }
}
