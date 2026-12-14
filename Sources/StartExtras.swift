import AppKit
import EventKit
import SwiftUI

// MARK: - 시작 메뉴 추가 제공자
// 오늘 일정 · 빠른 설정 · 레포 · 파일 · 계산기/다른 곳에서 찾기.
// 비동기로 오는 결과(파일 검색, 레포 스캔, 볼륨)는 StartLive.tick을 올려 시작 메뉴를 다시 그리게 한다.

final class StartLive: ObservableObject {
    static let shared = StartLive()
    @Published var tick = 0
    func bump() { tick &+= 1 }

    /// 시작 메뉴가 열릴 때 한 번 부른다. 화면은 지난번에 받아 둔 값으로 바로 그리고,
    /// 새로 고침은 여는 애니메이션(약 0.3초)이 끝난 뒤 뒤에서 돌린다. 바뀐 게 있을 때만 다시 그린다.
    func menuOpened() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.refreshAll() }
    }

    /// 앱이 뜰 때 한 번: 첫 시작 메뉴부터 레포·파일·일정·음량이 채워져 있게 미리 받아 둔다.
    func prewarm() { refreshAll() }

    private func refreshAll() {
        RepoScanner.shared.refresh()
        FileSearch.shared.refreshRecent()
        SystemState.shared.refresh()
        CalendarFeed.shared.reload()
    }
}

let claudeAppPath = "/Applications/Claude.app"

func openURL(_ s: String, app: String? = nil) {
    guard let u = URL(string: s) else { return }
    if let app, FileManager.default.fileExists(atPath: app) { Intent.openURL(u, with: app) }
    else { NSWorkspace.shared.open(u) }
}

func urlQuery(_ s: String) -> String {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&=+?#")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

func tildePath(_ p: String) -> String {
    let h = NSHomeDirectory()
    return p.hasPrefix(h) ? "~" + p.dropFirst(h.count) : p
}

// MARK: 1. 레포

struct RepoInfo {
    let path: String
    let name: String
    let branch: String
    let touched: Date
}

final class RepoScanner {
    static let shared = RepoScanner()
    static let rootsKey = "startRepoRoots"
    private(set) var repos: [RepoInfo] = []
    private var scanning = false

    static var roots: [String] {
        UserDefaults.standard.stringArray(forKey: rootsKey) ?? [NSHomeDirectory() + "/Developer"]
    }

    func refresh() {
        guard !scanning else { return }
        scanning = true
        let roots = Self.roots
        DispatchQueue.global(qos: .userInitiated).async {
            let found = Self.scan(roots)
            DispatchQueue.main.async {
                let changed = found.map { $0.path + "\u{1}" + $0.branch } != self.repos.map { $0.path + "\u{1}" + $0.branch }
                self.repos = found
                self.scanning = false
                if changed { StartLive.shared.bump() }
            }
        }
    }

    static func scan(_ roots: [String]) -> [RepoInfo] {
        let fm = FileManager.default
        var out: [RepoInfo] = []
        func visit(_ dir: String, depth: Int) {
            if let r = info(dir) { out.append(r); return }
            guard depth < 2 else { return }
            for c in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !c.hasPrefix(".") {
                let p = dir + "/" + c
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { visit(p, depth: depth + 1) }
            }
        }
        for r in roots { visit(r, depth: 0) }
        return out.sorted { $0.touched > $1.touched }
    }

    /// dir가 git 작업 트리면 정보를 돌려준다. .git 파일(worktree)도 따라간다.
    static func info(_ dir: String) -> RepoInfo? {
        let fm = FileManager.default
        let g = dir + "/.git"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: g, isDirectory: &isDir) else { return nil }
        var gitDir = g
        if !isDir.boolValue {
            guard let s = try? String(contentsOfFile: g, encoding: .utf8),
                  let line = s.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
            let p = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = p.hasPrefix("/") ? p : (dir as NSString).appendingPathComponent(p)
        }
        var branch = "?"
        if let head = try? String(contentsOfFile: gitDir + "/HEAD", encoding: .utf8) {
            let h = head.trimmingCharacters(in: .whitespacesAndNewlines)
            branch = h.hasPrefix("ref: refs/heads/") ? String(h.dropFirst("ref: refs/heads/".count)) : String(h.prefix(7))
        }
        var touched = Date.distantPast
        for f in ["/index", "/HEAD", "/logs/HEAD"] {
            if let d = (try? fm.attributesOfItem(atPath: gitDir + f))?[.modificationDate] as? Date, d > touched { touched = d }
        }
        return RepoInfo(path: dir, name: (dir as NSString).lastPathComponent, branch: branch, touched: touched)
    }
}

