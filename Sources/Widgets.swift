import AppKit
import SwiftUI
import Combine
import ApplicationServices

// MARK: - 위젯 프레임워크
// 위젯 = 바의 앱 아이콘 하나에 붙는 플러그인. 세 가지를 낼 수 있다(모두 선택).
//   badge   : 아이콘 왼쪽 위 숫자
//   section : 호버 오버레이 위쪽에 들어가는 자기만의 화면
//   actions : 그 앱에 날릴 수 있는 '인텐트' 목록(오버레이 버튼, 우클릭 메뉴)
// 위젯은 설정 > 위젯에서 하나씩 켜고 끈다. 꺼진 위젯은 stop()이 불려 타이머·감시를 모두 내린다.

struct WidgetBadge {
    let text: String
    let color: Color
    let help: String
}

struct WidgetSection: Identifiable {
    let id: String
    /// 오버레이 폭이 정해지면 그 폭에서 필요한 높이
    let height: (CGFloat) -> CGFloat
    let view: AnyView
    /// 액션 위젯: 카드 대신 오버레이 머리 알약 오른쪽에 유리 칩으로 놓는다
    var chips: [AppAction]? = nil
}

struct AppAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    /// 어디서 온 액션인지(설정 파일 / 메뉴에서 찾음 / 위젯)
    let origin: String
    let run: () -> Void
}

protocol AppWidget: AnyObject {
    var id: String { get }
    var name: String { get }
    var summary: String { get }
    var symbol: String { get }
    func start()
    func stop()
    func badge(for item: AppItem) -> WidgetBadge?
    func section(for item: AppItem) -> WidgetSection?
    func actions(for item: AppItem) -> [AppAction]
}

extension AppWidget {
    func badge(for item: AppItem) -> WidgetBadge? { nil }
    func section(for item: AppItem) -> WidgetSection? { nil }
    func actions(for item: AppItem) -> [AppAction] { [] }
}

final class WidgetHost: ObservableObject {
    static let shared = WidgetHost()
    static let disabledKey = "disabledWidgets"

    /// 위젯 데이터가 바뀔 때마다 올라간다. 아이콘 배지와 오버레이가 이걸 보고 다시 그린다.
    @Published private(set) var revision = 0
    @Published private(set) var disabled: Set<String>
    private(set) var widgets: [AppWidget] = []
    private var bundleIDs: [String: String] = [:]

    static var supportDir: URL {
        let u = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AppBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private init() {
        disabled = Set(UserDefaults.standard.stringArray(forKey: Self.disabledKey) ?? [])
    }

    func boot() {
        widgets = [SessionsWidget(), MusicWidget(), AppActionsWidget()] + ScriptWidget.loadAll()
        apply()
    }

    /// 스크립트 위젯 폴더를 다시 읽는다(파일을 추가·수정한 뒤).
    func reloadScripts() {
        widgets.compactMap { $0 as? ScriptWidget }.forEach { $0.stop() }
        widgets = widgets.filter { !($0 is ScriptWidget) } + ScriptWidget.loadAll()
        apply()
    }

    func isOn(_ id: String) -> Bool { !disabled.contains(id) }

    func set(_ id: String, on: Bool) {
        if on { disabled.remove(id) } else { disabled.insert(id) }
        UserDefaults.standard.set(Array(disabled), forKey: Self.disabledKey)
        apply()
    }

    private func apply() {
        for w in widgets { isOn(w.id) ? w.start() : w.stop() }
        changed()
    }

    func changed() {
        if Thread.isMainThread { revision &+= 1 } else { DispatchQueue.main.async { self.revision &+= 1 } }
    }

    var active: [AppWidget] { widgets.filter { isOn($0.id) } }

    func badges(for item: AppItem) -> [WidgetBadge] { active.compactMap { $0.badge(for: item) } }
    func sections(for item: AppItem) -> [WidgetSection] { active.compactMap { $0.section(for: item) } }
    func actions(for item: AppItem) -> [AppAction] { active.flatMap { $0.actions(for: item) } }

    func bundleID(_ path: String) -> String? {
        if let b = bundleIDs[path] { return b.isEmpty ? nil : b }
        let b = Bundle(path: path)?.bundleIdentifier ?? ""
        bundleIDs[path] = b
        return b.isEmpty ? nil : b
    }
}

// MARK: - 공용 실행 도구(인텐트 전달)

enum Intent {
    /// 이 앱으로 URL을 연다. 같은 스킴을 여러 앱이 잡고 있어도 지정한 앱으로 간다(안드로이드의 명시적 인텐트).
    static func openURL(_ url: URL, with appPath: String) {
        BarModel.shared.lastSwitchRequest = Date()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: appPath), configuration: cfg)
    }

    static func runShell(_ command: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", command]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// 메뉴 막대 경로(["파일", "새 세션"])를 눌러 앱 고유 기능을 부른다. 앱이 꺼져 있으면 켜고 메뉴가 생길 때까지 기다린다.
    static func pressMenu(_ path: [String], appPath: String) {
        BarModel.shared.lastSwitchRequest = Date()
        let url = URL(fileURLWithPath: appPath)
        func attempt(_ tries: Int) {
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.path == appPath }) else {
                if tries == 0 {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
                }
                if tries < 40 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { attempt(tries + 1) } }
                return
            }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.5)
            guard let target = MenuReader.find(path, in: ax) else {
                if tries < 40 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { attempt(tries + 1) } }
                return
            }
            if app.isHidden { app.unhide() }
            AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            app.activate(options: [])
            AXUIElementPerformAction(target, kAXPressAction as CFString)
        }
        attempt(0)
    }
}

