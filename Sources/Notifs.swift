import AppKit
import SQLite3
import SwiftUI

// MARK: - 알림 모아보기
// macOS가 받은 알림(배너·알림 센터)을 알림 DB에서 읽어, 고른 앱 것만 앱별로 묶어 바에서 전부 보여 준다.
// 오른쪽 위 배너는 Agua가 막을 수 없다. 시스템 설정 → 알림에서 그 앱의 배너 스타일을 '없음'으로 두면
// 배너는 안 뜨고 DB에는 계속 쌓이므로, 여기서만 보게 된다.
// 예: 알림 앱에 Slack·카카오톡을 넣고 둘 다 배너를 끄면, 새 메시지가 오면 트레이 왼쪽에 "🔔 3" 칩이 뜨고
//     누르면 Slack 2건·카카오톡 1건이 앱별로 묶여 본문 전체가 보인다. 누르면 그 앱이 열리고 읽음이 된다.
//
// DB: ~/Library/Group Containers/group.com.apple.usernoted/db2/db (SQLite, WAL). 전체 디스크 접근 권한이 있어야 읽힌다.
// 표: app(app_id, identifier), record(rec_id, app_id, data=바이너리 plist, delivered_date=2001 기준 초).
// WAL을 쓰는 DB를 다른 프로세스가 열면 잠금·shm 쓰기가 필요하다. 그래서 db·db-wal·db-shm을 임시 폴더로 복사해 연다.

enum NotifPrefs {
    static let enabled = "notifCollect"
    static let apps = "notifApps"           // .app 경로 목록. 비면 전부
    static let readUntil = "notifReadUntil" // 이 시각까지 온 건 모두 읽음(모두 읽음 버튼)
    static let readIDs = "notifReadIDs"     // 하나씩 읽은 rec_id
    static let summarize = "notifSummarize" // 채널별 AI 요약·주의 개수(로컬 codex)
    static let model = "notifSummaryModel"
}

struct AppNotif: Identifiable, Equatable {
    let id: Int64
    let bundle: String
    let title: String
    let subtitle: String
    let body: String
    let date: Date
    var thread = ""          // 알림의 스레드 id(req.thre). 앱이 대화방·채널마다 붙인다
    var route: URL? = nil    // 누르면 갈 곳(알림 안의 딥링크). 없으면 앱만 연다
    var routeApp: URL? = nil // route를 이 앱으로 연다(Parallelly 복제 앱처럼 번들과 다른 앱일 때)
    var uuid = ""            // 알림 센터 항목의 AXIdentifier와 같은 값(record.uuid)
    var slackChannel = ""    // Slack이면 "팀id|채널id"(iden·thre에서 뽑음)
    var slackTS = ""         // Slack 메시지 시각(iden의 넷째 칸). 링크로 그 메시지까지 간다
    var slackThreadTS = ""   // 스레드 답글이면 스레드 시각(iden의 다섯째 칸)

    /// 채널 묶음 키: 앱 + (Slack은 채널 id, 그 밖엔 스레드 id, 없으면 제목)
    var channelKey: String {
        if !slackChannel.isEmpty { return bundle + "|" + slackChannel }
        return bundle + "|" + (thread.isEmpty ? title : thread)
    }
    /// 카드에 보일 채널 이름. Slack은 제목이 워크스페이스라 부제(채널명)를 쓴다.
    var channelName: String {
        if !slackChannel.isEmpty, !subtitle.isEmpty { return subtitle.hasPrefix("#") ? subtitle : "#" + subtitle }
        return title
    }
}

/// 한 앱의 한 채널(대화방·채널·DM)에 온 알림 묶음. 최신 먼저.
struct NotifChannel: Identifiable, Equatable {
    let key: String
    let bundle: String
    var items: [AppNotif]
    var id: String { key }
    var name: String {
        let t = items.first?.channelName ?? ""
        return t.isEmpty ? NotifCenter.appName(bundle) : t
    }
    /// 요약이 이 묶음 기준인지 가르는 값(새 알림이 오거나 읽으면 바뀐다)
    var sig: String { "\(items.first?.id ?? 0)-\(items.count)" }

    static func group(_ list: [AppNotif]) -> [NotifChannel] {
        var order: [String] = []
        var by: [String: NotifChannel] = [:]
        for n in list {
            let k = n.channelKey
            if by[k] == nil { order.append(k); by[k] = NotifChannel(key: k, bundle: n.bundle, items: []) }
            by[k]!.items.append(n)
        }
        return order.map { by[$0]! }
    }
}

final class NotifCenter: ObservableObject {
    static let shared = NotifCenter()

    @Published private(set) var items: [AppNotif] = [] {   // 최근 24시간, 고른 앱만, 최신 먼저
        didSet { if items != oldValue { NotifSummarizer.shared.schedule() } }
    }
    @Published private(set) var permission = true
    @Published private(set) var lastError: String?
    @Published private(set) var readRevision = 0 { didSet { NotifSummarizer.shared.schedule() } }

    /// 검증용으로 `defaults write <번들 ID> notifDBDir <폴더>`를 주면 그 폴더의 db를 읽는다(설정 화면에는 없음)
    static var dir: URL {
        if let o = UserDefaults.standard.string(forKey: "notifDBDir"), !o.isEmpty { return URL(fileURLWithPath: o, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/db2")
    }
    private let queue = DispatchQueue(label: "agua.notifs", qos: .utility)
    private var timer: Timer?
    private var lastStamp: Date?
    private var loading = false

    var enabled: Bool { UserDefaults.standard.object(forKey: NotifPrefs.enabled) as? Bool ?? true }

    func start() {
        guard timer == nil else { return }
        reload(force: true)
        // 3초마다 DB·WAL 수정 시각만 본다(바뀌었을 때만 복사·조회)
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.reload(force: false) }
    }

    /// 고른 앱의 번들 id. 비면 nil(=전부)
    private var filter: Set<String>? {
        let paths = UserDefaults.standard.stringArray(forKey: NotifPrefs.apps) ?? []
        if paths.isEmpty { return nil }
        return Set(paths.compactMap { Bundle(path: $0)?.bundleIdentifier })
    }

    func reload(force: Bool) {
        guard enabled, !loading else { if !enabled { items = [] }; return }
        let fm = FileManager.default
        let db = Self.dir.appendingPathComponent("db"), wal = Self.dir.appendingPathComponent("db-wal")
        let stamp = [db, wal].compactMap { (try? fm.attributesOfItem(atPath: $0.path)[.modificationDate]) as? Date }.max()
        if !force, stamp != nil, stamp == lastStamp { return }
        lastStamp = stamp
        loading = true
        let want = filter
        queue.async { [weak self] in
            let r = Self.read(filter: want)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                switch r {
                case .success(let list):
                    self.permission = true; self.lastError = nil
                    if list != self.items { self.items = list }
                case .failure(let e):
                    self.permission = !e.denied
                    self.lastError = e.message
                    if !self.items.isEmpty { self.items = [] }
                }
            }
        }
    }

    struct ReadError: Error { let message: String; let denied: Bool }