final class ReposStartProvider: StartProvider {
    let id = "repos"
    let title = "레포"

    static let editors: [(String, String)] = [
        ("VS Code", "/Applications/Visual Studio Code.app"),
        ("Zed", "/Applications/Zed.app"),
        ("Cursor", "/Applications/Cursor.app"),
        ("PyCharm", "/Applications/PyCharm.app"),
    ]

    static func newClaudeSession(_ path: String) {
        openURL("claude://code/new?folder=" + urlQuery(path), app: claudeAppPath)
    }

    static func openWith(_ app: String, _ path: String) {
        BarModel.shared.lastSwitchRequest = Date()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: URL(fileURLWithPath: app), configuration: cfg)
    }

    static func result(_ r: RepoInfo, score: Int) -> StartResult {
        var menu: [StartAction] = [StartAction(title: "Claude Code 새 세션", symbol: "sparkle") { newClaudeSession(r.path) }]
        if FileManager.default.fileExists(atPath: "/Applications/iTerm.app") {
            menu.append(StartAction(title: "iTerm에서 열기", symbol: "terminal") { openWith("/Applications/iTerm.app", r.path) })
        } else {
            menu.append(StartAction(title: "터미널에서 열기", symbol: "terminal") { openWith("/System/Applications/Utilities/Terminal.app", r.path) })
        }
        for (name, app) in editors where FileManager.default.fileExists(atPath: app) {
            menu.append(StartAction(title: name + "로 열기", symbol: "chevron.left.forwardslash.chevron.right") { openWith(app, r.path) })
        }
        menu.append(StartAction(title: "Finder에서 보기", symbol: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: r.path)])
        })
        let age = relativeAge(r.touched.timeIntervalSince1970)
        return StartResult(id: "repo:" + r.path, title: r.name, subtitle: r.branch + " · " + age,
                           icon: nil, symbol: "arrow.triangle.branch", score: score, run: { newClaudeSession(r.path) }, menu: menu)
    }

    func section(close: @escaping () -> Void) -> AnyView? {
        let rs = RepoScanner.shared.repos.prefix(6)
        guard !rs.isEmpty else { return nil }
        let rows = rs.map { Self.result($0, score: 0) }
        return AnyView(StartBlock(title: title, trailing: "↵ Claude Code") {
            StartGrid(rows: rows, wideLimit: 4, close: close)
        })
    }

    func search(_ q: String) -> [StartResult] {
        RepoScanner.shared.repos.enumerated().compactMap { i, r in
            guard let s = matchScore(r.name, q) ?? matchScore(r.branch, q).map({ $0 - 120 }) else { return nil }
            return Self.result(r, score: s + max(0, 30 - i))
        }
    }
}

// MARK: 2. 계산기 · 다른 곳에서 찾기

/// + - * / % ^ 괄호와 소수만 받는 작은 계산기. 해석이 안 되면 nil(예외를 던지지 않는다).
enum Calc {
    static func eval(_ input: String) -> Double? {
        let s = input.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/").replacingOccurrences(of: "x", with: "*")
        let allowed = Set("0123456789.+-*/%^() ")
        guard s.allSatisfy({ allowed.contains($0) }), s.contains(where: \.isNumber),
              s.contains(where: { "+-*/%^".contains($0) }) else { return nil }
        var p = Parser(chars: Array(s.filter { $0 != " " }))
        guard let v = p.expr(), p.i == p.chars.count, v.isFinite else { return nil }
        return v
    }