enum MenuReader {
    static func children(_ e: AXUIElement) -> [AXUIElement] { BarModel.attr(e, kAXChildrenAttribute) ?? [] }
    static func title(_ e: AXUIElement) -> String { BarModel.attr(e, kAXTitleAttribute) ?? "" }

    static func find(_ path: [String], in app: AXUIElement) -> AXUIElement? {
        guard let bar: AXUIElement = BarModel.attr(app, kAXMenuBarAttribute) else { return nil }
        var level = children(bar)
        var found: AXUIElement?
        for (i, name) in path.enumerated() {
            guard let hit = level.first(where: { title($0) == name }) else { return nil }
            found = hit
            if i < path.count - 1 { level = children(hit).first.map(children) ?? [] }
        }
        return found
    }

    /// '파일' 자리(앱 메뉴 다음) 메뉴에서 '새 …'/'New …' 항목을 찾는다. 앱마다 설정 없이 얻는 기본 인텐트.
    static func creationItems(pid: pid_t, limit: Int = 4) -> [[String]] {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        guard let bar: AXUIElement = BarModel.attr(ax, kAXMenuBarAttribute) else { return [] }
        let tops = children(bar)
        guard tops.count > 2 else { return [] }
        let file = tops[2]
        let top = title(file)
        guard let menu = children(file).first else { return [] }
        var out: [[String]] = []
        for it in children(menu) {
            let t = title(it)
            let enabled: Bool = BarModel.attr(it, kAXEnabledAttribute) ?? true
            guard enabled, !t.isEmpty,
                  t.hasPrefix("새") || t.hasPrefix("New") || t.hasPrefix("신규") else { continue }
            // 하위 메뉴가 달린 항목은 바로 누를 수 없으니 뺀다
            if !(children(it).isEmpty) { continue }
            out.append([top, t])
            if out.count >= limit { break }
        }
        return out
    }
}

// MARK: - 오버레이 공용 조각

struct SectionHeader: View {
    let symbol: String
    let title: String
    var trailing: String = ""
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if !trailing.isEmpty { Text(trailing).font(.system(size: 10.5)).foregroundStyle(.tertiary) }
        }
        .frame(height: 18)
        .padding(.horizontal, 4)
    }
}

struct OverlayRow<Leading: View>: View {
    let leading: Leading
    let title: String
    let detail: String
    let trailing: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 7) {
            leading.frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5)).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 4)
            Text(trailing).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 6)
        .frame(height: 32)
        .glassLens(hover, corner: 10)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture { action(); PreviewController.shared.hide() }
    }
}

func relativeAge(_ t: Double) -> String {
    let s = Int(Date().timeIntervalSince1970 - t)
    switch s {
    case ..<60: return "방금"
    case ..<3600: return "\(s / 60)분 전"
    case ..<86_400: return "\(s / 3600)시간 전"
    default: return "\(s / 86_400)일 전"
    }
}

// MARK: - 위젯 1: AI 세션 현황
// SessionDock(chat-sessions)이 남기는 ~/.local/state/chat-sessions/*.json 을 읽는다.
// 세션 기록에는 그 세션을 가진 앱 번들 경로가 들어 있어서, 바의 어느 아이콘에 붙일지 정확히 안다
// (Claude 원본과 복제본, ChatGPT/Codex 복제본이 각각 따로 센다).