    static func read(filter: Set<String>?) -> Result<[AppNotif], ReadError> {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("agua-notif-db", isDirectory: true)
        try? fm.removeItem(at: tmp)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        for name in ["db", "db-wal", "db-shm"] {
            let src = dir.appendingPathComponent(name)
            do { try fm.copyItem(at: src, to: tmp.appendingPathComponent(name)) }
            catch {
                if name != "db" { continue }   // wal·shm은 없을 수 있다
                let ns = error as NSError
                let denied = ns.code == NSFileReadNoPermissionError || (ns.underlyingErrors.first as NSError?)?.code == 1
                return .failure(ReadError(message: denied ? "전체 디스크 접근 권한이 필요합니다" : "알림 DB를 못 읽었습니다: \(ns.localizedDescription)",
                                          denied: denied || !fm.isReadableFile(atPath: src.path)))
            }
        }
        var h: OpaquePointer?
        guard sqlite3_open_v2(tmp.appendingPathComponent("db").path, &h, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let h else {
            return .failure(ReadError(message: "알림 DB를 열지 못했습니다", denied: false))
        }
        defer { sqlite3_close(h) }
        let since = Date().addingTimeInterval(-86400).timeIntervalSinceReferenceDate
        let sql = """
            SELECT r.rec_id, a.identifier, r.data, r.delivered_date, r.uuid FROM record r JOIN app a ON a.app_id = r.app_id
            WHERE r.delivered_date > \(since) ORDER BY r.delivered_date DESC LIMIT 300
            """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK, let st else {
            // 표 이름이 바뀐 macOS면 여기서 걸린다. 무엇이 있는지 남겨 고칠 수 있게 한다.
            let msg = String(cString: sqlite3_errmsg(h))
            return .failure(ReadError(message: "알림 DB 구조가 예상과 다릅니다: \(msg) (표: \(tables(h).joined(separator: ", ")))", denied: false))
        }
        defer { sqlite3_finalize(st) }
        var out: [AppNotif] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let rid = sqlite3_column_int64(st, 0)
            let bundle = sqlite3_column_text(st, 1).map { String(cString: $0) } ?? ""
            if let f = filter, !f.contains(bundle) { continue }
            guard let blob = sqlite3_column_blob(st, 2) else { continue }
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(st, 2)))
            let date = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(st, 3))
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else { continue }
            let req = ((plist as? [String: Any])?["req"] as? [String: Any]) ?? [:]
            func find(_ k: String) -> String { (req[k] as? String) ?? (Self.dig(plist, k) ?? "") }
            var n = AppNotif(id: rid, bundle: bundle, title: find("titl"), subtitle: find("subt"), body: find("body"), date: date)
            n.thread = (req["thre"] as? String) ?? ""
            if let ub = sqlite3_column_blob(st, 4), sqlite3_column_bytes(st, 4) == 16 {
                let b = Data(bytes: ub, count: 16)
                n.uuid = b.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }.uuidString
            }
            let iden = (req["iden"] as? String) ?? ""
            if bundle.lowercased().contains("slack"), let sc = Self.slackChannel(iden: iden, thread: n.thread) {
                n.slackChannel = sc
                // iden = "T팀|msg|C채널|메시지ts|스레드ts"(스레드 답글일 때만 다섯째 칸)
                let ts = iden.split(separator: "|").map(String.init).filter { $0.range(of: #"^\d{9,}\.\d+$"#, options: .regularExpression) != nil }
                n.slackTS = ts.first ?? ""
                if ts.count > 1, ts[1] != ts[0] { n.slackThreadTS = ts[1] }
            }
            (n.route, n.routeApp) = Self.route(bundle: bundle, req: req, notif: n)
            if Self.dumpRaw {
                var extra = ""
                if let u = req["usda"] as? Data, let inner = try? PropertyListSerialization.propertyList(from: u, format: nil) { extra = "\nUSDA=\(inner)" }
                Self.rawDump[rid] = "\(plist)" + extra
            }
            if n.title.isEmpty && n.body.isEmpty { continue }
            out.append(n)
        }
        return .success(out)
    }

    /// 검증용: 다음 read 때 원본 plist를 문자열로 남긴다(aguactl notifs raw)
    nonisolated(unsafe) static var dumpRaw = false
    nonisolated(unsafe) static var rawDump: [Int64: String] = [:]

    /// plist 안 어딘가의 문자열 키(구조가 조금 달라도 찾게)
    static func dig(_ o: Any, _ key: String) -> String? {
        if let d = o as? [String: Any] {
            if let s = d[key] as? String { return s }
            for v in d.values { if let s = dig(v, key) { return s } }
        } else if let a = o as? [Any] {
            for v in a { if let s = dig(v, key) { return s } }
        }
        return nil
    }

    /// 알림을 눌렀을 때 앱이 가는 곳. 앱마다 알림에 남기는 단서가 달라서 아는 앱은 따로 푼다.
    /// - Slack: iden/thre = "T팀|msg|C채널|ts|스레드ts" → slack://channel?team=&id=
    /// - Parallelly: usda의 profileID·conversationID → 그 프로필 복제 앱으로 claude://resume?session=
    /// - Linear: 제목의 이슈 키(PRO-123) → linear://<워크스페이스>/issue/PRO-123
    /// - 그 밖: userInfo(usda) 안의 앱 딥링크(xxx://), 없으면 https. 제목·본문 글은 보지 않는다(본문 "AJP: …"를 링크로 오인했다).
    static func route(bundle: String, req: [String: Any], notif n: AppNotif) -> (URL?, URL?) {
        let b = bundle.lowercased()
        if !n.slackChannel.isEmpty {
            let p = n.slackChannel.split(separator: "|")
            // 메시지·스레드 시각을 붙여 그 메시지(스레드 답글이면 그 스레드)까지 간다
            var u = "slack://channel?team=\(p[0])&id=\(p[1])"
            if !n.slackTS.isEmpty { u += "&message=\(n.slackTS)" }
            if !n.slackThreadTS.isEmpty { u += "&thread_ts=\(n.slackThreadTS)" }
            return (URL(string: u), nil)
        }
        let info = userInfo(req["usda"])
        if !Parallelly.bundle.isEmpty, b == Parallelly.bundle, let r = parallellyRoute(info) { return r }
        if b == "com.linear", let r = n.title.range(of: "^[A-Z][A-Z0-9]*-[0-9]+", options: .regularExpression) {
            let ws = UserDefaults.standard.string(forKey: "notifLinearWorkspace") ?? UserDefaults.standard.string(forKey: "startLinearWorkspace") ?? ""
            if !ws.isEmpty { return (URL(string: "linear://\(ws)/issue/\(n.title[r])"), nil) }
        }
        var strs: [String] = []
        collect(info ?? req["usda"] as Any, into: &strs, depth: 0)
        for k in ["targ", "url", "link"] { if let v = req[k] as? String { strs.append(v) } }
        let urls = strs.compactMap { s -> URL? in
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count < 2000, t.range(of: "^[A-Za-z][A-Za-z0-9+.-]{2,}://\\S+$", options: .regularExpression) != nil else { return nil }
            return URL(string: t)
        }
        if let app = urls.first(where: { !["http", "https", "file", "data", "x-apple"].contains($0.scheme!.lowercased()) }) { return (app, nil) }
        return (urls.first { ["http", "https"].contains($0.scheme!.lowercased()) }, nil)
    }

    /// Slack 알림의 "팀id|채널id". iden이 "T…|msg|C…|ts|…" 또는 "T…|saved|C…-ts|…" 꼴이다.
    static func slackChannel(iden: String, thread: String) -> String? {
        for s in [thread, iden] {
            let parts = s.split(separator: "|").map(String.init)
            guard let team = parts.first(where: { $0.range(of: "^T[A-Z0-9]{6,}$", options: .regularExpression) != nil }) else { continue }
            for p in parts.dropFirst() {
                let c = String(p.split(separator: "-").first ?? "")
                if c.range(of: "^[CDG][A-Z0-9]{6,}$", options: .regularExpression) != nil { return team + "|" + c }
            }
        }
        return nil
    }

    /// usda(앱이 붙인 userInfo)를 푼다. 대개 NSKeyedArchiver로 싼 사전이고, 그냥 plist일 때도 있다.
    static func userInfo(_ o: Any?) -> [String: Any]? {
        guard let data = o as? Data else { return nil }
        if let u = try? NSKeyedUnarchiver(forReadingFrom: data) {
            u.requiresSecureCoding = false
            defer { u.finishDecoding() }
            if let d = u.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? [String: Any] { return d }
        }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// Parallelly 알림: 알림을 누르면 Parallelly가 하는 일(복제 앱으로 claude://resume)을 그대로 한다.
    static func parallellyRoute(_ info: [String: Any]?) -> (URL?, URL?)? {
        guard let info, let pid = info["profileID"] as? String else { return nil }
        let d = UserDefaults(suiteName: Parallelly.bundle)
        guard let raw = d?.data(forKey: "parallelly.profiles.v1"),
              let list = try? JSONSerialization.jsonObject(with: raw) as? [[String: Any]],
              let prof = list.first(where: { ($0["id"] as? String) == pid }),
              let clone = prof["clonePath"] as? String, FileManager.default.fileExists(atPath: clone) else { return nil }
        let app = URL(fileURLWithPath: clone)
        let conv = info["conversationID"] as? String ?? ""
        if (info["provider"] as? String) == "claude", !conv.isEmpty,
           let u = URL(string: "claude://resume?session=\(conv.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? conv)") {
            return (u, app)
        }
        return (nil, app)   // 대화를 못 짚으면 그 프로필 앱만 연다
    }

    /// plist 안의 문자열을 모두 모은다. userInfo는 Data(plist)로 한 번 더 싸여 있을 수 있어 풀어서 본다.
    static func collect(_ o: Any, into out: inout [String], depth: Int) {
        guard depth < 6 else { return }
        if let s = o as? String { out.append(s) }
        else if let d = o as? [String: Any] { for v in d.values { collect(v, into: &out, depth: depth + 1) } }
        else if let a = o as? [Any] { for v in a { collect(v, into: &out, depth: depth + 1) } }
        else if let data = o as? Data, data.count < 200_000,
                let inner = try? PropertyListSerialization.propertyList(from: data, format: nil) { collect(inner, into: &out, depth: depth + 1) }
    }

    static func tables(_ h: OpaquePointer) -> [String] {
        var st: OpaquePointer?
        var out: [String] = []
        if sqlite3_prepare_v2(h, "SELECT name FROM sqlite_master WHERE type='table'", -1, &st, nil) == SQLITE_OK {
            while sqlite3_step(st) == SQLITE_ROW { if let t = sqlite3_column_text(st, 0) { out.append(String(cString: t)) } }
        }
        sqlite3_finalize(st)
        return out
    }

    // MARK: 읽음

    private var readUntil: Double { UserDefaults.standard.double(forKey: NotifPrefs.readUntil) }
    private var readIDs: Set<Int64> { Set((UserDefaults.standard.array(forKey: NotifPrefs.readIDs) as? [NSNumber] ?? []).map(\.int64Value)) }

    func isRead(_ n: AppNotif) -> Bool { n.date.timeIntervalSince1970 <= readUntil || readIDs.contains(n.id) }
    /// 안 읽었고 음소거가 아닌 것(칩·요약 대상)
    var unread: [AppNotif] { _ = readRevision; return items.filter { !isRead($0) && !NotifMute.shared.isMuted($0) } }
    func bumpRevision() { readRevision += 1 }

    func markRead(_ n: AppNotif) {
        var s = readIDs
        s.insert(n.id)
        let keep = Set(items.map(\.id))   // 24시간 밖으로 나간 건 지운다
        UserDefaults.standard.set(Array(s.intersection(keep)).map { NSNumber(value: $0) }, forKey: NotifPrefs.readIDs)
        readRevision += 1
    }

    // MARK: 치우기(밀어서)

    static let dismissedKey = "notifDismissedIDs"
    private(set) var dismissed: Set<Int64> = Set((UserDefaults.standard.array(forKey: "notifDismissedIDs") as? [NSNumber] ?? []).map(\.int64Value))
    func isDismissed(_ n: AppNotif) -> Bool { dismissed.contains(n.id) }

    /// 밀어서 치운 알림: 읽음으로 하고 패널에서 뺀다('읽은 것도'를 켜도 안 보인다)
    /// Agua에서 치우거나 읽은 알림을 macOS 알림 센터에서도 닫는다(양쪽 맞추기)
    func closeInNC(_ ns: [AppNotif]) {
        let ns = ns.filter { !$0.uuid.isEmpty }
        guard !ns.isEmpty else { return }
        NCPress.close(uuids: ns.map(\.uuid), appNames: Set(ns.map { Self.appName($0.bundle) }))
    }

    func dismiss(_ ns: [AppNotif]) {
        closeInNC(ns)
        for ch in NotifChannel.group(ns) { NotifPrior.shared.record(.dismiss, channel: ch.key, bundle: ch.bundle) }
        for n in ns { dismissed.insert(n.id) }
        dismissed.formIntersection(Set(items.map(\.id)))   // 24시간 밖으로 나간 건 잊는다
        UserDefaults.standard.set(Array(dismissed).map { NSNumber(value: $0) }, forKey: Self.dismissedKey)
        var s = readIDs
        for n in ns { s.insert(n.id) }
        UserDefaults.standard.set(Array(s.intersection(Set(items.map(\.id)))).map { NSNumber(value: $0) }, forKey: NotifPrefs.readIDs)
        readRevision += 1
    }

    /// 다른 경로(원래 앱에서 봄·에이전트 세션을 봄)로 읽은 것을 한꺼번에 읽음으로
    func markRead(ids: Set<Int64>) {
        guard !ids.isEmpty else { return }
        closeInNC(items.filter { ids.contains($0.id) && !isRead($0) })
        var s = readIDs
        s.formUnion(ids)
        UserDefaults.standard.set(Array(s.intersection(Set(items.map(\.id)))).map { NSNumber(value: $0) }, forKey: NotifPrefs.readIDs)
        readRevision += 1
    }

    func markAllRead() {
        closeInNC(unread)
        for ch in unreadChannels { NotifPrior.shared.record(.bulkRead, channel: ch.key, bundle: ch.bundle) }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: NotifPrefs.readUntil)
        UserDefaults.standard.removeObject(forKey: NotifPrefs.readIDs)
        readRevision += 1
    }

    /// 안 읽은 알림을 채널별로(최신 채널 먼저)
    var unreadChannels: [NotifChannel] { NotifChannel.group(unread) }

    func markRead(_ ch: NotifChannel) {
        closeInNC(ch.items.filter { !isRead($0) })
        var s = readIDs
        for n in ch.items { s.insert(n.id) }
        let keep = Set(items.map(\.id))
        UserDefaults.standard.set(Array(s.intersection(keep)).map { NSNumber(value: $0) }, forKey: NotifPrefs.readIDs)
        readRevision += 1
    }

    /// 알림을 누르면: 알림 안의 딥링크로 가고(없으면 앱만 연다) 읽음으로
    func open(_ n: AppNotif) {
        NotifPrior.shared.record(.open, channel: n.channelKey, bundle: n.bundle)
        markRead(n)
        // 에이전트 알림이면 그 세션도 '봤다'로(⌥Esc 대기 순회에서 빠진다)
        if let sess = ReadSync.session(for: n) { WaitCycle.shared.markSeen(sess) }
        // 알림 센터에 원래 알림이 남아 있으면 그걸 대신 눌러 앱이 원래 가던 곳으로 보낸다. 없으면 아래 딥링크로.
        // 순서: ① 알림 센터의 원래 알림을 대신 누름(OS와 똑같이 감) ② 카톡이면 대화방을 직접 엶 ③ 딥링크(Slack은 메시지·스레드까지)
        let name = Self.appName(n.bundle)
        let label = "\(name) \(n.channelName.prefix(20))"
        DispatchQueue.global(qos: .userInitiated).async {
            if NCPress.enabled, !n.uuid.isEmpty, NCPress.press(uuid: n.uuid, appName: name) {
                DispatchQueue.main.async { self.noteOpen("\(label) → 알림 센터 누름") }; return
            }
            if KakaoOpen.isKakao(n.bundle), KakaoOpen.open(room: n.title) {
                DispatchQueue.main.async { self.noteOpen("\(label) → 카톡 대화방") }; return
            }
            DispatchQueue.main.async {
                self.noteOpen("\(label) → 딥링크 \(n.route?.absoluteString.prefix(90) ?? "없음(앱만)")")
                self.openByRoute(n)
            }
        }
    }

    /// 최근 알림 열기 경로(aguactl notifs의 openLog). '눌렀는데 엉뚱한 데로 간다'를 바로 가르려고 남긴다.
    private(set) var openLog: [String] = []
    func noteOpen(_ s: String) {
        openLog.append("\(Date().formatted(date: .omitted, time: .standard)) \(s)")
        if openLog.count > 30 { openLog.removeFirst(openLog.count - 30) }
    }

    /// 알림에 남은 단서(딥링크)로 연다
    func openByRoute(_ n: AppNotif) {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        // macOS 14+ 활성화는 협조형이라, 앞에 있지 않은 Agua가 열면 앱이 링크는 받아도 뒤에 머문다.
        // 그래서 열고 나면 그 앱을 직접 앞으로 올린다.
        let done: (NSRunningApplication?, Error?) -> Void = { app, _ in
            DispatchQueue.main.async { Self.bringFront(app ?? NSRunningApplication.runningApplications(withBundleIdentifier: n.bundle).first) }
        }
        if let app = n.routeApp {
            if let r = n.route { NSWorkspace.shared.open([r], withApplicationAt: app, configuration: cfg, completionHandler: done) }
            else { NSWorkspace.shared.openApplication(at: app, configuration: cfg, completionHandler: done) }
            return
        }
        if let r = n.route, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: n.bundle),
           !["http", "https"].contains(r.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open([r], withApplicationAt: app, configuration: cfg, completionHandler: done)
            return
        }
        if let r = n.route {
            // 웹 링크는 기본 브라우저가 받는다
            let browser = NSWorkspace.shared.urlForApplication(toOpen: r)
            if let browser { NSWorkspace.shared.open([r], withApplicationAt: browser, configuration: cfg, completionHandler: done) }
            else { NSWorkspace.shared.open(r) }
            return
        }
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: n.bundle) {
            NSWorkspace.shared.openApplication(at: u, configuration: cfg, completionHandler: done)
        }
    }

    /// 다른 앱을 맨 앞으로(바에서 창을 고를 때와 같은 강제 방식). 링크를 처리하느라 창이 늦게 뜨는 앱이 있어 한 번 더 시도한다.
    static func bringFront(_ app: NSRunningApplication?) {
        guard let app else { return }
        func go() {
            if app.isHidden { app.unhide() }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            app.activate(options: [])
        }
        go()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier { go() }
        }
    }

    static func appName(_ bundle: String) -> String {
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return bundle }
        return FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
    }
    static func appIcon(_ bundle: String) -> NSImage {
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return NSImage(systemSymbolName: "app", accessibilityDescription: nil)! }
        return NSWorkspace.shared.icon(forFile: u.path)
    }

    static func json(_ n: AppNotif) -> [String: Any] {
        ["id": n.id, "app": n.bundle, "title": n.title, "subtitle": n.subtitle, "body": n.body,
         "date": n.date.timeIntervalSince1970, "read": shared.isRead(n), "thread": n.thread, "uuid": n.uuid,
         "route": n.route?.absoluteString ?? NSNull(), "routeApp": n.routeApp?.lastPathComponent ?? NSNull()]
    }
}