    struct Parser {
        let chars: [Character]
        var i = 0
        mutating func peek() -> Character? { i < chars.count ? chars[i] : nil }
        mutating func expr() -> Double? {
            guard var v = term() else { return nil }
            while let c = peek(), c == "+" || c == "-" {
                i += 1
                guard let r = term() else { return nil }
                v = c == "+" ? v + r : v - r
            }
            return v
        }
        mutating func term() -> Double? {
            guard var v = power() else { return nil }
            while let c = peek(), c == "*" || c == "/" || c == "%" {
                i += 1
                guard let r = power() else { return nil }
                if c == "*" { v *= r } else if c == "/" { v /= r } else { v = v.truncatingRemainder(dividingBy: r) }
            }
            return v
        }
        mutating func power() -> Double? {
            guard let b = unary() else { return nil }
            if peek() == "^" {
                i += 1
                guard let e = power() else { return nil }
                return Foundation.pow(b, e)
            }
            return b
        }
        mutating func unary() -> Double? {
            if peek() == "-" { i += 1; return unary().map { -$0 } }
            if peek() == "+" { i += 1; return unary() }
            return atom()
        }
        mutating func atom() -> Double? {
            if peek() == "(" {
                i += 1
                guard let v = expr(), peek() == ")" else { return nil }
                i += 1
                return v
            }
            let start = i
            while let c = peek(), c.isNumber || c == "." { i += 1 }
            guard i > start else { return nil }
            return Double(String(chars[start..<i]))
        }
    }

    static func format(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumSignificantDigits = 12
        f.usesGroupingSeparator = false
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }
}

final class CalcStartProvider: StartProvider {
    let id = "calc"
    let title = "계산"

    func search(_ q: String) -> [StartResult] {
        guard let v = Calc.eval(q) else { return [] }
        let s = Calc.format(v)
        return [StartResult(id: "calc", title: "= " + s, subtitle: "Enter로 결과 복사", icon: nil, symbol: "equal.square", score: 1000) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
        }]
    }
}

final class ElsewhereStartProvider: StartProvider {
    let id = "elsewhere"
    let title = "다른 곳에서 찾기"
    static let linearKey = "startLinearWorkspace"

    func search(_ q: String) -> [StartResult] {
        let e = urlQuery(q)
        let ws = UserDefaults.standard.string(forKey: Self.linearKey) ?? ""
        return [
            StartResult(id: "ask:claude", title: "Claude에게 묻기: \(q)", subtitle: "Claude 앱 새 대화", icon: nil, symbol: "sparkle", score: 12) {
                openURL("claude://claude.ai/new?q=" + e, app: claudeAppPath)
            },
            StartResult(id: "ask:code", title: "Claude Code로 시작: \(q)", subtitle: "Claude Code 새 세션 프롬프트", icon: nil,
                        symbol: "chevron.left.forwardslash.chevron.right", score: 11) {
                openURL("claude://code/new?q=" + e, app: claudeAppPath)
            },
            StartResult(id: "ask:web", title: "웹 검색: \(q)", subtitle: "Google", icon: nil, symbol: "globe", score: 10) {
                openURL("https://www.google.com/search?q=" + e)
            },
            StartResult(id: "ask:linear", title: "Linear 검색: \(q)", subtitle: "linear.app/\(ws)", icon: nil, symbol: "checklist", score: 9) {
                openURL("https://linear.app/\(ws)/search?q=" + e)
            },
        ]
    }
}

// MARK: 3. 파일

/// 파일 목록. 이 Mac은 Spotlight 색인이 꺼져 있을 수 있어서(mdutil disabled) 정해 둔 폴더를 직접 훑는다.
/// 메뉴를 열 때 백그라운드로 다시 훑고(20초 캐시), 검색은 메모리에서 이름으로 찾는다.
final class FileSearch {
    static let shared = FileSearch()
    static let rootsKey = "startFileRoots"
    struct Entry: Sendable { let path: String; let name: String; let lower: String; let modified: Date }
    private(set) var entries: [Entry] = []
    private(set) var recent: [Entry] = []
    private var scannedAt = Date.distantPast
    private var scanning = false

    static var roots: [String] {
        UserDefaults.standard.stringArray(forKey: rootsKey)
            ?? ["Downloads", "Desktop", "Documents"].map { NSHomeDirectory() + "/" + $0 }
    }

    static let skipDirs: Set<String> = ["node_modules", "build", "dist", "__pycache__", "venv", ".venv", "target", "Pods"]

