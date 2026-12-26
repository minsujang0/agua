// aguactl — Agua 설정·동작을 터미널(에이전트)에서 다루는 CLI.
// 설정 목록과 형식의 출처는 앱의 Sources/SettingsSpec.swift다. 이 도구는 그 스키마(JSON)를 읽어 쓴다.
//
//   aguactl list                 모든 설정: 키, 현재값, 기본값, 설명
//   aguactl get <key>            현재값(JSON)
//   aguactl set <key> <value>    값 바꾸기(JSON으로 읽고, 안 되면 문자열). 실행 중인 앱이 검증하고 화면에 바로 반영
//   aguactl reset <key>          기본값으로
//   aguactl schema               스키마 JSON
//   aguactl doc                  설정 문서(마크다운)
//   aguactl start [검색어]        시작 메뉴 열기
//   aguactl switcher [close]     창 전환기 띄워 두기 / 닫기
//   aguactl media                미디어 카드 열기
//   aguactl agents               에이전트 세션 패널 열기/닫기
//   aguactl preview [앱 이름]     바의 앱 미리보기(창 고르기) 열기/닫기
//   aguactl settings [영역]       설정 창 열기(예: settings 창 전환)
//   aguactl waiting [next|back|list|unseen] 대기 세션 순회(⌥Esc) / 원래 창으로(⌥⇧Esc) / 목록 / 본 표시 지우기
//   aguactl status <문구> [--progress 0.6] [--detail 설명] [--id 이름] [--done|--failed|--clear]
//                                바 트레이에 진행 칩 띄우기/고치기. --id가 없으면 지금 폴더 이름이 id
//   aguactl ask <질문> [--options "가,나"] [--context 설명] [--id 이름] [--wait [초]]
//                                결정함에 결정 요청. id를 찍고, --wait면 답이 올 때까지 기다렸다 답을 찍는다(넘기면 빈 줄)
//   aguactl answer <id>          결정 요청의 답(아직이면 종료 코드 2)
//   aguactl decide <id> <답>      결정함 대신 여기서 답하기
//   aguactl inbox [open]         진행·결정·회의 상태 전체(JSON) / 결정함 패널 열기·닫기
//   aguactl notifs [open|read|raw|click:<id>]   목록(JSON) / 패널 열기 / 모두 읽음 / 원본 plist / 알림 카드 누르기
//   aguactl ping                 앱이 응답하는지
//
// 예: aguactl set altTabModifier command
//     aguactl set startRepoRoots '["~/Developer","~/work"]'
//     aguactl set musicArtSpread 0.6

import Foundation

let appBinary = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    .deletingLastPathComponent().appendingPathComponent("Agua")
// 번들 ID는 빌드마다 다를 수 있어(build.local) 옆의 Agua.app Info.plist에서 읽는다
let bundleIDString = Bundle(url: appBinary.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())?.bundleIdentifier ?? "local.agua.Agua"
let bundleID = bundleIDString as CFString
let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AppBar")
let schemaURL = support.appendingPathComponent("settings-schema.json")

func die(_ m: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write((m + "\n").data(using: .utf8)!)
    exit(code)
}

func printJSON(_ v: Any) {
    if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !(v is [Any]) { print(show(n)); return }
    if JSONSerialization.isValidJSONObject(v), let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys]) {
        print(String(data: d, encoding: .utf8)!)
    } else if let d = try? JSONSerialization.data(withJSONObject: [v], options: [.fragmentsAllowed]), var s = String(data: d, encoding: .utf8) {
        s.removeFirst(); s.removeLast(); print(s)
    } else { print(v) }
}