/// Parallelly(Claude 계정 여러 개를 복제 앱으로 띄우는 도구) 연동. 설정 parallellyBundleID가 비면 끈다.
enum Parallelly {
    static var bundle: String { UserDefaults.standard.string(forKey: "parallellyBundleID") ?? "" }
    static func isClone(_ b: String) -> Bool { !bundle.isEmpty && b.hasPrefix(bundle + ".clone") }
}

// MARK: AI 요약

/// 채널 하나의 AI 요약. sig가 지금 채널의 sig와 같을 때만 '최신'이다.
struct NotifSummary: Codable, Equatable {
    let sig: String
    let summary: String
    let attention: Int
    let at: Double
}

/// 안 읽은 알림을 채널별로 로컬 codex(`codex exec`)에 보내 한두 문장 요약과 '내가 손대야 할 메시지 수'를 받는다.
/// 예: Slack #product-main에 리뷰 요청 1건·잡담 2건이 오면 → "지수가 금요일 배포 전 로그인 PR 리뷰 요청", 주의 1.
/// 알림이 바뀌면 3초 기다렸다가(연달아 오는 알림을 한 번에) 바뀐 채널만 다시 묻는다. 한 번에 한 호출, 최대 12채널.
/// 결과는 support/notif-summary.json에 남겨 다시 켜도 바로 보인다.
final class NotifSummarizer: ObservableObject {
    static let shared = NotifSummarizer()
    static let file = WidgetHost.supportDir.appendingPathComponent("notif-summary.json")