    func refreshRecent() {
        guard !scanning, Date().timeIntervalSince(scannedAt) > 20 else { return }
        scanning = true
        let roots = Self.roots
        DispatchQueue.global(qos: .utility).async {
            let all = Self.scan(roots)
            let recent = Array(all.sorted { $0.modified > $1.modified }.prefix(6))
            DispatchQueue.main.async {
                let changed = recent.map { $0.path + "\(Int($0.modified.timeIntervalSince1970))" }
                    != self.recent.map { $0.path + "\(Int($0.modified.timeIntervalSince1970))" }
                self.entries = all
                self.recent = recent
                self.scannedAt = Date()
                self.scanning = false
                if changed { StartLive.shared.bump() }
            }
        }
    }

    static func scan(_ roots: [String]) -> [Entry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .isPackageKey]
        var out: [Entry] = []
        for r in roots {
            guard let en = fm.enumerator(at: URL(fileURLWithPath: r), includingPropertiesForKeys: keys,
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let u as URL in en {
                if en.level > 5 { en.skipDescendants(); continue }
                let v = try? u.resourceValues(forKeys: Set(keys))
                let isDir = v?.isDirectory == true && v?.isPackage != true
                if isDir && skipDirs.contains(u.lastPathComponent) { en.skipDescendants(); continue }
                if isDir || u.pathExtension == "app" { continue }
                out.append(Entry(path: u.path, name: u.lastPathComponent, lower: u.lastPathComponent.lowercased(), modified: v?.contentModificationDate ?? .distantPast))
                if out.count >= 30000 { return out }
            }
        }
        return out
    }

    func lookup(_ q: String) -> [Entry] { Self.match(entries, q.lowercased()).map(\.0) }

    /// 순수 함수(백그라운드에서 돌린다). k는 소문자 검색어. 이름은 미리 소문자로 저장해 둔 것을 쓴다.
    nonisolated static func match(_ entries: [Entry], _ k: String) -> [(Entry, Int)] {
        var hits: [(Entry, Int)] = []
        for e in entries {
            let t = e.lower
            let s: Int
            if t.hasPrefix(k) { s = 300 } else if t.contains(" " + k) { s = 200 } else if t.contains(k) { s = 100 } else { continue }
            hits.append((e, s))
        }
        return Array(hits.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.modified > $1.0.modified }.prefix(12))
    }
}

final class FilesStartProvider: StartProvider {
    let id = "files"
    let title = "파일"

    static func result(_ p: String, subtitle: String? = nil, score: Int) -> StartResult {
        let name = FileManager.default.displayName(atPath: p)
        let parent = tildePath((p as NSString).deletingLastPathComponent)
        return StartResult(id: "file:" + p, title: name, subtitle: subtitle ?? parent,
                           icon: NSWorkspace.shared.icon(forFile: p), symbol: nil, score: score,
                           run: { NSWorkspace.shared.open(URL(fileURLWithPath: p)) },
                           menu: [
                               StartAction(title: "Finder에서 보기", symbol: "folder") {
                                   NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
                               },
                               StartAction(title: "경로 복사", symbol: "doc.on.doc") {
                                   NSPasteboard.general.clearContents()
                                   NSPasteboard.general.setString(p, forType: .string)
                               },
                           ])
    }

    func section(close: @escaping () -> Void) -> AnyView? {
        let es = FileSearch.shared.recent
        guard !es.isEmpty else { return nil }
        let rows = es.map { e in
            Self.result(e.path, subtitle: relativeAge(e.modified.timeIntervalSince1970) + " · " + tildePath((e.path as NSString).deletingLastPathComponent),
                        score: 0)
        }
        return AnyView(StartBlock(title: "최근 파일") {
            StartGrid(rows: rows, wideLimit: 4, close: close)
        })
    }

    func search(_ q: String) -> [StartResult] {
        guard q.count >= 2, Calc.eval(q) == nil else { return [] }
        return FileSearch.shared.lookup(q).enumerated().map { i, e in
            Self.result(e.path, score: (matchScore(e.name, q) ?? 100) - 60 - i)
        }
    }
}

// MARK: 4. 빠른 설정 · 시스템 설정 패널

final class SystemState: ObservableObject {
    static let shared = SystemState()
    @Published var dark = false
    @Published var muted = false
    @Published var volume: Double = 50
    @Published var focusShortcut: String?
    static let focusShortcutNames = ["방해금지 전환", "방해 금지 전환", "Toggle Do Not Disturb", "Toggle DND"]