struct ChatSession: Equatable {
    let id: String
    let tool: String
    let cwd: String
    let project: String
    let state: String
    let title: String
    let chat: String
    let updated: Double
    let app: String
    let filed: String
    let origin: String
    let term: String
    let background: Int
    let queued: Int
    /// 훅이 아니라 스캔으로만 잡힌 기록(예약 작업·백그라운드로 돈 세션, agy). 살아 있는 프로세스가 없다.
    var scanned = false

    var headline: String {
        let c = chat.trimmingCharacters(in: .whitespacesAndNewlines)
        return c.isEmpty ? (project.isEmpty ? id : project) : c
    }
    var working: Bool { state == "working" }
}

final class SessionsWidget: AppWidget {
    let id = "sessions"
    let name = "AI 세션 현황"
    let summary = "Claude·Codex 아이콘에 작업 중인 세션 수를 띄우고, 호버하면 최근 6시간 세션 목록을 보여 줍니다. 줄을 누르면 그 세션으로 갑니다. 데이터는 SessionDock 기록(~/.local/state/chat-sessions)입니다."
    let symbol = "bubble.left.and.bubble.right"

    /// 데모·검증용으로 `defaults write <번들 ID> sessionsDir <폴더>`를 주면 그 폴더의 기록을 읽고 스캔은 돌리지 않는다
    static var override: String? { UserDefaults.standard.string(forKey: "sessionsDir").flatMap { $0.isEmpty ? nil : $0 } }
    static var dir: URL {
        if let o = override { return URL(fileURLWithPath: o, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/chat-sessions")
    }
    static let reach: TimeInterval = 6 * 3600
    static let maxRows = 6

    private(set) var sessions: [ChatSession] = []
    private var timer: Timer?
    private var lastStamp: Date?
    private var lastFull = Date.distantPast
    private var lastScanRun = Date.distantPast
    private var scanProcess: Process?
    private let queue = DispatchQueue(label: "appbar.sessions", qos: .utility)
    /// 데이터가 몇 초 전 것인지(SessionDock이 꺼져 있으면 우리가 스캔을 돌린다)
    private(set) var newest: Date?

    func start() {
        guard timer == nil else { return }
        reload(force: true)
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.reload(force: false) }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        sessions = []
        lastStamp = nil
    }

    private func reload(force: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            let stamp = (try? fm.attributesOfItem(atPath: Self.dir.path)[.modificationDate]) as? Date
            // 기록은 임시 파일→이름 바꾸기로 쓰여서 폴더 시각이 바뀐다. 그래도 15초마다 한 번은 다 읽는다.
            if !force, stamp == self.lastStamp, Date().timeIntervalSince(self.lastFull) < 15 { return }
            self.lastStamp = stamp
            self.lastFull = Date()
            let cutoff = Date().timeIntervalSince1970 - Self.reach
            var list: [ChatSession] = []
            var newestFile: Date?
            let files = (try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for f in files where f.pathExtension == "json" && f.lastPathComponent.contains("-") {
                if let m = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                    if newestFile == nil || m > newestFile! { newestFile = m }
                }
                guard let d = try? Data(contentsOf: f),
                      let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let updated = r["updated"] as? Double, updated > cutoff else { continue }
                func s(_ k: String) -> String { (r[k] as? String) ?? "" }
                let state = s("state")
                guard state == "working" || state == "waiting", s("origin") != "agent" else { continue }
                // 훅이 막 쓴 기록은 소유 앱이 비어 있다(스캔이 나중에 채운다). 그동안 기본 Claude에 붙지 않게,
                // 기록된 pid의 부모를 따라 올라가 실제로 띄운 앱(복제본 포함)을 찾는다.
                var app = s("app")
                if app.isEmpty, let pid = r["pid"] as? Int, pid > 1 { app = Self.owningApp(pid_t(pid)) ?? "" }
                list.append(ChatSession(id: s("id"), tool: s("tool"), cwd: s("cwd"), project: s("project"), state: state,
                                        title: s("title"), chat: s("chat"), updated: updated, app: app,
                                        filed: s("filed"), origin: s("origin"), term: s("term_program"),
                                        background: (r["background"] as? Int) ?? 0, queued: (r["queued"] as? Int) ?? 0,
                                        scanned: s("source") == "scan"))
            }
            list.sort { $0.updated > $1.updated }
            self.maybeRunScan(newest: newestFile)
            DispatchQueue.main.async {
                self.newest = newestFile
                if list != self.sessions {
                    SessionWatch.shared.update(old: self.sessions, new: list)
                    self.sessions = list
                    WidgetHost.shared.changed()
                }
            }
        }
    }