    @Published private(set) var cache: [String: NotifSummary] = [:]
    @Published private(set) var running: Set<String> = []
    @Published private(set) var lastError: String?
    private var pending: DispatchWorkItem?
    private var busy = false
    private var again = false

    var enabled: Bool { UserDefaults.standard.object(forKey: NotifPrefs.summarize) as? Bool ?? true }
    var model: String {
        let m = UserDefaults.standard.string(forKey: NotifPrefs.model) ?? ""
        return m.isEmpty ? "gpt-6.2-sol" : m
    }

    init() {
        if let d = try? Data(contentsOf: Self.file), let c = try? JSONDecoder().decode([String: NotifSummary].self, from: d) { cache = c }
    }

    /// 채널의 요약(오래된 것이어도 돌려준다)과 그게 최신인지
    func summary(_ ch: NotifChannel) -> (NotifSummary, fresh: Bool)? {
        guard let s = cache[ch.key] else { return nil }
        // 저장은 AI가 준 값 그대로, 보여 줄 때 내 습관으로 보정한다
        let adj = NotifPrior.shared.adjust(attention: s.attention, channel: ch.key, bundle: ch.bundle,
                                           unread: ch.items.filter { !NotifCenter.shared.isRead($0) }.count)
        return (NotifSummary(sig: s.sig, summary: s.summary, attention: adj, at: s.at), s.sig == ch.sig)
    }

    private var lastRun = Date.distantPast
    private var dueAt: Date?
    /// 알림이 올 때마다 돌리지 않고 모아서 한 번에 돌린다: 첫 변화 뒤 20초 동안 쌓고, 직전 실행과는 최소 60초 띄운다.
    /// 이미 잡힌 실행이 더 이르면 그대로 두고(새 알림이 와도 미루지 않는다), 패널을 열 때처럼 짧은 delay는 간격 제한 없이 당긴다.
    func schedule(delay: Double = 20) {
        guard enabled else { return }
        var due = Date().addingTimeInterval(delay)
        if delay > 1 { due = max(due, lastRun.addingTimeInterval(60)) }
        if let d = dueAt, d <= due { return }
        pending?.cancel()
        dueAt = due
        let w = DispatchWorkItem { [weak self] in self?.dueAt = nil; self?.refresh() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due.timeIntervalSinceNow), execute: w)
    }

    func refresh(force: Bool = false) {
        guard enabled else { return }
        if busy { again = true; return }
        let chans = NotifCenter.shared.unreadChannels
        let need = Array(chans.filter { force || cache[$0.key]?.sig != $0.sig }.prefix(24))
        guard !need.isEmpty, let codex = Self.codexPath else {
            if Self.codexPath == nil { lastError = "codex CLI를 찾지 못했습니다" }
            return
        }
        busy = true
        lastRun = Date()
        running = Set(need.map(\.key))
        let model = self.model
        DispatchQueue.global(qos: .utility).async {
            let r = Self.run(codex: codex, model: model, channels: need)
            DispatchQueue.main.async {
                self.busy = false
                self.running = []
                switch r {
                case .success(let got):
                    self.lastError = nil
                    let now = Date().timeIntervalSince1970
                    let sig = Dictionary(uniqueKeysWithValues: need.map { ($0.key, $0) })
                    for g in got {
                        guard let ch = sig[g.key] else { continue }
                        self.cache[g.key] = NotifSummary(sig: ch.sig, summary: g.summary,
                                                         attention: max(0, min(g.attention, ch.items.count)), at: now)
                    }
                    // 하루 지난 요약은 버린다
                    self.cache = self.cache.filter { now - $0.value.at < 86400 }
                    if let d = try? JSONEncoder().encode(self.cache) { try? d.write(to: Self.file) }
                case .failure(let e):
                    self.lastError = e.message
                }
                if self.again { self.again = false; self.schedule() }
            }
        }
    }

    static var codexPath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Got: Decodable { let key: String; let summary: String; let attention: Int }
    struct RunError: Error { let message: String }

    static let prompt = """
    너는 이 맥 사용자의 알림 비서다. 아래 JSON은 앱·채널별로 묶은 안 읽은 알림이다(채널 안은 최신 먼저). \
    파일을 읽거나 명령을 실행하지 말고 이 입력만 보고 답한다.
    채널마다:
    - summary: 무슨 일인지 한국어 한두 문장, 80자 이내. 누가 무엇을 원하는지, 마감·시각이 있으면 넣는다. 메시지를 그대로 옮기지 말고 요약한다.
    - attention: 사용자가 직접 읽고 답하거나 행동해야 할 메시지 수. 사용자에게 묻거나 부탁·리뷰·승인·결정을 요청한 것, 사용자를 멘션한 것, \
    일정 변경·마감, 가족·지인의 직접 연락은 센다. 단순 공지, 봇·자동 알림, 광고, 남들끼리 나눈 대화는 세지 않는다. messages 수를 넘지 않는다.
    채널마다 habit은 사용자가 이 채널 알림을 실제로 다뤄 온 습관이다. 애매한 메시지는 habit을 따라 '대개 안 보고 치움'이면 세지 말고, \
    '자주 열어 봄'이면 센다. 다만 사용자에게 직접 묻거나 멘션한 것은 habit과 상관없이 센다.
    key는 입력 값을 그대로 돌려준다. JSON만 출력한다.
    입력:
    """

    static func run(codex: String, model: String, channels: [NotifChannel]) -> Result<[Got], RunError> {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("agua-notif-ai-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let tf = DateFormatter(); tf.dateFormat = "HH:mm"
        let input: [[String: Any]] = channels.map { ch in
            ["key": ch.key, "app": NotifCenter.appName(ch.bundle), "channel": ch.name,
             "habit": NotifPrior.shared.habit(channel: ch.key, bundle: ch.bundle),
             "messages": ch.items.prefix(15).map { n -> [String: String] in
                 ["time": tf.string(from: n.date), "from": n.subtitle.isEmpty ? n.title : n.subtitle,
                  "text": String(n.body.prefix(400))]
             }]
        }
        guard let inData = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
              let inText = String(data: inData, encoding: .utf8) else { return .failure(RunError(message: "입력을 만들지 못했습니다")) }
        let schema = """
        {"type":"object","additionalProperties":false,"required":["channels"],"properties":{"channels":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["key","summary","attention"],"properties":{"key":{"type":"string"},"summary":{"type":"string"},"attention":{"type":"integer"}}}}}}
        """
        let schemaURL = dir.appendingPathComponent("schema.json"), out = dir.appendingPathComponent("out.json")
        try? schema.write(to: schemaURL, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: codex)
        p.arguments = ["exec", "-m", model, "-c", "model_reasoning_effort=low", "-s", "read-only", "--skip-git-repo-check",
                       "--ephemeral", "-C", dir.path, "--output-schema", schemaURL.path, "-o", out.path, prompt + inText]
        var env = ProcessInfo.processInfo.environment
        let home = fm.homeDirectoryForCurrentUser.path
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let log = dir.appendingPathComponent("log.txt")
        fm.createFile(atPath: log.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: log) { p.standardOutput = h; p.standardError = h }
        do { try p.run() } catch { return .failure(RunError(message: "codex 실행 실패: \(error.localizedDescription)")) }
        let deadline = Date().addingTimeInterval(120)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if p.isRunning { p.terminate(); return .failure(RunError(message: "codex가 120초 안에 끝나지 않았습니다")) }
        struct Wrap: Decodable { let channels: [Got] }
        guard let d = try? Data(contentsOf: out), let w = try? JSONDecoder().decode(Wrap.self, from: d) else {
            let tail = (try? String(contentsOf: log, encoding: .utf8)).map { String($0.suffix(300)) } ?? ""
            return .failure(RunError(message: "codex 결과를 못 읽었습니다(exit \(p.terminationStatus)) \(tail)"))
        }
        return .success(w.channels)
    }
}