    /// AppleScript는 한 줄로 세운 큐에서만 돌린다(첫 실행은 200ms 넘게 걸려 메인에서 돌리면 시작 메뉴가 멈칫한다).
    static let osaQueue = DispatchQueue(label: "agua.osa", qos: .userInitiated)
    private var shortcutsScannedAt = Date.distantPast

    func refresh() {
        let d = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String == "Dark"
        if d != dark { dark = d }
        // 음량·음소거는 CoreAudio 리스너가 바로바로 넣어 준다(SystemVolume). 여기선 처음 한 번 붙이기만 한다.
        let sv = SystemVolume.shared
        if sv.onChange == nil {
            sv.onChange = { [weak self] v, m in
                guard let self else { return }
                if v != self.volume { self.volume = v }
                if m != self.muted { self.muted = m }
            }
        }
        sv.start()
        guard Date().timeIntervalSince(shortcutsScannedAt) > 300 else { return }
        shortcutsScannedAt = Date()
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            p.arguments = ["list"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            let names = Set(out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            let hit = Self.focusShortcutNames.first { names.contains($0) }
            DispatchQueue.main.async { if hit != self.focusShortcut { self.focusShortcut = hit } }
        }
    }

    @discardableResult
    static func osa(_ s: String) -> NSAppleEventDescriptor? {
        var err: NSDictionary?
        return NSAppleScript(source: s)?.executeAndReturnError(&err)
    }

    func toggleDark() {
        dark.toggle()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.osa("tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode")
            DispatchQueue.main.async { self.refresh() }
        }
    }

    func toggleMute() {
        muted.toggle()
        SystemVolume.shared.setMuted(muted)
    }

    func setVolume(_ v: Double) {
        volume = v
        SystemVolume.shared.setVolume(v)
        if muted && v > 0 { muted = false; SystemVolume.shared.setMuted(false) }
    }

    /// 방해금지는 공개 API가 없다. 단축어 앱에 '방해금지 전환' 단축어가 있으면 그걸 돌리고, 없으면 집중 모드 설정을 연다.
    func toggleFocus() {
        if let n = focusShortcut {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            p.arguments = ["run", n]
            try? p.run()
        } else {
            SettingsPanes.open("com.apple.Focus-Settings.extension")
        }
    }
}

enum SettingsPanes {
    /// (이름, 검색어, 설정 확장 ID) — ID는 /System/Library/ExtensionKit/Extensions에서 확인한 것만 쓴다.
    static let all: [(String, String, String)] = [
        ("Bluetooth", "블루투스 bluetooth 에어팟 airpods", "com.apple.BluetoothSettings"),
        ("네트워크", "네트워크 network wifi 와이파이 wi-fi vpn 인터넷", "com.apple.Network-Settings.extension"),
        ("디스플레이", "디스플레이 display 모니터 해상도 밝기 night shift", "com.apple.Displays-Settings.extension"),
        ("사운드", "사운드 sound 소리 스피커 마이크 볼륨 audio", "com.apple.Sound-Settings.extension"),
        ("배터리", "배터리 battery 전원 power 충전", "com.apple.Battery-Settings.extension"),
        ("알림", "알림 notifications 노티", "com.apple.Notifications-Settings.extension"),
        ("집중 모드", "집중 focus 방해금지 방해 금지 dnd", "com.apple.Focus-Settings.extension"),
        ("키보드", "키보드 keyboard 단축키 입력 소스 한영", "com.apple.Keyboard-Settings.extension"),
        ("트랙패드", "트랙패드 trackpad 제스처", "com.apple.Trackpad-Settings.extension"),
        ("마우스", "마우스 mouse", "com.apple.Mouse-Settings.extension"),
        ("손쉬운 사용", "손쉬운 사용 accessibility 접근성", "com.apple.Accessibility-Settings.extension"),
        ("개인정보 보호 및 보안", "개인정보 보안 privacy security 권한 화면 기록 접근성 권한", "com.apple.settings.PrivacySecurity.extension"),
        ("화면 모드", "화면 모드 appearance 다크 라이트 dark light 강조 색상", "com.apple.Appearance-Settings.extension"),
        ("데스크탑 및 Dock", "데스크탑 dock 독 desktop 미션 컨트롤 스테이지 매니저", "com.apple.Desktop-Settings.extension"),
        ("제어 센터", "제어 센터 control center 메뉴 막대", "com.apple.ControlCenter-Settings.extension"),
        ("잠금 화면", "잠금 화면 lock screen 화면 보호기", "com.apple.Lock-Screen-Settings.extension"),
        ("Touch ID 및 암호", "touch id 지문 암호 password", "com.apple.Touch-ID-Settings.extension"),
        ("인터넷 계정", "인터넷 계정 internet accounts 구글 캘린더 계정", "com.apple.Internet-Accounts-Settings.extension"),
        ("로그인 항목", "로그인 항목 login items 시작 프로그램", "com.apple.LoginItems-Settings.extension"),
        ("공유", "공유 sharing airplay 원격", "com.apple.Sharing-Settings.extension"),
        ("소프트웨어 업데이트", "소프트웨어 업데이트 software update 업뎃", "com.apple.Software-Update-Settings.extension"),
        ("저장 공간", "저장 공간 storage 용량 디스크", "com.apple.settings.Storage"),
        ("날짜 및 시간", "날짜 시간 date time 시계", "com.apple.Date-Time-Settings.extension"),
        ("Spotlight", "spotlight 스포트라이트 검색", "com.apple.Spotlight-Settings.extension"),
        ("Time Machine", "time machine 타임머신 백업", "com.apple.Time-Machine-Settings.extension"),
        ("프린터 및 스캐너", "프린터 스캐너 printer scanner", "com.apple.Print-Scan-Settings.extension"),
    ]