/// 앱 바이너리에 스키마를 다시 뽑게 한다(앱을 띄우지 않는다).
func dumpSchema(to dir: URL) -> Bool {
    let p = Process()
    p.executableURL = appBinary
    p.arguments = ["--dump-schema", dir.path]
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

func loadSchema() -> [[String: Any]] {
    if !FileManager.default.fileExists(atPath: schemaURL.path) { _ = dumpSchema(to: support) }
    guard let d = try? Data(contentsOf: schemaURL),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let s = o["settings"] as? [[String: Any]] else { die("스키마를 못 읽었습니다: \(schemaURL.path) (Agua를 한 번 실행하세요)") }
    return s
}

func spec(_ key: String) -> [String: Any] {
    let all = loadSchema()
    guard let s = all.first(where: { $0["key"] as? String == key }) else {
        let near = all.compactMap { $0["key"] as? String }.filter { $0.lowercased().contains(key.lowercased()) }
        die("모르는 설정입니다: \(key)" + (near.isEmpty ? "" : "\n비슷한 키: " + near.joined(separator: ", ")))
    }
    return s
}

func current(_ s: [String: Any]) -> Any {
    let key = s["key"] as! String
    return CFPreferencesCopyAppValue(key as CFString, bundleID) ?? s["default"] ?? NSNull()
}

func expandTilde(_ v: Any) -> Any {
    if let s = v as? String, s.hasPrefix("~") { return (s as NSString).expandingTildeInPath }
    if let a = v as? [Any] { return a.map(expandTilde) }
    return v
}

func parseValue(_ raw: String) -> Any {
    if let d = raw.data(using: .utf8), let v = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) { return expandTilde(v) }
    return expandTilde(raw)
}

/// 실행 중인 앱에 명령을 보내고 답을 기다린다. 앱이 없으면 nil.
func control(_ body: [String: Any], timeout: Double = 3) -> [String: Any]? {
    let id = UUID().uuidString
    var o = body; o["id"] = id
    guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return nil }
    let reply = support.appendingPathComponent("control/\(id).json")
    DistributedNotificationCenter.default().postNotificationName(Notification.Name(bundleIDString + ".control"),
                                                                 object: s, userInfo: nil, deliverImmediately: true)
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if let rd = try? Data(contentsOf: reply), let r = try? JSONSerialization.jsonObject(with: rd) as? [String: Any] {
            try? FileManager.default.removeItem(at: reply)
            return r
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return nil
}