// MARK: 칩

/// 트레이 옆 알림 칩: 안 읽은 알림이 있을 때만. 앱 아이콘마다 '내가 손대야 할 것' 개수를 단다.
/// 주황 배지 = AI가 센 주의 개수, 회색 배지 = 아직 요약 전이라 안 읽은 개수, 배지 없음(흐림) = 읽기만 하면 되는 것.
struct NotifChip: View {
    @ObservedObject var nc = NotifCenter.shared
    @ObservedObject var ai = NotifSummarizer.shared
    @ObservedObject var prior = NotifPrior.shared
    @ObservedObject var mute = NotifMute.shared

    struct AppCount { let bundle: String; let unread: Int; let attention: Int; let known: Bool }

    var apps: [AppCount] {
        var order: [String] = []
        var by: [String: (Int, Int, Bool)] = [:]
        for ch in nc.unreadChannels {
            if by[ch.bundle] == nil { order.append(ch.bundle); by[ch.bundle] = (0, 0, true) }
            let s = ai.summary(ch)
            by[ch.bundle]!.0 += ch.items.count
            by[ch.bundle]!.1 += s?.0.attention ?? 0
            if s == nil || !(s!.fresh) { by[ch.bundle]!.2 = false }
        }
        // 앱 순서도 우선순위(그 앱에서 가장 높은 채널)로
        var best: [String: Double] = [:]
        for ch in nc.unreadChannels {
            let pr = NotifPrior.shared.priority(ch, attention: ai.summary(ch)?.0.attention ?? 0)
            best[ch.bundle] = max(best[ch.bundle] ?? -1, pr)
        }
        order.sort { (best[$0] ?? 0) > (best[$1] ?? 0) }
        return order.map { AppCount(bundle: $0, unread: by[$0]!.0, attention: by[$0]!.1, known: by[$0]!.2) }
    }

    var body: some View {
        let list = apps
        if !list.isEmpty {
            // 한 알약 안에 앱 아이콘을 나란히 두고 숫자는 아이콘 모서리 배지로 단다(앱마다 따로 누른다).
            // 앱마다 알약을 따로 띄우면 5개에 약 320pt라 작은 화면에서 앱 알약과 겹쳤다.
            ChipShell(tint: .orange) {
                HStack(spacing: 9) {
                    ForEach(list.prefix(3), id: \.bundle) { a in NotifAppIcon(a: a, aiOn: ai.enabled) }
                    if list.count > 3 { NotifMoreIcon(rest: Array(list.dropFirst(3))) }
                }
            }
        }
    }
}

/// 알약 속 앱 아이콘 하나: 주황 배지 = AI가 센 '내가 손대야 할 것', 회색 배지 = 아직 요약 전이라 안 읽은 개수
struct NotifAppIcon: View {
    let a: NotifChip.AppCount
    let aiOn: Bool
    @State private var frame = CGRect.zero
    @State private var hover = false

    var body: some View {
        let attention = a.attention > 0
        let showCount = attention || !a.known || !aiOn
        Image(nsImage: NotifCenter.appIcon(a.bundle)).resizable().frame(width: 20, height: 20)
            .opacity(showCount ? 1 : 0.55)
            .overlay(alignment: .topTrailing) {
                if showCount {
                    Text("\(attention ? a.attention : a.unread)").monospacedDigit()
                        .font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
                        .background(Capsule().fill(attention ? Color.orange : Color(white: 0.45)))
                        .overlay(Capsule().stroke(Color.black.opacity(0.25), lineWidth: 0.5))
                        .fixedSize()
                        .offset(x: 7, y: -6)
                }
            }
            .scaleEffect(hover ? 1.1 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hover)
            .contentShape(Rectangle())
            .alwaysHover { hover = $0 }
            .background(GeometryReader { g in
                Color.clear.onAppear { frame = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in frame = f }
            })
            .onTapGesture { NotifPanelHost.toggle(from: frame, app: a.bundle) }
            .help("\(NotifCenter.appName(a.bundle)) — 주의 \(a.attention) · 안 읽음 \(a.unread)")
            .contextMenu {
                Button("모두 읽음") {
                    for ch in NotifCenter.shared.unreadChannels where ch.bundle == a.bundle {
                        NotifPrior.shared.record(.bulkRead, channel: ch.key, bundle: ch.bundle); NotifCenter.shared.markRead(ch)
                    }
                }
                MuteMenu(title: "\(NotifCenter.appName(a.bundle)) 음소거") { NotifMute.shared.muteApp(a.bundle, $0) }
            }
    }
}

/// 넷째 앱부터는 "+N"으로 묶는다. 누르면 전체 알림 패널.
struct NotifMoreIcon: View {
    let rest: [NotifChip.AppCount]
    @State private var frame = CGRect.zero

    var body: some View {
        let attention = rest.reduce(0) { $0 + $1.attention }
        Text("+\(rest.count)").monospacedDigit()
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(attention > 0 ? Color.orange : Color.white.opacity(0.7))
            .contentShape(Rectangle())
            .background(GeometryReader { g in
                Color.clear.onAppear { frame = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in frame = f }
            })
            .onTapGesture { NotifPanelHost.toggle(from: frame) }
            .help(rest.map { "\(NotifCenter.appName($0.bundle)) 주의 \($0.attention)" }.joined(separator: " · "))
    }
}

// MARK: 패널

/// 패널이 지금 어느 채널을 펼쳐 보고 있는지(aguactl로도 고를 수 있게 밖에 둔다)
final class NotifPanelState: ObservableObject {
    static let shared = NotifPanelState()
    @Published var selected: String?
    @Published var showRead = false
    @Published var app: String?   // 이 앱 알림만(nil이면 전부)
    @Published var collapseTick = 0   // 펼친 채널을 '접기'처럼 모았다가 닫으라는 신호(aguactl channel: 용)
}

enum NotifPanelHost {
    static var panel: GlassPanel?
    static var closedAt = Date.distantPast
    static var closedApp: String?
    /// 창은 투명하다. 카드마다 따로 유리를 깔고, 아래(바 쪽)부터 쌓는다.
    static let size = NSSize(width: 400, height: 780)

    /// 마지막으로 닫힌 패널을 닫은 클릭 번호(GlassPanel.closeClick)
    static var closedClick: Int?
    /// 최근 열기 요청과 판단(aguactl notifs의 panelLog). '눌렀는데 안 뜬다'를 다음에 바로 가르려고 남긴다.
    static var log: [String] = []
    static func note(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        log.append("\(f.string(from: Date())) \(s)"); if log.count > 40 { log.removeFirst(log.count - 40) }
    }