    /// 이 프로세스를 띄운 앱 번들 경로. 부모를 따라 올라가며 Dock에 뜨는 앱(.regular)을 처음 만나면 그 경로.
    /// 예: Parallelly 복제본에서 띄운 claude → disclaimer → "Claude (업무).app"
    static func owningApp(_ start: pid_t) -> String? {
        var pid = start
        for _ in 0..<12 {
            if let a = NSRunningApplication(processIdentifier: pid), a.activationPolicy == .regular, let u = a.bundleURL {
                return u.path
            }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
            let parent = info.kp_eproc.e_ppid
            if parent <= 1 { return nil }
            pid = parent
        }
        return nil
    }

    /// SessionDock이 꺼져 있으면 같은 스캐너를 직접 돌린다(45초에 한 번, 겹치지 않게).
    /// 훅이 쓰는 Claude·Codex 기록만 보고 "낡지 않았다"고 판단하면, 스캔으로만 생기는 agy 기록이 계속 묵는다.
    private func maybeRunScan(newest: Date?) {
        guard Self.override == nil, scanProcess?.isRunning != true, Date().timeIntervalSince(lastScanRun) > 45 else { return }
        let dockRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.lastPathComponent == "SessionDock.app" }
        guard !dockRunning else { return }
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/SessionDock.app/Contents/Resources/scan.py").path,
            "/Applications/SessionDock.app/Contents/Resources/scan.py",
        ]
        guard let script = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return }
        lastScanRun = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        scanProcess = p
        try? p.run()
    }

    /// 이 세션이 바의 이 아이콘 소속인가
    private func owns(_ s: ChatSession, _ item: AppItem) -> Bool {
        if !s.app.isEmpty { return s.app == item.path }   // Swift 문자열 비교는 NFD/NFC를 같게 본다
        let bundle = WidgetHost.shared.bundleID(item.path)
        switch s.term {
        case "Apple_Terminal": return bundle == "com.apple.Terminal"
        case "iTerm.app": return bundle == "com.googlecode.iterm2"
        case "vscode": return bundle == "com.microsoft.VSCode"
        default: break
        }
        if s.tool == "claude" { return bundle == "com.anthropic.claudefordesktop" }
        if s.tool == "codex" { return bundle == "com.openai.codex" }
        return false
    }

    func list(for item: AppItem) -> [ChatSession] { sessions.filter { owns($0, item) } }

    func badge(for item: AppItem) -> WidgetBadge? {
        let mine = list(for: item)
        let working = mine.filter(\.working).count
        guard working > 0 else { return nil }
        return WidgetBadge(text: "\(working)", color: Color(red: 0.25, green: 0.55, blue: 1.0),
                           help: "작업 중 \(working) · 입력 대기 \(mine.count - working)")
    }

    func section(for item: AppItem) -> WidgetSection? {
        let mine = list(for: item)
        guard !mine.isEmpty else { return nil }
        let rows = min(mine.count, Self.maxRows)
        let more = mine.count > rows
        let height: CGFloat = 20 + CGFloat(rows) * 32 + (more ? 16 : 0)
        let view = SessionsSectionView(item: item, sessions: Array(mine.prefix(rows)), total: mine,
                                       more: mine.count - rows)
        return WidgetSection(id: id, height: { _ in height }, view: AnyView(view))
    }

    func actions(for item: AppItem) -> [AppAction] { [] }

    static let terminalBundles: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                                               "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "com.github.wez.wezterm",
                                               "org.alacritty"]

    /// agy(Antigravity CLI)는 딥링크가 없다. Orca 같은 앱 안에서 돈 대화는 그 앱을 앞으로 가져오고,
    /// 터미널에서 돈 대화는 그 폴더에서 `agy --conversation <id>`로 이어 연다(.command 파일을 터미널로 연다).
    static func openAgy(_ s: ChatSession, appPath: String) {
        let bundle = appPath.isEmpty ? "" : (WidgetHost.shared.bundleID(appPath) ?? "")
        if !appPath.isEmpty, !terminalBundles.contains(bundle) { BarModel.shared.launch(appPath); return }
        let quote = { (v: String) in "'" + v.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let agy = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path
        let exe = FileManager.default.isExecutableFile(atPath: agy) ? quote(agy) : "agy"
        var script = "#!/bin/zsh -l\n"
        if !s.cwd.isEmpty { script += "cd \(quote(s.cwd))\n" }
        script += "exec \(exe) --conversation \(quote(s.id))\n"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agua-agy-\(s.id.prefix(8)).command")
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch { return }
        let term = appPath.isEmpty ? "/System/Applications/Utilities/Terminal.app" : appPath
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: term), configuration: cfg)
    }

    static func open(_ s: ChatSession, appPath: String) {
        WaitCycle.shared.markSeen(s)   // 열어 본 대기 세션은 새 답이 올 때까지 ⌥Esc 순회에서 뺀다
        if s.tool == "agy" { openAgy(s, appPath: appPath); return }
        if s.tool == "codex" {
            let id = s.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? s.id
            if let u = URL(string: "codex://threads/\(id)") { Intent.openURL(u, with: appPath); return }
        } else if !s.filed.isEmpty {
            var c = URLComponents()
            c.scheme = "claude"; c.host = "resume"
            c.queryItems = [URLQueryItem(name: "session", value: s.filed)] + (s.cwd.isEmpty ? [] : [URLQueryItem(name: "cwd", value: s.cwd)])
            if let u = c.url { Intent.openURL(u, with: appPath); return }
        }
        BarModel.shared.launch(appPath)
    }
}