    static func open(_ id: String) {
        openURL("x-apple.systempreferences:" + id)
    }
}

final class SystemStartProvider: StartProvider {
    let id = "system"
    let title = "설정"

    func section(close: @escaping () -> Void) -> AnyView? {
        AnyView(QuickSettingsStrip())
    }

    func search(_ q: String) -> [StartResult] {
        let st = SystemState.shared
        var out: [StartResult] = []
        // "볼륨 30", "vol 30"
        let parts = q.lowercased().split(separator: " ")
        if parts.count == 2, ["볼륨", "vol", "volume", "소리"].contains(String(parts[0])), let n = Int(parts[1]), (0...100).contains(n) {
            out.append(StartResult(id: "sys:vol", title: "볼륨 \(n)%로", subtitle: "빠른 설정", icon: nil, symbol: "speaker.wave.2", score: 900) {
                st.setVolume(Double(n))
            })
        }
        let toggles: [(String, String, String, () -> Void)] = [
            (st.dark ? "라이트 모드로" : "다크 모드로", "다크 모드 dark mode 라이트 light 테마", st.dark ? "sun.max" : "moon", { st.toggleDark() }),
            (st.muted ? "음소거 해제" : "음소거", "음소거 mute 소리 끄기", st.muted ? "speaker.wave.2" : "speaker.slash", { st.toggleMute() }),
            ("방해금지 전환", "방해금지 방해 금지 dnd focus 집중", "moon.zzz", { st.toggleFocus() }),
        ]
        for (t, kw, sym, run) in toggles {
            guard let s = matchScore(t, q) ?? matchScore(kw, q).map({ $0 - 30 }) else { continue }
            out.append(StartResult(id: "sys:" + t, title: t, subtitle: "빠른 설정", icon: nil, symbol: sym, score: s, run: run))
        }
        for (name, kw, pane) in SettingsPanes.all {
            guard let s = matchScore(name, q) ?? matchScore(kw, q).map({ $0 - 40 }) else { continue }
            out.append(StartResult(id: "pane:" + pane, title: name, subtitle: "시스템 설정", icon: nil, symbol: "gearshape", score: s - 10) {
                SettingsPanes.open(pane)
            })
        }
        return out
    }
}

