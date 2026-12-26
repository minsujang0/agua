import ServiceManagement
import AppKit
import SwiftUI

// MARK: - 설정 규격(에이전트·CLI가 읽고 쓰는 단일 출처)
// 모든 사용자 설정은 여기 SettingsSpec.all에 한 줄씩 등록한다. 등록하면
//   - `aguactl list|get|set|reset|doc`(Tools/aguactl.swift)로 읽고 바꿀 수 있고
//   - 앱이 켜질 때 ~/Library/Application Support/AppBar/settings-schema.json으로 내보내지고
//   - 빌드할 때 docs/settings-schema.json · docs/SETTINGS.md가 다시 만들어진다.
// 값 저장소는 앱 번들 ID의 UserDefaults다. set은 실행 중인 앱에 제어 신호를 보내
// 검증 → 저장 → apply(살아 있는 화면에 즉시 반영) 순서로 처리한다. 앱이 꺼져 있으면 CLI가 defaults에 직접 쓴다.
//
// 새 설정 추가 예:
//   SettingSpec(key: "fooEnabled", type: .bool, category: "바", title: "푸 켜기",
//               help: "무엇이 어떻게 바뀌는지 한 문장.", defaultValue: true)
// 화면에 바로 반영해야 하면 apply를 단다(@AppStorage로 읽는 값은 UserDefaults만 바뀌어도 반영되므로 필요 없다).

enum SettingType: String {
    case bool, number, integer, string, stringList
}

struct SettingSpec {
    let key: String
    let type: SettingType
    let category: String
    let title: String
    let help: String
    let defaultValue: Any
    var options: [Any]? = nil          // 고를 수 있는 값(있으면 그중 하나만)
    var optionLabels: [String]? = nil  // options 각각의 뜻
    var range: ClosedRange<Double>? = nil
    var apply: ((Any) -> Void)? = nil
    /// 같은 화면(category) 안의 소제목
    var group: String = ""
    /// 바에서 직접 다루는 목록 등: 설정 창에선 '고급'에만 보인다
    var advanced = false
    /// 문자열 목록을 고르는 방식(폴더 고르기·앱 고르기·직접 입력)
    var listKind: ListKind = .text
    /// 다른 설정에 따라 의미가 없을 때 흐리게(예: 알약 크기는 알약 테마에서만)
    var enabledIf: (() -> Bool)? = nil
    /// 숫자 표시(예: 0.35 → "350ms")
    var format: ((Double) -> String)? = nil

    enum ListKind { case text, folders, apps }

    var json: [String: Any] {
        var o: [String: Any] = ["key": key, "type": type.rawValue, "category": category, "title": title,
                                "help": help, "default": defaultValue]
        if let options { o["options"] = options }
        if let optionLabels { o["optionLabels"] = optionLabels }
        if let range { o["min"] = range.lowerBound; o["max"] = range.upperBound }
        o["live"] = apply != nil ? "apply" : "userDefaults"
        return o
    }

    /// 들어온 값을 이 설정의 형식으로 바꾼다. 안 맞으면 이유를 돌려준다.
    func coerce(_ v: Any) -> Result<Any, SettingError> {
        var out: Any
        switch type {
        case .bool:
            if let b = v as? Bool { out = b }
            else if let s = v as? String, ["true", "false", "on", "off", "1", "0", "yes", "no"].contains(s.lowercased()) {
                out = ["true", "on", "1", "yes"].contains(s.lowercased())
            } else if let n = v as? NSNumber { out = n.boolValue }
            else { return .failure(.init("\(key): true/false가 필요합니다")) }
        case .number, .integer:
            var d: Double?
            if let n = v as? NSNumber { d = n.doubleValue } else if let s = v as? String { d = Double(s) }
            guard let d0 = d, d0.isFinite else { return .failure(.init("\(key): 숫자가 필요합니다")) }
            if let range, !range.contains(d0) {
                return .failure(.init("\(key): \(range.lowerBound)…\(range.upperBound) 사이여야 합니다"))
            }
            out = type == .integer ? Int(d0) as Any : d0 as Any
        case .string:
            guard let s = v as? String else { return .failure(.init("\(key): 문자열이 필요합니다")) }
            out = s
        case .stringList:
            if let a = v as? [String] { out = a }
            else if let s = v as? String { out = s.isEmpty ? [String]() : s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            else { return .failure(.init("\(key): 문자열 배열이 필요합니다")) }
        }
        if let options {
            let ok = options.contains { o in
                if let a = o as? NSNumber, let b = out as? NSNumber { return abs(a.doubleValue - b.doubleValue) < 1e-9 }
                return "\(o)" == "\(out)"
            }
            if !ok { return .failure(.init("\(key): \(options.map { "\($0)" }.joined(separator: " | ")) 중 하나여야 합니다")) }
        }
        return .success(out)
    }

    var current: Any { UserDefaults.standard.object(forKey: key) ?? defaultValue }
}

struct SettingError: Error { let message: String; init(_ m: String) { message = m } }

enum SettingsSpec {
    static let schemaVersion = 1

    /// 설정 창 사이드바 순서. category는 이 중 하나여야 한다.
    static let panes: [(name: String, symbol: String)] = [
        ("일반", "gearshape"), ("바", "dock.rectangle"), ("앱 표시", "square.grid.2x2"), ("창 미리보기", "rectangle.on.rectangle"),
        ("창 전환", "rectangle.stack"), ("시작 메뉴", "magnifyingglass"), ("음악", "music.note"), ("위젯", "puzzlepiece.extension"),
        ("고급", "slider.horizontal.3"),
    ]