struct SessionsSectionView: View {
    let item: AppItem
    let sessions: [ChatSession]
    let total: [ChatSession]
    let more: Int

    var body: some View {
        let working = total.filter(\.working).count
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(symbol: "bubble.left.and.bubble.right", title: "세션",
                          trailing: "작업 중 \(working) · 입력 대기 \(total.count - working) · 최근 6시간")
                .frame(height: 20)
            ForEach(sessions, id: \.id) { s in
                OverlayRow(leading: StateDot(working: s.working), title: s.headline,
                           detail: detail(s), trailing: relativeAge(s.updated)) {
                    SessionsWidget.open(s, appPath: item.path)
                }
            }
            if more > 0 {
                Text("외 \(more)개").font(.system(size: 10.5)).foregroundStyle(.tertiary).padding(.leading, 27).frame(height: 16)
            }
        }
    }

    private func detail(_ s: ChatSession) -> String {
        var parts: [String] = []
        if s.headline != s.project && !s.project.isEmpty { parts.append(s.project) }
        if s.background > 0 { parts.append("백그라운드 \(s.background)") }
        if s.queued > 0 { parts.append("대기 메시지 \(s.queued)") }
        let t = s.cleanReply
        if !t.isEmpty { parts.append(t) }
        return parts.joined(separator: " · ")
    }
}

struct StateDot: View {
    let working: Bool
    @State private var pulse = false
    var body: some View {
        Circle()
            .fill(working ? Color(red: 0.3, green: 0.6, blue: 1.0) : Color.orange.opacity(0.85))
            .frame(width: 7, height: 7)
            .opacity(working && pulse ? 0.35 : 1)
            .onAppear {
                guard working else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
            }
    }
}

// MARK: - 위젯 2: 앱별 액션(인텐트)
// 두 곳에서 액션을 모은다.
//  1) actions.json : 앱(번들 ID 또는 앱 경로, "*"는 모든 앱)마다 직접 적은 액션
//     type = url(그 앱으로 URL 열기) / open(그 앱으로 파일·폴더 열기) / menu(메뉴 막대 경로 누르기) / shell
//  2) 메뉴 자동 추론 : 실행 중인 앱의 '파일' 메뉴에서 '새 …' 항목을 찾아 설정 없이 바로 쓴다

struct ActionSpec: Codable {
    let title: String
    var symbol: String?
    let type: String
    let target: String
}

final class AppActionsWidget: AppWidget {
    let id = "actions"
    let name = "앱별 액션(인텐트)"
    let summary = "앱마다 정해 둔 동작을 오버레이와 우클릭 메뉴에 띄웁니다. actions.json에 앱별로 URL·폴더·메뉴 경로·셸 명령을 적거나, 실행 중인 앱의 '파일' 메뉴에서 '새 …' 항목을 자동으로 가져옵니다."
    let symbol = "bolt.horizontal"

    static let autoKey = "actionsFromMenus"
    static var file: URL { WidgetHost.supportDir.appendingPathComponent("actions.json") }