/// 빠른 설정: 카드 없이 유리 조각 셋(검색 줄의 둥근 버튼과 같은 말투).
/// 토글은 둥근 유리 버튼(켜지면 진하게 채움), 음량은 제어 센터처럼 유리 알약이 왼쪽부터 차오르는 슬라이더.
struct QuickSettingsStrip: View {
    @ObservedObject var st = SystemState.shared
    var body: some View {
        HStack(spacing: 8) {
            GlassToggle(symbol: st.dark ? "moon.fill" : "sun.max.fill", on: st.dark,
                        help: st.dark ? "다크 모드 (누르면 라이트)" : "라이트 모드 (누르면 다크)") { st.toggleDark() }
            GlassToggle(symbol: "moon.zzz.fill", on: false,
                        help: st.focusShortcut == nil ? "방해금지 — 단축어 앱에 '방해금지 전환' 단축어를 만들면 바로 켜고 끕니다. 지금은 집중 모드 설정을 엽니다." : "방해금지 전환") {
                st.toggleFocus()
            }
            GlassVolume(st: st)
        }
    }
}

struct GlassToggle: View {
    let symbol: String
    let on: Bool
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .medium))
            .foregroundStyle(on ? Color(nsColor: .windowBackgroundColor) : Color.primary)
            .frame(width: 48, height: 48)
            .background { if on { Circle().fill(Color.primary.opacity(0.85)) } }
            .glassCard(24)
            .scaleEffect(hover ? 1.08 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: hover)
            .animation(.easeOut(duration: 0.15), value: on)
            .contentShape(Circle())
            .alwaysHover { hover = $0 }
            .onTapGesture(perform: action)
            .help(help)
    }
}

struct GlassVolume: View {
    @ObservedObject var st: SystemState
    @State private var drag: Double? = nil
    var body: some View {
        let v = drag ?? (st.muted ? 0 : st.volume)
        GeometryReader { g in
            ZStack(alignment: .leading) {
                // 차오르는 부분: 반투명 흰 유리처럼
                Capsule().fill(Color.primary.opacity(0.16))
                    .frame(width: max(48, g.size.width * v / 100))
                HStack {
                    Image(systemName: st.muted || v == 0 ? "speaker.slash.fill" : v < 34 ? "speaker.wave.1.fill" : v < 67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill")
                        .font(.system(size: 15, weight: .medium)).frame(width: 24)
                        .contentShape(Rectangle())
                        .onTapGesture { st.toggleMute() }
                        .help(st.muted ? "음소거 해제" : "음소거")
                    Spacer()
                    Text("\(Int(v))").font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
            }
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0).onChanged { e in
                let d = min(100, max(0, Double(e.location.x / g.size.width) * 100)).rounded()
                // 끄는 동안에도 바로 적용한다(놓을 때만 적용하면 소리가 늦게 따라왔다). 값이 바뀔 때만 보낸다.
                if d != drag { drag = d; st.setVolume(d) }
            }.onEnded { _ in
                if let d = drag { st.setVolume(d) }
                drag = nil
            })
        }
        .frame(height: 48)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .glassCard(24)
        .help("음량 — 끌어서 조절, 스피커를 누르면 음소거")
    }
}

struct QuickChip: View {
    let symbol: String
    let label: String
    let on: Bool
    var help: String? = nil
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12))
            Text(label).font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .glassLens(on || hover, corner: 17)
        .overlay(Capsule().strokeBorder(Color.primary.opacity(on || hover ? 0 : 0.12)))
        .scaleEffect(hover ? 1.04 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: hover)
        .contentShape(Capsule())
        .alwaysHover { hover = $0 }
        .onTapGesture(perform: action)
        .help(help ?? label)
    }
}

// MARK: 5. 오늘 일정

final class CalendarFeed {
    static let shared = CalendarFeed()
    let store = EKEventStore()

    var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    var undetermined: Bool { EKEventStore.authorizationStatus(for: .event) == .notDetermined }

    func requestAccess() {
        store.requestFullAccessToEvents { _, _ in
            DispatchQueue.main.async { self.reload(); StartLive.shared.bump() }
        }
    }

    /// 뒤에서 받아 둔 오늘 일정. 시작 메뉴는 이것만 읽어서 열 때 EventKit 조회를 기다리지 않는다.
    private var cached: [EKEvent] = []
    private var loading = false
    private var observing = false