    static var all: [SettingSpec] {
        func rebuildBar() { DispatchQueue.main.async { PreviewController.shared.resetPanel(); AppDelegate.shared.buildPanels() } }
        func str(_ k: String) -> String? { UserDefaults.standard.string(forKey: k) }
        func flag(_ k: String, _ def: Bool) -> Bool { UserDefaults.standard.object(forKey: k) as? Bool ?? def }
        let ms: (Double) -> String = { "\(Int(($0 * 1000).rounded()))ms" }
        let pct: (Double) -> String = { "\(Int(($0 * 100).rounded()))%" }
        return [
            // 바
            SettingSpec(key: Keys.theme, type: .string, category: "바", title: "테마",
                        help: "클래식은 화면 아래 전체 폭 바, 알약은 앱 알약과 트레이 알약이 떠 있는 바입니다.",
                        defaultValue: "classic", options: ["classic", "pill"], optionLabels: ["클래식", "알약"],
                        apply: { BarModel.shared.pillTheme = ($0 as? String) == "pill" }, group: "모양"),
            SettingSpec(key: Keys.barScale, type: .number, category: "바", title: "알약 크기",
                        help: "알약 테마에서만 씁니다. 보통이 높이 56pt입니다.",
                        defaultValue: 1.0, options: BarModel.barScales.map { $0.1 }, optionLabels: BarModel.barScales.map { $0.0 },
                        apply: { BarModel.shared.barScale = ($0 as? Double) ?? 1 }, group: "모양",
                        enabledIf: { str(Keys.theme) == "pill" }),
            SettingSpec(key: FullscreenPrefs.hide, type: .bool, category: "바", title: "전체화면에서 숨기기",
                        help: "앱이 화면을 통째로 덮으면 그 화면의 바를 감춥니다. 커서를 화면 맨 아래 끝에 대면 잠깐 올라옵니다.",
                        defaultValue: true, apply: { _ in FullscreenWatcher.shared.update() }, group: "동작"),
            SettingSpec(key: Glass.styleKey, type: .integer, category: "바", title: "패널 글래스",
                        help: "시작 메뉴·미리보기·미디어 카드 같은 패널의 유리 종류입니다.", defaultValue: 1,
                        options: [0, 1], optionLabels: ["또렷하게", "투명하게"], apply: { _ in rebuildBar() }, group: "모양"),
            SettingSpec(key: Glass.frostKey, type: .number, category: "바", title: "투명 글래스 밑 흐림",
                        help: "투명 글래스일 때 뒤 글씨가 비쳐 읽기 어렵지 않게 젖빛 블러를 깝니다.", defaultValue: 1.0,
                        options: Glass.frostLevels.map { $0.1 }, optionLabels: Glass.frostLevels.map { $0.0 },
                        apply: { _ in PreviewController.shared.resetPanel() }, group: "모양",
                        enabledIf: { (UserDefaults.standard.object(forKey: Glass.styleKey) as? Int ?? 1) == 1 }),
            SettingSpec(key: Keys.centered, type: .bool, category: "바", title: "아이콘 가운데 정렬",
                        help: "Windows 11처럼 앱 아이콘을 가운데로 모읍니다.", defaultValue: false,
                        apply: { BarModel.shared.centered = ($0 as? Bool) ?? false }, group: "배치"),
            SettingSpec(key: Keys.fitWindows, type: .bool, category: "바", title: "창이 바를 덮지 않게 맞추기",
                        help: "창 아래 끝을 바 윗선에 맞춥니다.", defaultValue: true,
                        apply: { BarModel.shared.fitWindows = ($0 as? Bool) ?? true }, group: "배치"),

            // 앱 표시
            SettingSpec(key: Keys.hideEmptyApps, type: .bool, category: "앱 표시", title: "창 없는 앱 숨기기",
                        help: "창이 하나도 없는 실행 중인 앱을 바에서 뺍니다. 고정 앱과 아래 '항상 표시' 앱은 예외입니다.", defaultValue: true,
                        apply: { BarModel.shared.hideEmptyApps = ($0 as? Bool) ?? true }, group: "보일 앱"),
            SettingSpec(key: Keys.perScreen, type: .bool, category: "앱 표시", title: "화면마다 그 화면의 앱만",
                        help: "모니터가 여러 대일 때 켜진 앱은 창이 있는 화면의 바에만 보입니다. 실행 안 한 고정 앱은 모든 바에 보입니다.",
                        defaultValue: false, apply: { BarModel.shared.appsPerScreen = ($0 as? Bool) ?? false }, group: "보일 앱"),
            SettingSpec(key: Keys.pinned, type: .stringList, category: "앱 표시", title: "고정 항목",
                        help: "바에 고정한 앱의 .app 경로와 구분선(divider:<uuid>)을 순서대로 적습니다. 보통은 바에서 끌어서 다룹니다.",
                        defaultValue: ["/System/Library/CoreServices/Finder.app"],
                        apply: { BarModel.shared.pinnedEntries = ($0 as? [String]) ?? [] }, advanced: true),
            SettingSpec(key: Keys.alwaysShow, type: .stringList, category: "앱 표시", title: "항상 보일 앱",
                        help: "창이 없어도 바에 남길 앱의 .app 경로 목록입니다.", defaultValue: [String](),
                        apply: { BarModel.shared.alwaysShow = Set(($0 as? [String]) ?? []) }, advanced: true, listKind: .apps),

            SettingSpec(key: Keys.stash, type: .stringList, category: "앱 표시", title: "미디어 상자",
                        help: "바 오른쪽 미디어 상자에 넣을 앱입니다. 누르면 위로 격자가 열립니다. 바에서 앱을 끌어다 넣고, 우클릭으로 넣고 뺄 수도 있습니다.",
                        defaultValue: [String](), apply: { BarModel.shared.stash = ($0 as? [String]) ?? [] }, listKind: .apps),

            SettingSpec(key: TuckHost.shownKey, type: .bool, category: "앱 표시", title: "접는 칸 손잡이",
                        help: "앱 줄 오른쪽 끝에 손잡이를 둡니다. 누르면 접어 둔 앱이 옆으로 펼쳐집니다. 넣어 둔 앱이 있으면 꺼도 보입니다.",
                        defaultValue: true),
            SettingSpec(key: Keys.tucked, type: .stringList, category: "앱 표시", title: "접는 칸",
                        help: "앱 줄에서 접어 둘, 잘 안 쓰는 앱입니다. 바에서 앱을 손잡이로 끌어다 넣고, 우클릭으로 넣고 뺄 수도 있습니다.",
                        defaultValue: [String](), apply: { BarModel.shared.tucked = ($0 as? [String]) ?? [] }, listKind: .apps),

            // 창 미리보기
            SettingSpec(key: Keys.thumbnails, type: .bool, category: "창 미리보기", title: "아이콘에 올리면 창 썸네일",
                        help: "바 아이콘에 마우스를 올리면 그 앱의 창 썸네일을 보여 줍니다. 화면 기록 권한이 필요합니다.", defaultValue: true,
                        apply: { BarModel.shared.thumbnailsEnabled = ($0 as? Bool) ?? true }),
            SettingSpec(key: Keys.hoverDelay, type: .number, category: "창 미리보기", title: "뜨기까지 지연",
                        help: "아이콘에 마우스를 올린 뒤 미리보기가 뜨기까지 기다리는 시간입니다.", defaultValue: 0.35, range: 0.05...1.2,
                        apply: { BarModel.shared.hoverDelay = ($0 as? Double) ?? 0.35 }, format: ms),

            // 창 전환(알트탭)
            SettingSpec(key: SwitcherPrefs.enabled, type: .bool, category: "창 전환", title: "알트탭으로 창 전환",
                        help: "수정키+Tab을 누르고 있는 동안 창을 늘어놓고, 손을 떼면 고른 창으로 갑니다. 손쉬운 사용 권한이 필요합니다.",
                        defaultValue: true, apply: { _ in WindowSwitcher.shared.syncTap() }, group: "단축키"),
            SettingSpec(key: NotifPrefs.enabled, type: .bool, category: "바", title: "알림 모아보기",
                        help: "macOS 알림 기록을 읽어 고른 앱의 알림을 트레이 왼쪽 칩과 패널에 앱별로 모아 본문 전체를 보여 줍니다. 전체 디스크 접근 권한이 필요합니다. 오른쪽 위 배너를 없애려면 시스템 설정 → 알림에서 그 앱의 배너 스타일을 '없음'으로 두세요.",
                        defaultValue: true, apply: { _ in NotifCenter.shared.reload(force: true) }, group: "칩"),
            SettingSpec(key: NotifPrefs.apps, type: .stringList, category: "바", title: "모아 볼 앱",
                        help: "비워 두면 모든 앱의 알림을 모읍니다.", defaultValue: [String](),
                        apply: { _ in NotifCenter.shared.reload(force: true) }, group: "칩", listKind: .apps),
            SettingSpec(key: NotifPrefs.summarize, type: .bool, category: "바", title: "알림 AI 요약",
                        help: "안 읽은 알림을 채널별로 로컬 codex CLI에 보내 한두 문장 요약과 '직접 손대야 할 메시지 수'를 받습니다. 칩의 주황 배지와 패널 맨 앞 카드에 나옵니다. 알림 본문이 codex(ChatGPT 계정)로 나갑니다.",
                        defaultValue: true, apply: { _ in NotifSummarizer.shared.schedule(delay: 0.5) }, group: "칩",
                        enabledIf: { flag(NotifPrefs.enabled, true) }),
            SettingSpec(key: NCPress.prefKey, type: .bool, category: "바", title: "알림 센터의 원래 알림으로 열기",
                        help: "알림을 누르면 알림 센터에 남아 있는 원래 알림을 대신 눌러, 앱이 원래 가던 곳(채팅방·스레드)으로 엽니다. 알림 센터에서 지워진 알림은 딥링크로 엽니다.",
                        defaultValue: true, group: "칩", enabledIf: { flag(NotifPrefs.enabled, true) }),
            SettingSpec(key: NCPress.closePrefKey, type: .bool, category: "바", title: "알림 센터와 읽음 맞추기",
                        help: "Agua에서 치우거나 읽음으로 한 알림(원래 앱에서 그 대화를 봐서 읽음이 된 것 포함)을 macOS 알림 센터에서도 닫습니다.",
                        defaultValue: true, group: "칩", enabledIf: { flag(NotifPrefs.enabled, true) }),
            SettingSpec(key: NotifPrefs.model, type: .string, category: "바", title: "요약 모델",
                        help: "codex exec -m 에 넘길 모델입니다. reasoning은 low로 고정합니다. 비우면 gpt-6.2-sol.", defaultValue: "gpt-6.2-sol",
                        group: "칩", enabledIf: { flag(NotifPrefs.summarize, true) }),
            SettingSpec(key: ChipPrefs.agentChip, type: .bool, category: "바", title: "에이전트 진행·결정 칩",
                        help: "에이전트가 aguactl status로 보낸 진행 상황과 aguactl ask로 보낸 결정 요청을 트레이에 칩으로 띄웁니다. 누르면 결정함이 열립니다.",
                        defaultValue: true, group: "칩"),
            SettingSpec(key: ChipPrefs.meetingChip, type: .bool, category: "바", title: "회의 카운트다운",
                        help: "화상 회의 링크나 참석자가 있는 일정이 곧 시작하면 트레이에 남은 시간을 띄우고, 회의 중에는 결정 요청 알림을 모아 뒀다가 끝나면 알립니다. 캘린더 권한이 필요합니다.",
                        defaultValue: true, apply: { _ in MeetingClock.shared.tick() }, group: "칩"),
            SettingSpec(key: ChipPrefs.meetingLead, type: .number, category: "바", title: "회의 몇 분 전부터",
                        help: "회의 칩이 뜨기 시작하는 시점입니다.", defaultValue: 10.0, range: 1...60,
                        apply: { _ in MeetingClock.shared.tick() }, group: "칩", enabledIf: { flag(ChipPrefs.meetingChip, true) },
                        format: { "\(Int($0))분" }),
            SettingSpec(key: ChipPrefs.meetingPauseMusic, type: .bool, category: "바", title: "회의 칩으로 들어가면 음악 멈춤",
                        help: "회의 칩을 눌러 회의에 들어갈 때 재생 중인 음악을 일시정지합니다.", defaultValue: true, group: "칩",
                        enabledIf: { flag(ChipPrefs.meetingChip, true) }),
            SettingSpec(key: WaitCyclePrefs.enabled, type: .bool, category: "창 전환", title: "⌥Esc로 대기 세션 순회",
                        help: "누를 때마다 입력을 기다리는 AI 세션을 하나씩 엽니다. 다 돌면 처음 보던 창으로 돌아오고, ⌥⇧Esc는 바로 돌아갑니다.",
                        defaultValue: true, apply: { _ in WindowSwitcher.shared.syncTap() }, group: "단축키"),
            SettingSpec(key: WaitCyclePrefs.includeScanned, type: .bool, category: "창 전환", title: "예약 작업 세션도 순회",
                        help: "끄면 직접 연 세션만 돕니다. 켜면 예약 작업([매일] …)처럼 기록에만 남은 대기 세션도 돕니다.",
                        defaultValue: false, group: "단축키", enabledIf: { flag(WaitCyclePrefs.enabled, true) }),
            SettingSpec(key: SwitcherPrefs.modifier, type: .string, category: "창 전환", title: "수정키",
                        help: "⌘을 고르면 macOS 기본 앱 전환기(⌘Tab)를 대신합니다.",
                        defaultValue: "option", options: ["option", "command"], optionLabels: ["⌥ Option", "⌘ Command"], group: "단축키",
                        enabledIf: { flag(SwitcherPrefs.enabled, true) }),
            SettingSpec(key: SwitcherPrefs.sameAppKey, type: .bool, category: "창 전환", title: "수정키+`로 같은 앱 창끼리 돌기",
                        help: "지금 앞에 있는 앱의 창끼리만 돕니다.", defaultValue: true, group: "단축키",
                        enabledIf: { flag(SwitcherPrefs.enabled, true) }),
            SettingSpec(key: SwitcherPrefs.layout, type: .string, category: "창 전환", title: "보기",
                        help: "격자는 카드, 목록은 아이콘·제목 한 줄씩(번호 1~9로 바로 이동)입니다.",
                        defaultValue: "grid", options: ["grid", "list"], optionLabels: ["격자", "목록"], group: "보기"),
            SettingSpec(key: SwitcherPrefs.thumbnails, type: .bool, category: "창 전환", title: "창 썸네일",
                        help: "끄면 큰 아이콘 타일만 보여 줍니다(화면 기록 권한 불필요).", defaultValue: true, group: "보기",
                        enabledIf: { str(SwitcherPrefs.layout) != "list" }),
            SettingSpec(key: SwitcherPrefs.listPreview, type: .bool, category: "창 전환", title: "목록 옆 미리보기",
                        help: "목록 보기에서 고른 창의 모습을 오른쪽 카드에 크게 보여 줍니다(화면 기록 권한 필요).", defaultValue: true, group: "보기",
                        enabledIf: { str(SwitcherPrefs.layout) == "list" }),
            SettingSpec(key: SwitcherPrefs.thumbSize, type: .string, category: "창 전환", title: "썸네일 크기",
                        help: "격자 보기 카드 크기입니다.", defaultValue: "medium",
                        options: ["small", "medium", "large"], optionLabels: ["작게", "보통", "크게"], group: "보기",
                        enabledIf: { str(SwitcherPrefs.layout) != "list" && flag(SwitcherPrefs.thumbnails, true) }),
            SettingSpec(key: SwitcherPrefs.unit, type: .string, category: "창 전환", title: "한 칸 단위",
                        help: "창마다 한 칸, 또는 앱마다 한 칸(가장 앞 창으로 이동, 창 개수 표시)입니다.",
                        defaultValue: "windows", options: ["windows", "apps"], optionLabels: ["창", "앱"], group: "보기"),
            SettingSpec(key: SwitcherPrefs.scope, type: .string, category: "창 전환", title: "보일 창",
                        help: "모든 화면의 창, 또는 마우스가 있는 화면의 창만 보여 줍니다.",
                        defaultValue: "all", options: ["all", "screen"], optionLabels: ["모든 화면", "현재 화면"], group: "넣을 창"),
            SettingSpec(key: SwitcherPrefs.minimized, type: .bool, category: "창 전환", title: "최소화된 창",
                        help: "목록 끝에 넣습니다.", defaultValue: true, group: "넣을 창"),
            SettingSpec(key: SwitcherPrefs.hidden, type: .bool, category: "창 전환", title: "가린(⌘H) 앱의 창",
                        help: "고르면 그 앱을 다시 보이게 합니다.", defaultValue: true, group: "넣을 창"),
            SettingSpec(key: SwitcherPrefs.windowless, type: .bool, category: "창 전환", title: "창 없는 앱",
                        help: "실행 중이지만 창이 없는 앱도 끝에 넣고, 고르면 새 창을 엽니다.", defaultValue: false, group: "넣을 창"),
            SettingSpec(key: SwitcherPrefs.exclude, type: .stringList, category: "창 전환", title: "뺄 앱",
                        help: "전환기에 넣지 않을 앱입니다.", defaultValue: [String](), group: "넣을 창", listKind: .apps),
            SettingSpec(key: SwitcherPrefs.mouse, type: .string, category: "창 전환", title: "마우스",
                        help: "올리면: 커서를 움직여 올린 항목을 고릅니다(뜰 때 커서 밑 항목은 무시). 누르면: 눌러야 고르고 이동합니다.",
                        defaultValue: "hover", options: ["hover", "click", "off"], optionLabels: ["올리면 고르기", "누르면 이동", "안 씀"], group: "동작"),
            SettingSpec(key: SwitcherPrefs.screen, type: .string, category: "창 전환", title: "띄울 화면",
                        help: "전환기 패널을 어느 모니터 가운데에 띄울지입니다. 떠 있는 동안에는 옮겨 다니지 않습니다.",
                        defaultValue: "mouse", options: ["mouse", "active", "main"], optionLabels: ["마우스 화면", "앞 창 화면", "주 화면"], group: "동작"),
            SettingSpec(key: SwitcherPrefs.delay, type: .number, category: "창 전환", title: "표시 지연",
                        help: "이 시간 안에 손을 떼면 패널 없이 바로 직전 창으로 갑니다.", defaultValue: 0.13, range: 0...0.6,
                        group: "동작", format: ms),

            // 시작 메뉴
            SettingSpec(key: RepoScanner.rootsKey, type: .stringList, category: "시작 메뉴", title: "레포 폴더",
                        help: "이 폴더 아래(두 단계까지)의 git 레포를 '레포' 칸에 보여 줍니다.", defaultValue: [NSHomeDirectory() + "/Developer"],
                        apply: { _ in RepoScanner.shared.refresh() }, group: "찾을 곳", listKind: .folders),
            SettingSpec(key: FileSearch.rootsKey, type: .stringList, category: "시작 메뉴", title: "파일 폴더",
                        help: "최근 파일과 파일 검색에 쓰는 폴더입니다(다섯 단계까지).",
                        defaultValue: ["Downloads", "Desktop", "Documents"].map { NSHomeDirectory() + "/" + $0 },
                        group: "찾을 곳", listKind: .folders),
            SettingSpec(key: ElsewhereStartProvider.linearKey, type: .string, category: "시작 메뉴", title: "Linear 워크스페이스",
                        help: "'Linear 검색'이 여는 linear.app/<이름>입니다.", defaultValue: "", group: "다른 곳에서 찾기"),
            SettingSpec(key: PinnedStartProvider.key, type: .stringList, category: "시작 메뉴", title: "시작 메뉴 고정 앱",
                        help: "'고정됨'에 보일 .app 경로입니다. 비우면 바 고정 앱을 씁니다. 보통은 시작 메뉴에서 우클릭으로 다룹니다.",
                        defaultValue: [String](), advanced: true, listKind: .apps),

            // 음악
            SettingSpec(key: MusicPrefs.trayInfo, type: .bool, category: "음악", title: "트레이에 곡 정보",
                        help: "끄면 이전·재생·다음 버튼만 둡니다.", defaultValue: true, group: "트레이"),
            SettingSpec(key: MusicPrefs.trayCompact, type: .bool, category: "음악", title: "자리 없으면 트레이 미디어 접기",
                        help: "화면마다 따로 판단합니다. 앱 알약과 겹칠 만큼 좁은 화면에서만 앨범아트와 재생 버튼만 두고, 마우스를 올리면 곡 정보와 이전·다음 버튼을 펼칩니다.", defaultValue: true, group: "트레이"),
            SettingSpec(key: MusicPrefs.wave, type: .bool, category: "음악", title: "바 배경에 앨범아트 흐르기",
                        help: "곡이 있으면 트레이 알약 배경에 앨범아트를 늘여 천천히 움직이게 합니다.", defaultValue: true, group: "트레이"),
            SettingSpec(key: MusicPrefs.artSpread, type: .number, category: "음악", title: "앨범아트 번짐 길이",
                        help: "트레이 알약 너비에서 앨범아트가 번지는 비율입니다.", defaultValue: 0.85, range: 0.3...1, group: "트레이",
                        enabledIf: { flag(MusicPrefs.wave, true) }, format: pct),
            SettingSpec(key: MusicPrefs.artFade, type: .bool, category: "음악", title: "곡 바뀔 때 부드럽게",
                        help: "곡이 바뀌면 앨범아트를 페이드로 바꿉니다.", defaultValue: true, group: "트레이"),
            SettingSpec(key: MusicPrefs.cardBackdrop, type: .bool, category: "음악", title: "앨범아트 배경",
                        help: "미디어 카드에 흐린 앨범아트를 깔아 곡 색을 띠게 합니다.", defaultValue: true, group: "미디어 카드"),
            SettingSpec(key: MusicPrefs.cardVolume, type: .bool, category: "음악", title: "볼륨 줄",
                        help: "미디어 카드 아래에 시스템 볼륨 슬라이더를 둡니다.", defaultValue: true, group: "미디어 카드"),

            // 위젯(켜고 끄기는 위젯 화면의 토글로, 여기 목록은 고급용)
            SettingSpec(key: WidgetHost.disabledKey, type: .stringList, category: "위젯", title: "끈 위젯",
                        help: "끈 위젯 id 목록입니다. 기본 위젯은 sessions, music, actions, 스크립트 위젯은 파일 이름입니다.",
                        defaultValue: [String](),
                        apply: { v in
                            let off = Set((v as? [String]) ?? [])
                            for w in WidgetHost.shared.widgets { WidgetHost.shared.set(w.id, on: !off.contains(w.id)) }
                        }, advanced: true),
            SettingSpec(key: AppActionsWidget.autoKey, type: .bool, category: "위젯", title: "메뉴에서 '새 …' 액션 자동 수집",
                        help: "실행 중인 앱의 파일 메뉴에서 '새 …' 항목을 앱 액션으로 가져옵니다.", defaultValue: true,
                        apply: { _ in WidgetHost.shared.changed() }, advanced: true),
        ]
    }