    private var specs: [String: [ActionSpec]] = [:]
    private var fileStamp: Date?
    private var menuCache: [pid_t: (items: [[String]], at: Date)] = [:]
    private var menuLoading: Set<pid_t> = []
    private(set) var loadError: String?
    private var running = false

    var autoFromMenus: Bool {
        get { UserDefaults.standard.object(forKey: Self.autoKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoKey); menuCache.removeAll(); WidgetHost.shared.changed() }
    }

    func start() {
        running = true
        seedIfMissing()
        reloadIfChanged(force: true)
    }

    func stop() { running = false; menuCache.removeAll() }

    func reloadIfChanged(force: Bool = false) {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: Self.file.path)[.modificationDate]) as? Date
        guard force || stamp != fileStamp else { return }
        fileStamp = stamp
        do {
            let d = try Data(contentsOf: Self.file)
            specs = try JSONDecoder().decode([String: [ActionSpec]].self, from: d)
            loadError = nil
        } catch {
            loadError = "actions.json을 읽지 못했습니다: \(error.localizedDescription)"
            specs = [:]
        }
        WidgetHost.shared.changed()
    }

    var configuredCount: Int { specs.values.reduce(0) { $0 + $1.count } }

    func actions(for item: AppItem) -> [AppAction] {
        guard running else { return [] }
        reloadIfChanged()
        var out: [AppAction] = []
        let bundle = WidgetHost.shared.bundleID(item.path) ?? ""
        let keys = [bundle, item.path, (item.path as NSString).lastPathComponent, "*"]
        var seen = Set<String>()
        for k in keys where !k.isEmpty {
            for (i, s) in (specs[k] ?? []).enumerated() where !seen.contains(s.title) {
                seen.insert(s.title)
                out.append(AppAction(id: "cfg:\(k):\(i)", title: s.title, symbol: s.symbol ?? defaultSymbol(s.type),
                                     origin: "actions.json") { Self.perform(s, appPath: item.path) })
            }
        }
        if autoFromMenus, let pid = item.running?.processIdentifier {
            for path in inferred(pid) where !seen.contains(path.last ?? "") {
                seen.insert(path.last ?? "")
                out.append(AppAction(id: "menu:\(path.joined(separator: ">"))", title: path.last ?? "", symbol: "plus.square",
                                     origin: "메뉴에서 찾음") { Intent.pressMenu(path, appPath: item.path) })
            }
        }
        return out
    }

    /// 메뉴 읽기는 접근성 호출이라 백그라운드에서 하고, 앱별로 60초 캐시한다.
    private func inferred(_ pid: pid_t) -> [[String]] {
        if let c = menuCache[pid], Date().timeIntervalSince(c.at) < 60 { return c.items }
        if !menuLoading.contains(pid) {
            menuLoading.insert(pid)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let items = MenuReader.creationItems(pid: pid)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.menuLoading.remove(pid)
                    let old = self.menuCache[pid]?.items
                    self.menuCache[pid] = (items, Date())
                    if old != items { WidgetHost.shared.changed() }
                }
            }
        }
        return menuCache[pid]?.items ?? []
    }

    func section(for item: AppItem) -> WidgetSection? {
        let acts = actions(for: item)
        guard !acts.isEmpty else { return nil }
        let view = ActionsSectionView(actions: acts)
        return WidgetSection(id: id, height: { width in
            let cols = max(1, floor((width + 5) / (ActionsSectionView.minChip + 5)))
            let rows = ceil(CGFloat(acts.count) / cols)
            return 20 + rows * 28 + (rows - 1) * 5
        }, view: AnyView(view), chips: acts)
    }

    private func defaultSymbol(_ type: String) -> String {
        switch type {
        case "url": return "link"
        case "open": return "folder"
        case "menu": return "filemenu.and.selection"
        case "shell": return "terminal"
        default: return "bolt"
        }
    }

    static func perform(_ s: ActionSpec, appPath: String) {
        switch s.type {
        case "url":
            if let u = URL(string: s.target) { Intent.openURL(u, with: appPath) }
        case "open":
            let p = (s.target as NSString).expandingTildeInPath
            Intent.openURL(URL(fileURLWithPath: p), with: appPath)
        case "menu":
            let path = s.target.components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespaces) }
            Intent.pressMenu(path, appPath: appPath)
        case "shell":
            Intent.runShell(s.target)
        default:
            NSSound.beep()
        }
    }

    /// 처음 켤 때 예시 액션 파일을 만든다(이미 있으면 건드리지 않음).
    private func seedIfMissing() {
        guard !FileManager.default.fileExists(atPath: Self.file.path) else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let seed: [String: [ActionSpec]] = [
            "com.apple.systempreferences": [
                ActionSpec(title: "접근성 권한", symbol: "accessibility", type: "url",
                           target: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
                ActionSpec(title: "화면 기록 권한", symbol: "rectangle.dashed.badge.record", type: "url",
                           target: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
                ActionSpec(title: "디스플레이", symbol: "display", type: "url",
                           target: "x-apple.systempreferences:com.apple.Displays-Settings.extension"),
            ],
            "com.apple.Terminal": [
                ActionSpec(title: "레포 폴더에서 새 창", symbol: "terminal", type: "open", target: RepoScanner.roots.first ?? home),
            ],
            "com.apple.finder": [
                ActionSpec(title: "다운로드", symbol: "arrow.down.circle", type: "open", target: "~/Downloads"),
                ActionSpec(title: "레포 폴더", symbol: "folder", type: "open", target: RepoScanner.roots.first ?? "~"),
            ],
            "com.anthropic.claudefordesktop": [
                ActionSpec(title: "새 세션", symbol: "plus.bubble", type: "menu", target: "파일 > 새 세션"),
                ActionSpec(title: "닫은 세션 다시 열기", symbol: "arrow.uturn.backward", type: "menu", target: "파일 > 닫은 세션 다시 열기"),
            ],
            "com.openai.codex": [
                ActionSpec(title: "새 채팅", symbol: "plus.bubble", type: "menu", target: "파일 > 새 채팅"),
            ],
            "company.thebrowser.dia": [
                ActionSpec(title: "내 리뷰 요청 PR", symbol: "arrow.triangle.pull", type: "url",
                           target: "https://github.com/pulls/review-requested"),
                ActionSpec(title: "Linear 내 이슈", symbol: "checklist", type: "url", target: "https://linear.app"),
            ],
            "com.kakao.KakaoTalkMac": [
                ActionSpec(title: "채팅 목록", symbol: "message", type: "menu", target: "창 > 채팅"),
                ActionSpec(title: "친구 목록", symbol: "person.2", type: "menu", target: "창 > 친구"),
            ],
        ]
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? enc.encode(seed) { try? d.write(to: Self.file) }
    }
}

struct ActionsSectionView: View {
    static let minChip: CGFloat = 150
    let actions: [AppAction]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            SectionHeader(symbol: "bolt.horizontal", title: "액션").frame(height: 18)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.minChip), spacing: 5)], alignment: .leading, spacing: 5) {
                ForEach(actions) { a in ActionChip(action: a) }
            }
        }
    }
}