func show(_ v: Any) -> String {
    if let a = v as? [Any] { return "[" + a.map { show($0) }.joined(separator: ", ") + "]" }
    if let s = v as? String { return s.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
    if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
    if let n = v as? NSNumber { let d = n.doubleValue; return d == d.rounded() && abs(d) < 1e12 ? String(Int64(d)) : String(format: "%.4g", d) }
    return "\(v)"
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    print("사용법: aguactl list | get <key> | set <key> <value> | reset <key> | schema | doc | start [검색어] | switcher | media | agents | preview [앱] | settings [영역] | waiting [next|back|list|unseen] | status <문구> | ask <질문> | answer <id> | decide <id> <답> | inbox | ping")
    exit(0)
}

switch cmd {
case "list":
    var lastCat = ""
    for s in loadSchema() {
        let cat = s["category"] as? String ?? ""
        if cat != lastCat { print("\n[\(cat)]"); lastCat = cat }
        let key = s["key"] as! String
        let cur = current(s), def = s["default"] ?? NSNull()
        let changed = show(cur) != show(def)
        var line = "  \(key) = \(show(cur))" + (changed ? "   (기본 \(show(def)))" : "")
        if let o = s["options"] as? [Any] { line += "   ∈ " + o.map(show).joined(separator: " | ") }
        if let lo = s["min"], let hi = s["max"] { line += "   ∈ \(lo)…\(hi)" }
        print(line)
        print("      \(s["title"] as? String ?? ""): \(s["help"] as? String ?? "")")
    }
case "get":
    guard args.count >= 2 else { die("사용법: aguactl get <key>") }
    printJSON(current(spec(args[1])))
case "set":
    guard args.count >= 3 else { die("사용법: aguactl set <key> <value>") }
    let s = spec(args[1])
    let v = parseValue(args[2...].joined(separator: " "))
    if let r = control(["op": "set", "key": args[1], "value": v]) {
        guard r["ok"] as? Bool == true else { die("거절: \(r["error"] as? String ?? "?")") }
        print("\(args[1]) = \(show(r["value"] ?? v))")
    } else {
        // 앱이 꺼져 있으면 저장만 한다(다음 실행 때 반영). 형식 검증은 간단히.
        let t = s["type"] as? String
        var out: Any = v
        if t == "bool", let str = v as? String { out = ["true", "on", "1", "yes"].contains(str.lowercased()) }
        if t == "stringList", let str = v as? String { out = str.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }
        CFPreferencesSetAppValue(args[1] as CFString, out as CFPropertyList, bundleID)
        CFPreferencesAppSynchronize(bundleID)
        print("\(args[1]) = \(show(out))   (Agua가 꺼져 있어 저장만 했습니다. 다음 실행 때 반영)")
    }
case "reset":
    guard args.count >= 2 else { die("사용법: aguactl reset <key>") }
    let s = spec(args[1])
    if let r = control(["op": "reset", "key": args[1]]) {
        guard r["ok"] as? Bool == true else { die("거절: \(r["error"] as? String ?? "?")") }
    } else {
        CFPreferencesSetAppValue(args[1] as CFString, nil, bundleID)
        CFPreferencesAppSynchronize(bundleID)
    }
    print("\(args[1]) = \(show(s["default"] ?? NSNull()))   (기본값)")
case "schema":
    _ = loadSchema()
    print(String(data: try! Data(contentsOf: schemaURL), encoding: .utf8)!)
case "doc":
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aguactl-doc-\(getpid())")
    guard dumpSchema(to: tmp), let md = try? String(contentsOf: tmp.appendingPathComponent("SETTINGS.md"), encoding: .utf8) else {
        die("문서를 만들지 못했습니다")
    }
    print(md)
    try? FileManager.default.removeItem(at: tmp)
case "hoverdebug":
    guard let r = control(["op": "hoverdebug"]) else { die("Agua가 응답하지 않습니다") }
    printJSON(r["views"] ?? [])
case "status", "ask":
    // 앞쪽 일반 인자는 문구, --이름 값은 옵션
    var words: [String] = [], opts: [String: String] = [:], flags: Set<String> = []
    var i = 1
    let valued: Set<String> = ["--progress", "--detail", "--id", "--options", "--context", "--wait"]
    while i < args.count {
        let a = args[i]
        if valued.contains(a) {
            if a == "--wait", i + 1 >= args.count || args[i + 1].hasPrefix("--") { flags.insert(a); i += 1; continue }
            guard i + 1 < args.count else { die("\(a) 뒤에 값이 필요합니다") }
            opts[a] = args[i + 1]; i += 2
        } else if a.hasPrefix("--") { flags.insert(a); i += 1 }
        else { words.append(a); i += 1 }
    }
    let text = words.joined(separator: " ")
    let cwd = FileManager.default.currentDirectoryPath
    if cmd == "status" {
        var v: [String: Any] = ["text": text, "cwd": cwd, "state": flags.contains("--clear") ? "clear" : flags.contains("--done") ? "done" : flags.contains("--failed") ? "failed" : "running"]
        if let id = opts["--id"] { v["id"] = id }
        if let d = opts["--detail"] { v["detail"] = d }
        if let p = opts["--progress"] {
            guard var n = Double(p.replacingOccurrences(of: "%", with: "")) else { die("--progress는 0~1 또는 0~100% 숫자입니다") }
            if p.hasSuffix("%") || n > 1 { n /= 100 }
            v["progress"] = n
        }
        if text.isEmpty, v["state"] as? String == "running" { die("문구가 필요합니다: aguactl status \"빌드 중\"") }
        guard let r = control(["op": "status", "value": v]) else { die("Agua가 응답하지 않습니다(실행 중인지 확인)") }
        guard r["ok"] as? Bool == true else { die("거절: \(r["error"] as? String ?? "?")") }
        print(r["id"] as? String ?? "ok")
    } else {
        guard !text.isEmpty else { die("질문이 필요합니다: aguactl ask \"머지할까요?\" --options \"예,아니오\"") }
        var v: [String: Any] = ["question": text, "cwd": cwd]
        if let o = opts["--options"] { v["options"] = o.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        if let c = opts["--context"] { v["context"] = c }
        if let id = opts["--id"] { v["id"] = id }
        guard let r = control(["op": "ask", "value": v]) else { die("Agua가 응답하지 않습니다(실행 중인지 확인)") }
        guard r["ok"] as? Bool == true, let id = r["id"] as? String else { die("거절: \(r["error"] as? String ?? "?")") }
        let wait = flags.contains("--wait") || opts["--wait"] != nil
        if !wait { print(id); exit(0) }
        let limit = Double(opts["--wait"] ?? "") ?? 0          // 0 = 끝없이
        let end = limit > 0 ? Date().addingTimeInterval(limit) : Date.distantFuture
        FileHandle.standardError.write("결정함에서 답을 기다립니다(id \(id))…\n".data(using: .utf8)!)
        while Date() < end {
            if let a = control(["op": "answer", "value": id]), let ans = a["answer"] as? String { print(ans); exit(0) }
            Thread.sleep(forTimeInterval: 1.5)
        }
        die("시간 안에 답이 없었습니다(id \(id))", 2)
    }
case "answer":
    guard args.count >= 2 else { die("aguactl answer <id>") }
    guard let r = control(["op": "answer", "value": args[1]]) else { die("Agua가 응답하지 않습니다(실행 중인지 확인)") }
    guard r["ok"] as? Bool == true else { die("거절: \(r["error"] as? String ?? "?")") }
    if let a = r["answer"] as? String { print(a) } else { die("아직 답이 없습니다", 2) }
case "decide":
    guard args.count >= 3 else { die("aguactl decide <id> <답>") }
    guard let r = control(["op": "decide", "value": ["id": args[1], "answer": args[2...].joined(separator: " ")]]) else { die("Agua가 응답하지 않습니다(실행 중인지 확인)") }
    guard r["ok"] as? Bool == true else { die("거절: \(r["error"] as? String ?? "?")") }
    print("ok")
case "notifs":
    // 목록을 새로 읽게 한 번 부르고, 잠깐 뒤 다시 받는다(읽기는 뒤에서 돈다)
    let v = args.count >= 2 ? args[1] : ""
    if v.isEmpty { _ = control(["op": "notifs"]); Thread.sleep(forTimeInterval: 0.8) }
    guard var r = control(["op": "notifs", "value": v]) else { die("Agua가 응답하지 않습니다") }
    r.removeValue(forKey: "ok")
    if v.isEmpty || v == "raw" { printJSON(r) } else { print("ok") }
case "meeting-test":
    guard let r = control(["op": "meeting-test", "value": args.count >= 2 ? args[1] : "3,2"]), r["ok"] as? Bool == true else { die("Agua가 응답하지 않습니다") }
    print("ok")
case "inbox" where args.count >= 2 && args[1] == "open":
    guard control(["op": "inbox-panel"]) != nil else { die("Agua가 응답하지 않습니다") }
    print("ok")
case "inbox":
    guard var r = control(["op": "inbox"]) else { die("Agua가 응답하지 않습니다(실행 중인지 확인)") }
    r.removeValue(forKey: "ok")
    printJSON(r)
case "waiting":
    let v = args.count >= 2 ? args[1] : "next"
    guard let r = control(["op": "waiting", "value": v]) else { die("Agua가 응답하지 않습니다(실행 중인지 확인)") }
    guard r["ok"] as? Bool == true else { die("거절: \(r["error"] as? String ?? "?")") }
    var out = r; out.removeValue(forKey: "ok")
    printJSON(out)
case "nccheck":
    guard var r = control(["op": "nccheck"]) else { die("Agua가 응답하지 않습니다") }
    r.removeValue(forKey: "ok"); printJSON(r)
case "ncprobe":
    var body: [String: Any] = ["op": "ncprobe"]; if args.count >= 2 { body["value"] = args[1] }
    guard var r = control(body) else { die("Agua가 응답하지 않습니다") }
    r.removeValue(forKey: "ok"); printJSON(r)
case "start", "switcher", "media", "battery", "clock", "stash", "tuck", "agents", "preview", "settings", "ping":
    var body: [String: Any] = ["op": cmd]
    if ["start", "switcher", "settings", "preview"].contains(cmd), args.count >= 2 { body["value"] = args[1...].joined(separator: " ") }
    guard let r = control(body) else { die("Agua가 응답하지 않습니다(실행 중인지 확인)") }
    guard r["ok"] as? Bool == true else { die("거절: \(r["error"] as? String ?? "?")") }
    if cmd == "ping" {
        print("ok \(r["name"] ?? "?") (pid \(r["pid"] ?? "?"), 로그인 실행 \(show(r["loginItem"] ?? false)), 손쉬운 사용 \(show(r["accessibility"] ?? false)), 알트탭 키 감시 \(show(r["altTabKeys"] ?? false)))")
    } else { print("ok") }
default:
    die("모르는 명령입니다: \(cmd)")
}