    static func spec(_ key: String) -> SettingSpec? { all.first { $0.key == key } }

    static var schemaJSON: [String: Any] {
        ["app": "Agua", "bundleID": Bundle.main.bundleIdentifier ?? "agua", "version": schemaVersion,
         "settings": all.map(\.json)]
    }

    static func set(_ key: String, _ raw: Any) -> Result<Any, SettingError> {
        guard let s = spec(key) else { return .failure(.init("모르는 설정입니다: \(key)")) }
        switch s.coerce(raw) {
        case .failure(let e): return .failure(e)
        case .success(let v):
            UserDefaults.standard.set(v, forKey: key)
            s.apply?(v)
            return .success(v)
        }
    }

    static func reset(_ key: String) -> Result<Any, SettingError> {
        guard let s = spec(key) else { return .failure(.init("모르는 설정입니다: \(key)")) }
        UserDefaults.standard.removeObject(forKey: key)
        s.apply?(s.defaultValue)
        return .success(s.defaultValue)
    }

    // MARK: 내보내기

    static func writeSchema(to url: URL) {
        if let d = try? JSONSerialization.data(withJSONObject: schemaJSON, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: url)
        }
    }

    static var markdown: String {
        var out = "# Agua 설정\n\n"
        out += "이 문서는 `Sources/SettingsSpec.swift`에서 빌드할 때 만들어집니다. 직접 고치지 말고 그 파일을 고치세요.\n\n"
        out += "읽기·바꾸기는 `aguactl`로 합니다. 예: `aguactl get altTabModifier`, `aguactl set barTheme pill`, `aguactl reset barTheme`.\n\n"
        var cats: [String] = []
        for s in all where !cats.contains(s.category) { cats.append(s.category) }
        for c in cats {
            out += "## \(c)\n\n| 키 | 형식 | 기본값 | 설명 |\n|---|---|---|---|\n"
            for s in all where s.category == c {
                var t = s.type.rawValue
                if let o = s.options {
                    t += ": " + zip(o.map { "`\($0)`" }, s.optionLabels ?? o.map { _ in "" }).map { $1.isEmpty ? $0 : "\($0) \($1)" }.joined(separator: ", ")
                }
                if let r = s.range { t += " (\(r.lowerBound)…\(r.upperBound))" }
                let def: String = {
                    if let a = s.defaultValue as? [String] { return a.isEmpty ? "[]" : a.map { $0.replacingOccurrences(of: NSHomeDirectory(), with: "~") }.joined(separator: ", ") }
                    return "\(s.defaultValue)"
                }()
                let g = s.group.isEmpty ? "" : "\(s.group) · "
                out += "| `\(s.key)` | \(t) | \(def) | \(g)**\(s.title)** — \(s.help) |\n"
            }
            out += "\n"
        }
        return out
    }
}