struct ActionChip: View {
    let action: AppAction
    @State private var hover = false
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: action.symbol).font(.system(size: 10)).frame(width: 14)
            Text(action.title).font(.system(size: 11)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover ? Color.clear : Ink.chip))
        .glassLens(hover, corner: 10)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture { PreviewController.shared.hide(); action.run() }
        .help(action.origin)
    }
}

/// 오버레이 머리 알약 안의 액션 칩: 평소엔 옅은 알약, 호버하면 유리 렌즈(시작 메뉴 QuickChip과 같은 말투)
struct HeaderActionChip: View {
    let action: AppAction
    @State private var hover = false
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: action.symbol).font(.system(size: 11, weight: .medium))
            Text(action.title).font(.system(size: 12)).lineLimit(1)
        }
        .padding(.horizontal, 11)
        .frame(height: 30)
        .background(Capsule().fill(hover ? Color.clear : Ink.chip))
        .glassLens(hover, corner: 15)
        .contentShape(Capsule())
        .alwaysHover { hover = $0 }
        .onTapGesture { PreviewController.shared.hide(); action.run() }
        .help(action.origin)
    }
}

// MARK: - 위젯 3: 스크립트 위젯(외부 플러그인)
// ~/Library/Application Support/AppBar/widgets/*.json 하나가 위젯 하나다. 코드를 다시 빌드하지 않고 붙인다.
// {
//   "name": "리뷰 요청 PR", "summary": "...", "symbol": "arrow.triangle.pull",
//   "apps": ["company.thebrowser.dia"],          // 번들 ID 또는 앱 경로
//   "command": "python3 ~/…/pr_reviews.py",      // 로그인 셸에서 실행
//   "interval": 300                                // 초
// }
// command는 표준 출력으로 JSON 하나를 낸다:
//   {"badge": "3", "color": "red", "title": "리뷰 요청", "items": [{"title": "...", "subtitle": "...", "url": "https://..."}]}