    static func toggle(from frame: CGRect, channel: String? = nil, app: String? = nil) {
        PreviewController.shared.hide()
        let st = NotifPanelState.shared
        // 이 요청이 마우스 클릭(탭은 mouseUp에서 불린다)이면 그 번호. mouseDown과 mouseUp은 eventNumber가 같다.
        let ev = NSApp.currentEvent
        let click: Int? = (ev?.type == .leftMouseUp) ? ev?.eventNumber : nil
        let tag = "app=\(app ?? "all") ch=\(channel ?? "-") click=\(click.map(String.init) ?? "-")"
        // 닫히는 중인 패널은 닫힌 것으로 본다. 열린 패널 밖(다른 앱 알약 등)을 누르면 바깥 클릭 감시가 먼저 닫기를 시작한다.
        if let p = panel, p.closing {
            // 닫힘 완료 콜백이 안 와서 1초 넘게 '닫히는 중'으로 남은 패널은 치우고 새로 연다(예전엔 그 알약이 영영 안 열렸다)
            if let t = p.closingSince, Date().timeIntervalSince(t) > 1 {
                note("\(tag) → 멈춘 패널 치움"); p.orderOut(nil); panel = nil
            } else if app == st.app, channel == nil, click == nil || click == p.closeClick {
                note("\(tag) → 같은 알약 클릭이라 닫기"); return
            } else {
                panel = nil   // 다른 알약이거나 다른 클릭이면 닫히는 건 두고 새로 연다
            }
        }
        if let p = panel, p.isVisible {
            // channel이 주어지면 닫지 않고 그 채널로(빈 문자열이면 개요로) 바꾼다
            if let channel {
                if channel.isEmpty, st.selected != nil { st.collapseTick += 1 } else { st.selected = channel.isEmpty ? nil : channel }
                return
            }
            // 다른 앱 알약을 누르면 닫지 않고 그 앱으로 바꾼다
            if app != st.app { note("\(tag) → 열린 패널을 이 앱으로"); st.app = app; st.selected = nil; return }
            note("\(tag) → 닫기"); p.dismiss(); return
        }
        // 이 클릭이 방금 패널을 닫은 바로 그 클릭이면(닫힘 애니메이션이 mouseUp보다 먼저 끝난 경우) 다시 열지 않는다.
        // 예전엔 '0.3초 안에 같은 앱 패널이 닫혔으면'으로 갈랐는데, 다른 곳을 눌러 닫자마자 알약을 누르면 그 클릭이 먹혔다.
        if closedApp == app, let click, click == closedClick { note("\(tag) → 닫은 클릭이라 무시"); return }
        if click == nil, Date().timeIntervalSince(closedAt) < 0.3, closedApp == app { note("\(tag) → 방금 닫혀 무시"); return }
        note("\(tag) → 열기")
        st.app = app
        st.selected = (channel?.isEmpty ?? true) ? nil : channel
        let p = GlassPanel(NotifPanel(), size: size, corner: 22, bare: true)
        p.onClose = { [weak p] in
            // 이미 새 패널로 바뀌었으면 건드리지 않는다
            guard panel === p else { return }
            closedAt = Date(); closedApp = NotifPanelState.shared.app; closedClick = p?.closeClick; panel = nil
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let midX = frame == .zero ? screen.frame.maxX - size.width / 2 - 20 : screen.frame.minX + frame.midX
        let x = min(max(midX - size.width / 2, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        p.present(at: NSRect(x: x, y: screen.frame.minY + AppDelegate.barHeight + 4, width: size.width, height: size.height))
        panel = p
        NotifSummarizer.shared.schedule(delay: 0.2)
    }
}

private struct NotifOverviewHKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct NotifDetailHKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 맥 알림 센터처럼 한 장짜리 패널 없이 카드마다 유리가 따로 뜬다.
/// 개요: 채널마다 카드 더미 하나(맨 앞 카드에 AI 요약, 알림이 여럿이면 뒤로 1~2장이 비친다).
/// 더미를 누르면 그 채널의 알림이 카드 한 장씩 펼쳐지고, 알림 카드를 누르면 시스템 알림을 누른 것처럼 그 대화로 간다.
struct NotifPanel: View {
    @ObservedObject var nc = NotifCenter.shared
    @ObservedObject var ai = NotifSummarizer.shared
    @ObservedObject var st = NotifPanelState.shared
    @ObservedObject var prior = NotifPrior.shared
    @ObservedObject var mute = NotifMute.shared
    @Namespace private var ns
    /// 개요에서 각 더미의 위쪽 y(스크롤 내용 기준). 펼침 화면을 누른 더미 자리에서 시작하게 쓴다.
    @State private var stackY: [String: CGFloat] = [:]
    /// 개요·펼침 내용 높이. 패널은 바 위로 780pt 높이로 뜨므로, 내용이 적으면 그만큼 위를 비워 카드가 바 바로 위에 붙게 한다.
    @State private var overviewH: CGFloat = 0
    @State private var detailH: CGFloat = 0
    /// 개요일 때 비운 위쪽 높이. 더미를 펼칠 때 이 값을 유지해야 누른 더미 자리에서 펼쳐진다.
    @State private var overviewInset: CGFloat = 0

    /// 내용 위에 비울 높이: 개요는 바에 붙도록, 펼침은 개요 때 자리를 지키되 넘치면 그만큼 위로 올린다
    func topInset(_ panelH: CGFloat) -> CGFloat {
        let pad: CGFloat = 24   // 위아래 padding 12씩
        guard st.selected != nil else { return max(0, panelH - overviewH - pad) }
        guard detailH > 0 else { return overviewInset }   // 펼침 높이를 재기 전에는 개요 자리 그대로
        return max(0, min(overviewInset, panelH - detailH - pad))
    }

    var channels: [NotifChannel] {
        _ = nc.readRevision
        _ = prior.revision; _ = mute.until
        let list = (st.showRead ? nc.items : nc.unread)
            .filter { (st.app == nil || $0.bundle == st.app) && !nc.isDismissed($0) && !NotifMute.shared.isMuted($0) }
        // 최신순이 아니라 우선순위순: AI 주의(내 습관으로 보정) + 내가 실제로 여는 정도 + 최신도
        let chans = NotifChannel.group(list)
        let pr = Dictionary(uniqueKeysWithValues: chans.map { ($0.key, NotifPrior.shared.priority($0, attention: ai.summary($0)?.0.attention ?? 0)) })
        return chans.sorted { pr[$0.key]! > pr[$1.key]! }
    }

    var body: some View {
        GeometryReader { g in
            ScrollView(.vertical, showsIndicators: false) {
                // 개요와 펼침을 겹쳐 둔다(VStack이면 사라지는 개요가 자리를 차지해 펼침 화면이 위에서 시작했다가 떨어진다)
                // 패널은 바 바로 아래에서 내려오니 위에서부터 쌓는다(아래 기준이면 많을 때 맨 위 메뉴가 잘린 채 열렸다)
                ZStack(alignment: .top) {
                    if let key = st.selected {
                        // 위 38pt는 앞 카드 위에 뜨는 '모두 읽음·접기' 자리(개요의 메뉴 알약과 같은 높이라 첫 더미는 제자리에서 펼쳐진다)
                        // 누른 더미가 있던 자리에서 펼친다(맨 위로 끌어올리면 카드가 한참 위로 날아갔다가 펴져 어색했다)
                        VStack(spacing: 10) { NotifChannelDetail(key: key, ns: ns) }.padding(.top, max(38, stackY[key] ?? 38))
                            .background(GeometryReader { h in Color.clear.preference(key: NotifDetailHKey.self, value: h.size.height) })
                            .transition(.opacity)
                    } else {
                        // 다른 더미는 살짝 줄며 흐려지고, 누른 더미의 앞 카드는 matchedGeometry로 요약 카드 자리로 옮겨 간다
                        VStack(spacing: 10) { overview }
                            .background(GeometryReader { h in Color.clear.preference(key: NotifOverviewHKey.self, value: h.size.height) })
                            // 지연 없이 바로 넣어야 matchedGeometry로 앞 카드가 제자리로 미끄러져 돌아간다(지연을 주면 사라졌다 다시 나타난다)
                            .transition(.opacity)
                    }
                }
                .coordinateSpace(name: "notifScroll")
                .onPreferenceChange(NotifStackYKey.self) { y in if st.selected == nil, !y.isEmpty { stackY = y } }
                .onPreferenceChange(NotifOverviewHKey.self) { h in
                    guard st.selected == nil, h > 0 else { return }   // 펼침 중엔 개요가 빠져 0이 온다
                    overviewH = h
                    if st.selected == nil { overviewInset = max(0, g.size.height - h - 24) }
                }
                .onPreferenceChange(NotifDetailHKey.self) { h in detailH = h }
                .padding(.horizontal, 14).padding(.vertical, 12)
                // 알림이 적으면 위를 비워 카드가 바 바로 위에 붙는다(예전엔 위에서부터 쌓아 적을 때 하늘에 떠 있었다)
                .padding(.top, topInset(g.size.height))
                // 창이 투명이라 카드 사이 빈 곳에서는 스크롤·클릭이 뒤 창으로 빠졌다. 카드가 쌓인 범위에만 거의 안 보이는 면을 깐다
                // (패널 전체에 깔면 카드 아래 빈 화면까지 막는다). 이 빈 곳을 누르면 바깥을 누른 것처럼 닫는다.
                .background(Color.white.opacity(0.01).onTapGesture { NotifPanelHost.panel?.dismiss() })
                .frame(minHeight: g.size.height, alignment: .top)
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.86), value: st.selected)
        .onChange(of: st.selected) { _, _ in detailH = 0 }
        .frame(width: NotifPanelHost.size.width, height: NotifPanelHost.size.height)
    }

    @ViewBuilder var overview: some View {
        if !nc.permission {
            NotifInfoCard(symbol: "lock.shield", tint: .orange, title: "전체 디스크 접근 권한이 필요합니다",
                          text: "macOS 알림 기록은 보호된 폴더에 있어서, Agua에 전체 디스크 접근을 허용해야 읽을 수 있습니다. 허용한 뒤 Agua를 다시 켜 주세요.",
                          button: ("시스템 설정 열기", {
                              NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                          }))
        } else if channels.isEmpty {
            NotifInfoCard(symbol: "bell.slash", tint: .secondary, title: "새 알림이 없습니다", text: nc.lastError ?? "", button: nil)
        } else {
            controls
            ForEach(channels) { ch in
                NotifStackCard(ch: ch, sum: ai.summary(ch), running: ai.running.contains(ch.key),
                               aiOn: ai.enabled, read: ch.items.allSatisfy(nc.isRead)) {
                    NotifPrior.shared.record(.expand, channel: ch.key, bundle: ch.bundle); st.selected = ch.key
                }
                    .swipeToDismiss { nc.dismiss(ch.items) }
                    .matchedGeometryEffect(id: ch.key, in: ns)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: NotifStackYKey.self, value: [ch.key: g.frame(in: .named("notifScroll")).minY])
                    })
            }
            if let e = ai.lastError {
                Text("요약 실패: \(e)").font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2)
                    .padding(.horizontal, 12).padding(.vertical, 6).glassCard(14)
            }
        }
    }

    /// 맨 위 작은 유리 알약: 상태와 '읽은 것도'·'모두 읽음'
    var controls: some View {
        HStack(spacing: 10) {
            if !ai.running.isEmpty {
                ProgressView().controlSize(.mini)
                Text("요약 중").foregroundStyle(.secondary)
            }
            Button(st.showRead ? "안 읽은 것만" : "읽은 것도") { st.showRead.toggle() }.buttonStyle(.plain)
            let muted = mute.list
            if !muted.isEmpty {
                Menu("음소거 \(muted.count)") {
                    ForEach(muted, id: \.key) { m in Button("\(m.label) — \(m.left) · 해제") { NotifMute.shared.unmute(m.key) } }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .foregroundStyle(.secondary)
            }
            Button { NotifPanelHost.panel?.dismiss(); NotifPinHost.setPinned(true) } label: { Image(systemName: "pin") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("오른쪽 아래에 고정")
            if let app = st.app {
                Button("모두 읽음") { for ch in channels { nc.markRead(ch) } }.buttonStyle(.plain).fontWeight(.semibold)
                    .help("\(NotifCenter.appName(app)) 알림만 읽음으로")
            } else if !nc.unread.isEmpty {
                Button("모두 읽음") { nc.markAllRead() }.buttonStyle(.plain).fontWeight(.semibold)
            }
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 14).frame(height: 28)
        .glassCard(14)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

struct NotifStackYKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) { value.merge(nextValue()) { $1 } }
}

/// 맥 알림 카드 한 장의 모양: 왼쪽 앱 아이콘, 굵은 두 줄(앱·채널 또는 채널·보낸 사람), 본문
struct NotifGlassCard<Badge: View>: View {
    let bundle: String
    let line1: String
    let line2: String
    let text: String
    var textLimit: Int? = 4
    var time: Date?
    var dim = false
    var layers = 0
    @ViewBuilder var badge: Badge
    var tap: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: NotifCenter.appIcon(bundle)).resizable().frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(line1).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    // 둘째 줄이 없으면 배지는 첫 줄에 붙인다(혼자 한 줄을 차지하지 않게)
                    if line2.isEmpty { badge }
                    Spacer(minLength: 4)
                    if let time { Text(NotifCard.time(time)).font(.system(size: 11)).foregroundStyle(.secondary) }
                }
                if !line2.isEmpty {
                    HStack(spacing: 6) {
                        Text(line2).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        badge
                    }
                }
                if !text.isEmpty {
                    Text(text).font(.system(size: 13)).lineLimit(textLimit).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.primary.opacity(hover ? 0.06 : 0)))
        .glassCard(22)
        .background(alignment: .bottom) {
            // 뒤에 겹친 카드: 같은 유리가 아래로 6pt씩 내려가며 좁아진다(맥 알림 더미)
            ZStack(alignment: .bottom) {
                if layers >= 2 { GlassCard(corner: 18).frame(height: 40).padding(.horizontal, 16).offset(y: 12) }
                if layers >= 1 { GlassCard(corner: 20).frame(height: 40).padding(.horizontal, 8).offset(y: 6) }
            }
        }
        .padding(.bottom, CGFloat(layers) * 6)
        .opacity(dim ? 0.6 : 1)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture(perform: tap)
    }
}