    /// 일정을 뒤에서 다시 받는다. 바뀌었을 때만 시작 메뉴를 다시 그린다.
    func reload() {
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in self?.reload() }
        }
        guard authorized, !loading else { return }
        loading = true
        let store = self.store
        DispatchQueue.global(qos: .userInitiated).async {
            let now = Date()
            let end = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now))!
            let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-3 * 3600), end: end, calendars: nil)
            let evs = store.events(matching: pred)
                .filter { !$0.isAllDay && $0.status != .canceled }
                .sorted { $0.startDate < $1.startDate }
            DispatchQueue.main.async {
                func key(_ es: [EKEvent]) -> [String] { es.map { "\($0.calendarItemIdentifier)\($0.startDate.timeIntervalSince1970)\($0.title ?? "")" } }
                let changed = key(evs) != key(self.cached)
                self.cached = evs
                self.loading = false
                if changed { StartLive.shared.bump() }
            }
        }
    }

    /// 지금 진행 중이거나 오늘 남은 일정(종일 일정 제외)
    func upcoming(limit: Int = 3) -> [EKEvent] {
        guard authorized else { return [] }
        let now = Date()
        return Array(cached.filter { $0.endDate > now }.prefix(limit))
    }

    static let meetingPattern = try! NSRegularExpression(
        pattern: #"https://[^\s<>"]*(meet\.google\.com|zoom\.us|teams\.microsoft\.com|teams\.live\.com|webex\.com|whereby\.com|around\.co)[^\s<>"]*"#)

    static func meetingLink(_ e: EKEvent) -> URL? {
        if let u = e.url, meetingPattern.firstMatch(in: u.absoluteString, range: NSRange(u.absoluteString.startIndex..., in: u.absoluteString)) != nil { return u }
        for s in [e.location, e.notes].compactMap({ $0 }) {
            if let m = meetingPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range, in: s) {
                return URL(string: String(s[r]))
            }
        }
        return nil
    }

    static func openCalendarApp() {
        let notion = "/Applications/Notion Calendar.app"
        BarModel.shared.launch(FileManager.default.fileExists(atPath: notion) ? notion : "/System/Applications/Calendar.app")
    }
}

final class CalendarStartProvider: StartProvider {
    let id = "calendar"
    let title = "오늘 일정"

    func section(close: @escaping () -> Void) -> AnyView? {
        let feed = CalendarFeed.shared
        if feed.undetermined {
            return AnyView(StartBlock(title: title) {
                StartRow(result: StartResult(id: "cal:grant", title: "캘린더 연결", subtitle: "다음 회의를 여기에 보여 줍니다. 권한 창이 뜹니다.",
                                             icon: nil, symbol: "calendar.badge.plus", score: 0) { feed.requestAccess() },
                         selected: false, compact: true, close: {})
            })
        }
        let evs = feed.upcoming()
        guard !evs.isEmpty else { return nil }
        return AnyView(StartBlock(title: title) {
            VStack(spacing: 2) {
                ForEach(evs, id: \.calendarItemIdentifier) { e in EventRow(event: e, close: close) }
            }
        })
    }
}

struct EventRow: View {
    let event: EKEvent
    let close: () -> Void
    @State private var hover = false

    var body: some View {
        let now = Date()
        let link = CalendarFeed.meetingLink(event)
        let live = event.startDate <= now
        let mins = Int(event.startDate.timeIntervalSince(now) / 60)
        let when = live ? "진행 중 · \(Int(event.endDate.timeIntervalSince(now) / 60))분 남음"
            : mins < 60 ? "\(mins)분 후" : "\(mins / 60)시간 \(mins % 60)분 후"
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(Color(cgColor: event.calendar.cgColor)).frame(width: 4, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.title ?? "(제목 없음)").font(.system(size: 12.5, weight: live ? .semibold : .regular)).lineLimit(1)
                Text(Self.time.string(from: event.startDate) + "–" + Self.time.string(from: event.endDate) + " · " + when)
                    .font(.system(size: 10.5)).foregroundStyle(live || mins < 10 ? Color.orange : .secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let link {
                Text("참가").font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 12).frame(height: 24)
                    .background(Capsule().fill(Color.accentColor))
                    .foregroundStyle(.white)
                    .contentShape(Capsule())
                    .onTapGesture { close(); NSWorkspace.shared.open(link) }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .glassLens(hover)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture { close(); CalendarFeed.openCalendarApp() }
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}