struct ScriptSpec: Codable {
    let name: String
    var summary: String?
    var symbol: String?
    let apps: [String]
    let command: String
    var interval: Double?
}

struct ScriptOutput: Codable, Equatable {
    struct Item: Codable, Equatable {
        let title: String
        var subtitle: String?
        var url: String?
    }
    var badge: String?
    var color: String?
    var title: String?
    var items: [Item]?
}

final class ScriptWidget: AppWidget {
    static var folder: URL {
        let u = WidgetHost.supportDir.appendingPathComponent("widgets", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func loadAll() -> [ScriptWidget] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { f in
            guard let d = try? Data(contentsOf: f), let spec = try? JSONDecoder().decode(ScriptSpec.self, from: d) else { return nil }
            return ScriptWidget(file: f, spec: spec)
        }
    }

    let file: URL
    let spec: ScriptSpec
    var id: String { "script:" + file.deletingPathExtension().lastPathComponent }
    var name: String { spec.name }
    var summary: String { (spec.summary ?? "") + (spec.summary == nil ? "" : " ") + "(스크립트: \(file.lastPathComponent))" }
    var symbol: String { spec.symbol ?? "puzzlepiece.extension" }

    private(set) var output: ScriptOutput?
    private(set) var lastError: String?
    private(set) var lastRun: Date?
    private var timer: Timer?
    private var runningTask = false

    init(file: URL, spec: ScriptSpec) { self.file = file; self.spec = spec }

    func start() {
        guard timer == nil else { return }
        run()
        timer = Timer.scheduledTimer(withTimeInterval: max(10, spec.interval ?? 120), repeats: true) { [weak self] _ in self?.run() }
    }

    func stop() { timer?.invalidate(); timer = nil; output = nil }

    func run() {
        guard !runningTask else { return }
        runningTask = true
        let cmd = spec.command
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", cmd]
            let pipe = Pipe(), err = Pipe()
            p.standardOutput = pipe
            p.standardError = err
            var out: ScriptOutput?
            var problem: String?
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    problem = "종료 코드 \(p.terminationStatus): \(e.prefix(200))"
                } else {
                    out = try JSONDecoder().decode(ScriptOutput.self, from: data)
                }
            } catch {
                problem = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.runningTask = false
                self.lastRun = Date()
                self.lastError = problem
                if let out, out != self.output { self.output = out; WidgetHost.shared.changed() }
            }
        }
    }

    private func applies(_ item: AppItem) -> Bool {
        let bundle = WidgetHost.shared.bundleID(item.path) ?? ""
        return spec.apps.contains { $0 == bundle || $0 == item.path || $0 == "*" }
    }

    private func color(_ s: String?) -> Color {
        switch s {
        case "red": return .red
        case "orange": return .orange
        case "green": return .green
        case "gray": return .gray
        case "purple": return .purple
        default: return Color(red: 0.25, green: 0.55, blue: 1.0)
        }
    }

    func badge(for item: AppItem) -> WidgetBadge? {
        guard applies(item), let b = output?.badge, !b.isEmpty, b != "0" else { return nil }
        return WidgetBadge(text: b, color: color(output?.color), help: output?.title ?? spec.name)
    }

    func section(for item: AppItem) -> WidgetSection? {
        guard applies(item), let o = output, let items = o.items, !items.isEmpty else { return nil }
        let shown = Array(items.prefix(6))
        let height: CGFloat = 20 + CGFloat(shown.count) * 32 + (items.count > shown.count ? 16 : 0)
        let view = VStack(alignment: .leading, spacing: 0) {
            SectionHeader(symbol: symbol, title: o.title ?? spec.name, trailing: "\(items.count)개").frame(height: 20)
            ForEach(Array(shown.enumerated()), id: \.offset) { _, it in
                OverlayRow(leading: Image(systemName: "circle.fill").font(.system(size: 5)).opacity(0.6),
                           title: it.title, detail: it.subtitle ?? "", trailing: "") {
                    if let s = it.url, let u = URL(string: s) { Intent.openURL(u, with: item.path) }
                }
            }
            if items.count > shown.count {
                Text("외 \(items.count - shown.count)개").font(.system(size: 10.5)).foregroundStyle(.tertiary).padding(.leading, 27).frame(height: 16)
            }
        }
        return WidgetSection(id: id, height: { _ in height }, view: AnyView(view))
    }
}