// MARK: 제어 신호
// aguactl → DistributedNotification "<번들 ID>.control", object = JSON 문자열
//   {"id": "...", "op": "set|reset|start|switcher|media|ping", "key": "...", "value": ...}
// 결과는 ~/Library/Application Support/AppBar/control/<id>.json 에 {"ok": true, "value": ...} 또는 {"ok": false, "error": "..."}.

enum ControlChannel {
    static let name = Notification.Name((Bundle.main.bundleIdentifier ?? "agua") + ".control")
    static var replyDir: URL {
        let u = WidgetHost.supportDir.appendingPathComponent("control", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func install() {
        SettingsSpec.writeSchema(to: WidgetHost.supportDir.appendingPathComponent("settings-schema.json"))
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { n in
            guard let s = n.object as? String, let d = s.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            handle(o)
        }
    }

    static func handle(_ o: [String: Any]) {
        let id = (o["id"] as? String) ?? UUID().uuidString
        let op = (o["op"] as? String) ?? ""
        var reply: [String: Any] = ["ok": true]
        func fail(_ m: String) { reply = ["ok": false, "error": m] }
        switch op {
        case "ping":
            reply["pid"] = ProcessInfo.processInfo.processIdentifier
            reply["altTabKeys"] = WindowSwitcher.shared.tapInstalled
            reply["accessibility"] = AXIsProcessTrusted()
            reply["loginItem"] = SMAppService.mainApp.status == .enabled
            reply["name"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "?"
            reply["path"] = Bundle.main.bundlePath
        case "set":
            guard let key = o["key"] as? String, let v = o["value"] else { fail("key와 value가 필요합니다"); break }
            switch SettingsSpec.set(key, v) { case .success(let nv): reply["value"] = nv; case .failure(let e): fail(e.message) }
        case "reset":
            guard let key = o["key"] as? String else { fail("key가 필요합니다"); break }
            switch SettingsSpec.reset(key) { case .success(let nv): reply["value"] = nv; case .failure(let e): fail(e.message) }
        case "start":
            AppDelegate.shared.openStart(query: o["value"] as? String ?? "")
        case "switcher":
            if (o["value"] as? String) == "close" { WindowSwitcher.shared.cancel() } else { WindowSwitcher.shared.showSticky() }
        case "settings":
            AppDelegate.shared.openSettings()
            if let pane = o["value"] as? String, !pane.isEmpty {
                guard SettingsSpec.panes.contains(where: { $0.name == pane }) else {
                    fail("모르는 영역입니다: \(pane) (" + SettingsSpec.panes.map(\.name).joined(separator: ", ") + ")"); break
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    NotificationCenter.default.post(name: .settingsPane, object: pane)
                }
            }
        case "nccheck":
            // 안 읽은 채널의 맨 위 알림이 알림 센터에 남아 있는지, 없으면 딥링크가 있는지
            let nc = NotifCenter.shared
            let tops = nc.unreadChannels.compactMap { $0.items.first }
            let found = NCPress.allIDs(expandApps: Set(tops.map { NotifCenter.appName($0.bundle) }))
            reply["stacks"] = found.stacks
            reply["ncCount"] = found.ids.count
            reply["rows"] = tops.map { n in
                ["app": NotifCenter.appName(n.bundle), "ch": String(n.channelName.prefix(24)), "uuid": n.uuid.isEmpty ? "-" : String(n.uuid.prefix(8)),
                 "inNC": found.ids.contains(n.uuid), "route": n.route.map { ($0.scheme ?? "") + "://" + ($0.host ?? "") } ?? "-",
                 "age": Int(Date().timeIntervalSince(n.date) / 60)] as [String: Any]
            }
        case "ncprobe":
            // 검증용: value가 "close:<uuid>[:앱 이름]"이면 그 알림을 알림 센터에서 닫는다
            if let v = o["value"] as? String, v.hasPrefix("close:") {
                let parts = v.dropFirst(6).split(separator: ":", maxSplits: 1).map(String.init)
                NCPress.close(uuids: [parts[0]], appNames: parts.count > 1 ? [parts[1]] : [])
            }
            reply["alerts"] = NCPress.probe()
            reply["lastClose"] = NCPress.lastClose
            reply["ncWindows"] = NCPress.lastWindows
        case "hoverdebug":
            reply["views"] = HoverTrackView.debugDump()
        case "media":
            AppDelegate.shared.openMediaCard()
        case "battery":
            TrayPanelHost.toggle(.battery, fromCLI: true)
        case "stash":
            // 미디어 상자를 3초 펼쳐 본다(마우스를 쓰지 않는 확인용)
            StashHost.shared.peek()
            reply["stash"] = BarModel.shared.stashItems.map(\.name)
        case "tuck":
            // 접는 칸을 잠깐 펼쳐 본다(저절로 접힌다)
            TuckHost.shared.peek()
            reply["tuck"] = BarModel.shared.tuckedItems.map(\.name)
        case "clock":
            TrayPanelHost.toggle(.clock, fromCLI: true)
        case "status":
            // aguactl status: 진행 칩. value 사전: id, text, detail, progress, state(running|done|failed|clear), cwd
            let v = o["value"] as? [String: Any] ?? [:]
            let sid = (v["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ((v["cwd"] as? String).map { ($0 as NSString).lastPathComponent } ?? "default")
            let state = v["state"] as? String ?? "running"
            if state == "clear" { AgentInbox.shared.clearStatus(id: sid); reply["id"] = sid; break }
            guard ["running", "done", "failed"].contains(state) else { fail("state는 running·done·failed·clear 중 하나입니다"); break }
            let st = AgentInbox.shared.setStatus(id: sid, text: v["text"] as? String ?? "", detail: v["detail"] as? String ?? "",
                                                 progress: (v["progress"] as? NSNumber)?.doubleValue, state: state, cwd: v["cwd"] as? String ?? "")
            reply.merge(AgentInbox.json(st)) { $1 }
        case "ask":
            let v = o["value"] as? [String: Any] ?? [:]
            guard let q = v["question"] as? String, !q.isEmpty else { fail("질문이 필요합니다"); break }
            let d = AgentInbox.shared.ask(question: q, options: v["options"] as? [String] ?? [], context: v["context"] as? String ?? "",
                                          cwd: v["cwd"] as? String ?? "", id: (v["id"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            reply.merge(AgentInbox.json(d)) { $1 }
        case "answer":
            guard let did = o["value"] as? String, let d = AgentInbox.shared.decision(did) else { fail("그런 결정 요청이 없습니다"); break }
            reply.merge(AgentInbox.json(d)) { $1 }
        case "decide":
            let v = o["value"] as? [String: Any] ?? [:]
            guard let did = v["id"] as? String, AgentInbox.shared.answer(id: did, value: v["answer"] as? String ?? "") else { fail("그런 결정 요청이 없습니다"); break }
        case "notifs":
            // 알림 모아보기: value 없음=목록, open=패널, read=모두 읽음
            let nc = NotifCenter.shared
            switch o["value"] as? String ?? "" {
            case "open": NotifPanelHost.toggle(from: .zero)
            case let v where v.hasPrefix("app:"):
                // 앱 알약을 누른 것과 같다(app:<번들 id>)
                NotifPanelHost.toggle(from: .zero, app: String(v.dropFirst(4)))
            case let v where v.hasPrefix("click:"):
                // 알림 카드를 누른 것과 같다(click:<rec_id>)
                if let id = Int64(v.dropFirst(6)), let n = nc.items.first(where: { $0.id == id }) { nc.open(n) }
            case "read": nc.markAllRead()
            case "pin": NotifPinHost.setPinned(true)
            case "unpin": NotifPinHost.setPinned(false)
            case "thin": NotifPinHost.setThin(true)
            case "wide": NotifPinHost.setThin(false)
            case "summarize": NotifSummarizer.shared.refresh(force: true)
            case "raw":
                // 읽기는 비동기라 한 번 부르고 잠시 뒤 다시 부르면 채워져 있다
                NotifCenter.dumpRaw = true
                nc.reload(force: true)
                reply["raw"] = nc.items.prefix(40).map { ["id": $0.id, "app": $0.bundle, "plist": NotifCenter.rawDump[$0.id] ?? ""] }
            case let v where v.hasPrefix("channel:"):
                // 검증용: 그 채널을 펼친 패널(channel:<key>, key는 notifs 목록의 channels[].key)
                NotifPanelHost.toggle(from: .zero, channel: String(v.dropFirst(8)))
            default:
                nc.reload(force: true)
                reply["permission"] = nc.permission
                reply["error"] = nc.lastError ?? NSNull()
                reply["unread"] = nc.unread.count
                reply["items"] = nc.items.prefix(30).map(NotifCenter.json)
                // 학습 점수(p=열어 볼 확률 추정, n=쌓인 신호)와 음소거
                reply["prior"] = NotifPrior.shared.table(nc.unreadChannels)
                reply["mutes"] = NotifMute.shared.list.map { ["key": $0.key, "label": $0.label, "left": $0.left] }
                reply["readSync"] = ReadSync.shared.log
                reply["panelLog"] = NotifPanelHost.log; reply["openLog"] = NotifCenter.shared.openLog
                let ai = NotifSummarizer.shared
                reply["summarizing"] = Array(ai.running)
                reply["summaryError"] = ai.lastError ?? NSNull()
                reply["channels"] = nc.unreadChannels.map { ch -> [String: Any] in
                    let s = ai.summary(ch)
                    return ["key": ch.key, "app": ch.bundle, "name": ch.name, "count": ch.items.count,
                            "summary": s?.0.summary ?? NSNull(), "attention": s?.0.attention ?? NSNull(), "fresh": s?.fresh ?? false]
                }
            }
        case "inbox-panel":
            InboxPanelHost.toggle(from: .zero)
        case "meeting-test":
            // 검증용 가짜 회의: value "시작까지 분,길이 분"(예 "3,2"). "off"면 지운다.
            let v = (o["value"] as? String ?? "3,2")
            if v == "off" { MeetingClock.shared.fake = nil; MeetingClock.shared.tick(); break }
            let n = v.split(separator: ",").compactMap { Double($0) }
            let start = Date().addingTimeInterval((n.first ?? 3) * 60)
            MeetingClock.shared.fake = .init(id: "fake", title: "가짜 회의(테스트)", start: start,
                                             end: start.addingTimeInterval((n.count > 1 ? n[1] : 2) * 60), link: nil)
            MeetingClock.shared.tick()
        case "inbox":
            reply["statuses"] = AgentInbox.shared.statuses.map(AgentInbox.json)
            reply["decisions"] = AgentInbox.shared.decisions.map(AgentInbox.json)
            let c = MeetingClock.shared
            c.tick()
            func mj(_ m: MeetingClock.Meeting?) -> Any { m.map { ["title": $0.title, "start": $0.start.timeIntervalSince1970, "end": $0.end.timeIntervalSince1970, "link": $0.link?.absoluteString ?? ""] as [String: Any] } ?? NSNull() }
            reply["meeting"] = ["calendar": CalendarFeed.shared.authorized, "next": mj(c.next), "current": mj(c.current),
                                "sources": CalendarFeed.shared.authorized ? CalendarFeed.shared.store.calendars(for: .event).map { "\($0.source.sourceType.rawValue):\($0.source.title.count)ch/\($0.title.count)ch" } : [],
                                "upcomingToday": CalendarFeed.shared.upcoming(limit: 50).count,
                                "next7days": CalendarFeed.shared.authorized ? CalendarFeed.shared.store.events(matching: CalendarFeed.shared.store.predicateForEvents(withStart: Date(), end: Date().addingTimeInterval(7 * 86400), calendars: nil)).count : 0] as [String: Any]
        case "waiting":
            // 대기 세션 순회: next(⌥Esc와 같다) | back(⌥⇧Esc) | list
            switch o["value"] as? String ?? "next" {
            case "back": reply.merge(WaitCycle.shared.back()) { $1 }
            case "unseen": WaitCycle.shared.clearSeen()
            case "skip":
                // AI 버튼의 '다음'과 같다: 대기열 첫 항목을 맨 뒤로
                let all = (WidgetHost.shared.widgets.first { $0.id == "sessions" } as? SessionsWidget)?.sessions ?? []
                if let f = SessionWatch.queue(inbox: AgentInbox.shared, sessions: all).first { SessionWatch.shared.skip(f) }
                reply["attention"] = SessionWatch.queue(inbox: AgentInbox.shared, sessions: all).map(\.id)
            case "list":
                reply["inCycle"] = WaitCycle.shared.inCycle
                reply["seen"] = WaitCycle.shared.seenCount
                let all = (WidgetHost.shared.widgets.first { $0.id == "sessions" } as? SessionsWidget)?.sessions ?? []
                reply["attention"] = SessionWatch.queue(inbox: AgentInbox.shared, sessions: all).map(\.id)
                reply["waiting"] = WaitCycle.shared.waiting().map {
                    ["id": $0.id, "tool": $0.tool, "title": $0.headline, "project": $0.project, "app": WaitCycle.appPath(for: $0)]
                }
            default: reply.merge(WaitCycle.shared.next()) { $1 }
            }
        case "agents":
            AppDelegate.shared.toggleAgents(from: .zero)
        case "preview":
            // 바의 앱 미리보기(창 고르기 모드)를 마우스 없이 연다. 값은 앱 이름 일부. 다시 부르면 닫는다.
            if PreviewController.shared.isVisible { PreviewController.shared.hide(); break }
            let q = (o["value"] as? String ?? "").lowercased()
            guard let item = BarModel.shared.appItems.first(where: { PreviewController.hasContent($0) && (q.isEmpty || $0.name.lowercased().contains(q)) }) else {
                fail("창이 있는 앱을 찾지 못했습니다: \(q)"); break
            }
            let bar = (NSScreen.main ?? NSScreen.screens[0]).frame
            PreviewController.shared.show(item, anchor: CGRect(x: bar.midX, y: bar.minY + BarView.pillHeight + 8, width: 0, height: 0), chooser: true)
        default:
            fail("모르는 명령입니다: \(op)")
        }
        let url = replyDir.appendingPathComponent(id.replacingOccurrences(of: "/", with: "_") + ".json")
        if let d = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]) { try? d.write(to: url) }
    }
}

/// 빌드 스크립트가 `AppBar --dump-schema <폴더>`로 불러 문서를 만든다(UI를 띄우지 않는다).
func dumpSchemaIfAsked() {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: "--dump-schema"), i + 1 < a.count else { return }
    let dir = URL(fileURLWithPath: a[i + 1], isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    SettingsSpec.writeSchema(to: dir.appendingPathComponent("settings-schema.json"))
    try? SettingsSpec.markdown.write(to: dir.appendingPathComponent("SETTINGS.md"), atomically: true, encoding: .utf8)
    // 저장소에 올라가는 문서라 이 맥의 홈 경로·번들 ID는 일반 표기로 바꾼다
    for f in ["settings-schema.json", "SETTINGS.md"] {
        let u = dir.appendingPathComponent(f)
        guard var t = try? String(contentsOf: u, encoding: .utf8) else { continue }
        let home = NSHomeDirectory()
        t = t.replacingOccurrences(of: home.replacingOccurrences(of: "/", with: "\\/"), with: "~")
            .replacingOccurrences(of: home, with: "~")
        if let b = Bundle.main.bundleIdentifier { t = t.replacingOccurrences(of: "\"bundleID\" : \"\(b)\"", with: "\"bundleID\" : \"<bundle id>\"") }
        try? t.write(to: u, atomically: true, encoding: .utf8)
    }
    exit(0)
}

extension Notification.Name { static let settingsPane = Notification.Name("AppBarSettingsPane") }