/// 채널 더미: 맨 앞 카드 = 앱 이름 / 채널 이름 / AI 요약
struct NotifStackCard: View {
    let ch: NotifChannel
    let sum: (NotifSummary, fresh: Bool)?
    let running: Bool
    let aiOn: Bool
    let read: Bool
    var layers: Int? = nil
    var fullText = false
    var tap: () -> Void

    var body: some View {
        let text: String = {
            if let s = sum, aiOn { return s.0.summary }
            let n = ch.items.first
            return (n.map { $0.subtitle.isEmpty ? "" : $0.subtitle + ": " } ?? "") + (n?.body ?? "")
        }()
        NotifGlassCard(bundle: ch.bundle, line1: NotifCenter.appName(ch.bundle), line2: ch.name, text: text,
                       textLimit: fullText ? nil : 4, time: ch.items.first?.date, dim: read,
                       layers: layers ?? min(ch.items.count - 1, 2), badge: {
            if let s = sum, s.0.attention > 0 { AttentionBadge(n: s.0.attention) }
            if ch.items.count > 1 { Text("\(ch.items.count)건").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary) }
            if running { ProgressView().controlSize(.mini) }
            if aiOn, sum != nil { Image(systemName: "sparkles").font(.system(size: 10)).foregroundStyle(.secondary) }
        }, tap: tap)
        .contextMenu {
            Button("이 채널 모두 읽음") { NotifCenter.shared.markRead(ch) }
            if let n = ch.items.first { Button("최근 알림으로 가기") { NotifCenter.shared.open(n) } }
            Divider()
            MuteMenu(title: "이 채널 음소거") { NotifMute.shared.muteChannel(ch, $0) }
            MuteMenu(title: "\(NotifCenter.appName(ch.bundle)) 전체 음소거") { NotifMute.shared.muteApp(ch.bundle, $0) }
        }
    }
}

struct AttentionBadge: View {
    let n: Int
    var body: some View {
        Text("주의 \(n)").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(Capsule().fill(Color.orange))
    }
}

struct NotifInfoCard: View {
    let symbol: String
    let tint: Color
    let title: String
    let text: String
    let button: (String, () -> Void)?
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 24)).foregroundStyle(tint)
            Text(title).font(.system(size: 13, weight: .semibold))
            if !text.isEmpty {
                Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if let button { Button(button.0, action: button.1) }
        }
        .padding(18).frame(maxWidth: .infinity)
        .glassCard(22)
    }
}

/// 더미를 펼친 모습: 위에 채널 이름과 '접기'(맥 알림 센터의 그룹 펼침처럼), AI 요약 카드, 그 아래로 알림 카드 한 장씩.
struct NotifChannelDetail: View {
    let key: String
    let ns: Namespace.ID
    @ObservedObject var nc = NotifCenter.shared
    @ObservedObject var ai = NotifSummarizer.shared
    @ObservedObject var st = NotifPanelState.shared
    /// false = 알림 카드들이 앞 카드 뒤에 겹쳐 있음, true = 아래로 펼쳐짐
    @State private var spread = false
    @State private var frames: [Int64: CGRect] = [:]
    static let frontID: Int64 = -1

    var ch: NotifChannel? {
        _ = nc.readRevision
        return NotifChannel.group(nc.items.filter { !nc.isDismissed($0) }).first { $0.key == key }
    }

    var body: some View {
        if let ch {
            let summary = ai.enabled ? ai.summary(ch) : nil
            VStack(spacing: 10) {
                // 앞 카드: 요약(요약이 없으면 최신 알림). 더미의 앞 카드와 같은 matchedGeometry id라 그 자리에서 옮겨 온다.
                // 앞 카드는 더미의 앞 카드와 같은 모양(앱·채널·요약)이라, 같은 카드가 그 자리에서 미끄러져 오는 것처럼 보인다
                NotifStackCard(ch: ch, sum: summary, running: ai.running.contains(ch.key), aiOn: ai.enabled,
                               read: false, layers: 0, fullText: true) { collapse() }
                    .overlay(alignment: .topTrailing) {
                        // 레이아웃을 밀지 않게 카드 위로 떠 있는 작은 버튼
                        HStack(spacing: 6) {
                            if ch.items.contains(where: { !nc.isRead($0) }) {
                                pill("모두 읽음") { nc.markRead(ch); collapse() }
                            }
                            pill("접기") { collapse() }
                        }
                        .alignmentGuide(.top) { d in d[.bottom] + 6 }
                        .opacity(spread ? 1 : 0)
                        .animation(.easeOut(duration: 0.18).delay(spread ? 0.15 : 0), value: spread)
                    }
                .matchedGeometryEffect(id: key, in: ns)
                .zIndex(100)
                .background(frameReader(Self.frontID))
                let rest = ch.items
                ForEach(Array(rest.enumerated()), id: \.element.id) { i, n in
                    item(n, ch)
                        .background(frameReader(n.id))
                        // 접혀 있을 땐 앞 카드 뒤로 겹쳐(6pt씩 아래, 조금씩 좁게) 숨어 있다가, 위에서부터 차례로 제자리로 내려온다
                        .scaleEffect(x: spread ? 1 : 1 - 0.04 * CGFloat(min(i + 1, 2)), y: 1, anchor: .center)
                        .offset(y: spread ? 0 : gatherOffset(n.id, depth: min(i + 1, 2)))
                        // 자리를 재기 전엔 숨긴다(재기 전 오프셋으로 그리면 엉뚱한 데서 날아온다)
                        .opacity(frames[n.id] == nil || frames[Self.frontID] == nil ? 0 : (spread || i < 2 ? 1 : 0))
                        .zIndex(Double(50 - i))
                        // 펼칠 땐 위에서부터 차례로, 접을 땐 아래 카드부터 빠르게 모인다
                        .animation(spread ? .spring(response: 0.52, dampingFraction: 0.8).delay(Double(i) * 0.06)
                                          : .spring(response: 0.26, dampingFraction: 0.95).delay(Double(max(0, rest.count - 1 - i)) * 0.02),
                                   value: spread)
                }
            }
            .coordinateSpace(name: "notifDetail")
            .onPreferenceChange(NotifFrameKey.self) { f in
                let first = frames.isEmpty
                // 잰 값에는 내가 준 offset이 섞여 들어온다. 그래서 offset이 0인 때(처음 잴 때·펼친 뒤)의 값만 쓴다.
                if first || spread { frames = f }
                // 처음 자리를 잰 뒤에 펼친다(재기 전에 펼치면 겹친 모습이 안 보인다)
                if first, !f.isEmpty, !spread {
                    // 다른 더미가 흐려지고 앞 카드가 자리를 잡은 뒤(≈0.2초) 펼쳐야 펼침이 눈에 보인다
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { spread = true }
                }
            }
            .onChange(of: st.selected) { _, v in if v == key, !spread { spread = true } }
            .onChange(of: st.collapseTick) { _, _ in collapse() }
        } else {
            NotifInfoCard(symbol: "bell.slash", tint: .secondary, title: "이 채널의 알림이 없습니다", text: "", button: ("돌아가기", { st.selected = nil }))
                .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { st.selected = nil } }   // 마지막 알림을 치우면 개요로
        }
    }

    /// 접힌 상태에서 이 카드를 앞 카드 아래쪽 가장자리 근처로 끌어올리는 거리
    func gatherOffset(_ id: Int64, depth: Int) -> CGFloat {
        guard let me = frames[id], let front = frames[Self.frontID] else { return 0 }
        return (front.maxY - me.height) - me.minY + CGFloat(depth) * 6
    }

    /// 카드를 다시 모은 뒤 개요로 돌아간다(펼칠 때의 반대)
    func collapse() {
        guard spread else { return }
        spread = false
        // 카드가 앞 카드 뒤로 다 모인 뒤에 개요로 돌아간다(모이는 도중에 넘어가면 튄다)
        let n = ch?.items.count ?? 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24 + Double(min(n, 8)) * 0.02) { st.selected = nil }
    }

    func frameReader(_ id: Int64) -> some View {
        GeometryReader { g in Color.clear.preference(key: NotifFrameKey.self, value: [id: g.frame(in: .named("notifDetail"))]) }
    }

    func item(_ n: AppNotif, _ ch: NotifChannel) -> some View {
        NotifGlassCard(bundle: n.bundle, line1: n.subtitle.isEmpty ? ch.name : n.subtitle,
                       line2: "", text: n.body, textLimit: 5, time: n.date, dim: nc.isRead(n), badge: {
            if n.route != nil { Image(systemName: "arrow.up.forward").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary) }
        }, tap: { NotifCenter.shared.open(n) })
        .swipeToDismiss { NotifCenter.shared.dismiss([n]) }
        .help(n.route.map { "누르면 이 대화로 갑니다: \($0.absoluteString)" } ?? "누르면 앱을 엽니다(알림에 딥링크가 없음)")
        .contextMenu {
            Button("읽음으로") { NotifCenter.shared.markRead(n) }
            Button("본문 복사") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(n.body, forType: .string) }
            Divider()
            MuteMenu(title: "이 채널 음소거") { NotifMute.shared.muteChannel(ch, $0); st.selected = nil }
            MuteMenu(title: "\(NotifCenter.appName(n.bundle)) 전체 음소거") { NotifMute.shared.muteApp(n.bundle, $0); st.selected = nil }
        }
    }

    func pill(_ t: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) {
            Text(t).font(.system(size: 11.5, weight: .medium)).padding(.horizontal, 12).frame(height: 26).glassCard(13)
        }
        .buttonStyle(.plain)
    }
}

struct NotifFrameKey: PreferenceKey {
    static var defaultValue: [Int64: CGRect] = [:]
    static func reduce(value: inout [Int64: CGRect], nextValue: () -> [Int64: CGRect]) { value.merge(nextValue()) { $1 } }
}

enum NotifCard {
    static func time(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "방금" }
        if s < 3600 { return "\(s / 60)분 전" }
        let f = DateFormatter(); f.dateFormat = "a h:mm"
        return f.string(from: d)
    }
}

// MARK: 밀어서 치우기

/// 알림 카드를 오른쪽으로 밀면 치운다(맥 알림 센터처럼). 트랙패드 두 손가락 가로 스와이프와 마우스로 끌기 둘 다 받는다.
/// 세로 스크롤과 섞이지 않게, 제스처가 시작될 때 가로 성분이 확실히 클 때만 가로로 잡고 그 제스처 동안 방향을 고정한다.
struct SwipeToDismiss: ViewModifier {
    let onDismiss: () -> Void
    @State private var dx: CGFloat = 0
    @State private var gone = false
    @State private var hover = false
    @State private var monitor: Any?
    /// 이번 스크롤 제스처의 방향: nil = 아직 모름, true = 가로(우리가 처리), false = 세로(스크롤에 넘김)
    @State private var horizontal: Bool?
    static let threshold: CGFloat = 90

    func body(content: Content) -> some View {
        content
            .offset(x: gone ? 520 : max(dx, -24))   // 왼쪽으로는 조금만 따라오고 돌아온다
            .opacity(gone ? 0 : 1 - Double(max(0, dx)) / 420)
            .overlay(alignment: .leading) {
                // 밀고 있는 동안 뒤에 '치우기' 표시
                if dx > 20, !gone {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(.secondary)
                        .opacity(Double(min(1, dx / Self.threshold)))
                        .offset(x: dx / 2 - 10)
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { v in
                        guard abs(v.translation.width) > abs(v.translation.height) else { return }
                        dx = v.translation.width
                    }
                    .onEnded { v in finish(predicted: v.predictedEndTranslation.width) }
            )
            .onHover { inside in
                hover = inside
                if inside { install() } else if dx == 0 { remove() }
            }
            .onDisappear { remove() }
    }

    func finish(predicted: CGFloat? = nil) {
        if dx > Self.threshold || (predicted ?? 0) > Self.threshold * 2.2 {
            withAnimation(.easeIn(duration: 0.18)) { gone = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onDismiss() }
        } else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { dx = 0 }
        }
        if !hover { remove() }
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            guard hover || dx != 0, !gone else { return e }
            // 관성 스크롤은 무시하고 손가락이 떨어진 시점에 판정한다
            if e.momentumPhase != [] { return horizontal == true ? nil : e }
            if e.phase == .began { horizontal = nil; dx = 0 }
            if horizontal == nil, abs(e.scrollingDeltaX) + abs(e.scrollingDeltaY) > 2 {
                horizontal = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) * 1.5
            }
            guard horizontal == true else {
                if e.phase == .ended || e.phase == .cancelled { horizontal = nil }
                return e
            }
            // 자연스러운 스크롤 설정에 상관없이 손가락을 오른쪽으로 밀면 카드도 오른쪽으로
            let d = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
            dx += d
            if e.phase == .ended || e.phase == .cancelled { horizontal = nil; finish() }
            return nil
        }
    }

    func remove() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
    }
}

extension View {
    func swipeToDismiss(_ onDismiss: @escaping () -> Void) -> some View { modifier(SwipeToDismiss(onDismiss: onDismiss)) }
}
