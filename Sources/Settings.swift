import AppKit
import SwiftUI
import ServiceManagement

// MARK: - 시작 메뉴(앱 검색)

enum AppCatalog {
    static func all() -> [(name: String, path: String)] {
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        var out: [(String, String)] = []
        var seen = Set<String>()
        for d in dirs {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") {
                let path = d + "/" + f
                let name = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
                if seen.insert(name).inserted { out.append((name, path)) }
            }
        }
        return out.sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }
}

struct HoverRowStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(configuration.isPressed ? 0.18 : hover ? 0.09 : 0)))
            .onHover { hover = $0 }
    }
}

// MARK: - 설정 창
// 왼쪽 사이드바 = SettingsSpec.panes(영역), 오른쪽 = 그 영역의 설정을 소제목(group)별로.
// 대부분의 줄은 SettingsSpec에서 그대로 그린다(SpecPane). 설정 하나를 규격에 등록하면 여기·aguactl·문서에 함께 나타난다.
// 규격으로 표현하기 어려운 것(권한 상태, 앱별 '항상 표시' 목록, 위젯 목록)만 영역별로 손으로 덧붙인다.

struct SettingsView: View {
    @State private var pane: String? = "일반"

    var body: some View {
        NavigationSplitView {
            List(SettingsSpec.panes, id: \.name, selection: $pane) { p in
                Label(p.name, systemImage: p.symbol).tag(p.name)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 220)
        } detail: {
            detail(pane ?? "일반")
                .navigationTitle(pane ?? "일반")
        }
        .frame(minWidth: 780, minHeight: 560)
        .onReceive(NotificationCenter.default.publisher(for: .settingsPane)) { n in
            if let p = n.object as? String { pane = p }
        }
    }

    @ViewBuilder func detail(_ p: String) -> some View {
        switch p {
        case "일반": GeneralPane()
        case "앱 표시":
            SpecPane(category: p) { AppsExtra() }
        case "창 미리보기":
            SpecPane(category: p) {
                Section("권한") { PermissionRow.screen }
            }
        case "창 전환":
            SpecPane(category: p) {
                Section("권한") { PermissionRow.accessibility }
                Section("키") { SwitcherKeysHelp() }
            }
        case "시작 메뉴":
            SpecPane(category: p) {
                Section("권한") { PermissionRow.calendar; PermissionRow.fullDisk }
            }
        case "음악":
            SpecPane(category: p) { Section("상태") { MusicStatus() } }
        case "위젯": WidgetSettings()
        case "고급": AdvancedPane()
        default: SpecPane(category: p) { EmptyView() }
        }
    }
}

// MARK: 일반

struct GeneralPane: View {
    @State private var login = SMAppService.mainApp.status == .enabled
    var body: some View {
        Form {
            Section("시작") {
                SettingLine(title: "로그인하면 Agua 실행", help: "맥을 켜고 로그인하면 바가 자동으로 뜹니다.") {
                    Toggle("", isOn: Binding(get: { login }, set: { on in
                        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() } catch { NSLog("\(error)") }
                        login = SMAppService.mainApp.status == .enabled
                    })).toggleStyle(.switch).labelsHidden()
                }
            }
            Section("권한") {
                PermissionRow.accessibility
                PermissionRow.screen
                PermissionRow.calendar
                PermissionRow.fullDisk
            }
            Section("에이전트·터미널") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("모든 설정은 터미널에서도 읽고 바꿀 수 있습니다. 에이전트에게 맡길 때도 이 명령을 쓰면 됩니다.")
                        .font(.callout)
                    Text("aguactl list\naguactl set altTabLayout list\naguactl reset altTabLayout")
                        .font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                    HStack {
                        Button("설정 문서 열기") {
                            let u = WidgetHost.supportDir.appendingPathComponent("SETTINGS.md")
                            try? SettingsSpec.markdown.write(to: u, atomically: true, encoding: .utf8)
                            NSWorkspace.shared.open(u)
                        }
                        Button("설정 폴더 열기") { NSWorkspace.shared.open(WidgetHost.supportDir) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: 규격 기반 화면

final class SpecStore: ObservableObject {
    static let shared = SpecStore()
    @Published var tick = 0
    private var obs: Any?
    init() {
        obs = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.tick &+= 1
        }
    }
    func set(_ key: String, _ v: Any) { _ = SettingsSpec.set(key, v); tick &+= 1 }
    func reset(_ key: String) { _ = SettingsSpec.reset(key); tick &+= 1 }
}

/// 한 영역의 설정을 소제목별 Section으로 그리고, 끝에 extra Section들을 붙인다.
struct SpecPane<Extra: View>: View {
    let category: String
    @ViewBuilder var extra: Extra
    @ObservedObject var store = SpecStore.shared

    var body: some View {
        let specs = SettingsSpec.all.filter { $0.category == category && !$0.advanced }
        var groups: [String] = []
        for s in specs where !groups.contains(s.group) { groups.append(s.group) }
        return Form {
            ForEach(groups, id: \.self) { g in
                Section(g) {
                    ForEach(specs.filter { $0.group == g }, id: \.key) { SpecRow(spec: $0, store: store) }
                }
            }
            extra
        }
        .formStyle(.grouped)
        .id(store.tick)
    }
}

/// 왼쪽 제목·설명, 오른쪽 조작(시스템 설정과 같은 배치)
struct SettingLine<Control: View>: View {
    let title: String
    let help: String
    var changed = false
    var onReset: (() -> Void)? = nil
    @ViewBuilder var control: Control
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                    if changed, let onReset {
                        Button(action: onReset) { Image(systemName: "arrow.uturn.backward").font(.system(size: 10)) }
                            .buttonStyle(.borderless).foregroundStyle(.secondary).help("기본값으로")
                    }
                }
                if !help.isEmpty {
                    Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
    }
}

struct SpecRow: View {
    let spec: SettingSpec
    @ObservedObject var store: SpecStore

    var body: some View {
        let changed = UserDefaults.standard.object(forKey: spec.key) != nil && !NSDictionary(dictionary: ["v": spec.current]).isEqual(to: ["v": spec.defaultValue])
        let enabled = spec.enabledIf?() ?? true
        Group {
            if spec.type == .stringList {
                VStack(alignment: .leading, spacing: 8) {
                    SettingLine(title: spec.title, help: spec.help, changed: changed, onReset: { store.reset(spec.key) }) { EmptyView() }
                    SpecListEditor(spec: spec, store: store)
                }
            } else {
                SettingLine(title: spec.title, help: spec.help, changed: changed, onReset: { store.reset(spec.key) }) { control }
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .help(spec.key)
    }

    @ViewBuilder var control: some View {
        let cur = spec.current
        if let opts = spec.options {
            let labels = spec.optionLabels ?? opts.map { "\($0)" }
            let sel = Binding<Int>(
                get: {
                    opts.firstIndex { o in
                        if let a = o as? NSNumber, let b = cur as? NSNumber { return abs(a.doubleValue - b.doubleValue) < 1e-9 }
                        return "\(o)" == "\(cur)"
                    } ?? 0
                },
                set: { store.set(spec.key, opts[$0]) })
            if opts.count <= 3 && labels.allSatisfy({ $0.count <= 8 }) {
                Picker("", selection: sel) { ForEach(opts.indices, id: \.self) { Text(labels[$0]).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            } else {
                Picker("", selection: sel) { ForEach(opts.indices, id: \.self) { Text(labels[$0]).tag($0) } }
                    .pickerStyle(.menu).labelsHidden().fixedSize()
            }
        } else {
            switch spec.type {
            case .bool:
                Toggle("", isOn: Binding(get: { (cur as? Bool) ?? false }, set: { store.set(spec.key, $0) }))
                    .toggleStyle(.switch).labelsHidden()
            case .number, .integer:
                let r = spec.range ?? 0...1
                let v = (cur as? NSNumber)?.doubleValue ?? r.lowerBound
                HStack(spacing: 8) {
                    Slider(value: Binding(get: { v }, set: { store.set(spec.key, ($0 * 100).rounded() / 100) }), in: r)
                        .frame(width: 170)
                    Text(spec.format?(v) ?? String(format: "%.2f", v))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                }
            case .string:
                TextField("", text: Binding(get: { (cur as? String) ?? "" }, set: { store.set(spec.key, $0) }))
                    .textFieldStyle(.roundedBorder).frame(width: 200)
            case .stringList:
                EmptyView()
            }
        }
    }
}

/// 문자열 목록 편집: 줄마다 지우기 버튼, 아래에 '추가'(폴더·앱은 고르기 창, 그 외는 직접 입력)
struct SpecListEditor: View {
    let spec: SettingSpec
    @ObservedObject var store: SpecStore
    @State private var draft = ""

    var items: [String] { (spec.current as? [String]) ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, v in
                HStack(spacing: 8) {
                    if spec.listKind == .apps || v.hasSuffix(".app") {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: v)).resizable().frame(width: 18, height: 18)
                        Text(FileManager.default.displayName(atPath: v).replacingOccurrences(of: ".app", with: ""))
                    } else if spec.listKind == .folders {
                        Image(systemName: "folder").foregroundStyle(.secondary).frame(width: 18)
                        Text(v.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    } else {
                        Text(v).font(.system(size: 11.5, design: .monospaced))
                    }
                    Spacer()
                    Button { var a = items; a.remove(at: i); store.set(spec.key, a) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            if items.isEmpty { Text("비어 있음").font(.caption).foregroundStyle(.tertiary) }
            HStack {
                switch spec.listKind {
                case .folders:
                    Button("폴더 추가…") { pick(dirs: true) }
                case .apps:
                    Button("앱 추가…") { pick(dirs: false) }
                case .text:
                    TextField("추가할 값", text: $draft).textFieldStyle(.roundedBorder).frame(width: 260)
                        .onSubmit(addDraft)
                    Button("추가", action: addDraft).disabled(draft.isEmpty)
                }
            }
            .controlSize(.small)
        }
        .padding(.leading, 2)
    }

    func addDraft() {
        guard !draft.isEmpty else { return }
        store.set(spec.key, items + [(draft as NSString).expandingTildeInPath]); draft = ""
    }

    func pick(dirs: Bool) {
        let p = NSOpenPanel()
        p.canChooseDirectories = dirs
        p.canChooseFiles = !dirs
        p.allowsMultipleSelection = true
        if !dirs {
            p.allowedContentTypes = [.application]
            p.directoryURL = URL(fileURLWithPath: "/Applications")
        }
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK else { return }
        let add = p.urls.map(\.path).filter { !items.contains($0) }
        store.set(spec.key, items + add)
    }
}

// MARK: 고급(전체 검색)

struct AdvancedPane: View {
    @ObservedObject var store = SpecStore.shared
    @State private var query = ""
    var body: some View {
        let specs = SettingsSpec.all.filter { s in
            query.isEmpty || [s.title, s.help, s.key, s.category, s.group].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        var cats: [String] = []
        for s in specs where !cats.contains(s.category) { cats.append(s.category) }
        return VStack(spacing: 0) {
            TextField("설정 검색 (이름·설명·키)", text: $query).textFieldStyle(.roundedBorder).padding([.horizontal, .top], 16)
            Form {
                Section {
                    Text("모든 설정을 한곳에 모았습니다. 다른 화면에 없는 목록형 설정(고정 항목 등)도 여기서 고칩니다. 줄에 마우스를 올리면 aguactl 키가 보입니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(cats, id: \.self) { c in
                    Section(c) { ForEach(specs.filter { $0.category == c }, id: \.key) { SpecRow(spec: $0, store: store) } }
                }
                Section {
                    HStack {
                        Spacer()
                        Button("모든 설정 기본값으로…") {
                            let a = NSAlert()
                            a.messageText = "모든 설정을 기본값으로 되돌릴까요?"
                            a.informativeText = "고정 항목·항상 보일 앱 목록도 처음 상태로 돌아갑니다."
                            a.addButton(withTitle: "되돌리기"); a.addButton(withTitle: "취소")
                            if a.runModal() == .alertFirstButtonReturn { SettingsSpec.all.forEach { store.reset($0.key) } }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .id(store.tick)
        }
    }
}

// MARK: 영역별 덧붙임

struct PermissionRow: View {
    let title: String
    let help: String
    let ok: () -> Bool
    let fix: () -> Void
    @State private var granted = false
    var body: some View {
        SettingLine(title: title, help: help) {
            HStack(spacing: 8) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(granted ? Color.green : Color.orange)
                Text(granted ? "허용됨" : "필요").foregroundStyle(.secondary)
                if !granted { Button("열기") { fix(); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { granted = ok() } } }
            }
        }
        .onAppear { granted = ok() }
    }

    static var accessibility: PermissionRow {
        PermissionRow(title: "손쉬운 사용", help: "창 올리기·알트탭 키·창 맞추기에 씁니다.", ok: { AXIsProcessTrusted() }, fix: {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        })
    }
    static var screen: PermissionRow {
        PermissionRow(title: "화면 기록", help: "창 썸네일(미리보기·알트탭)에 씁니다.", ok: { CGPreflightScreenCaptureAccess() }, fix: {
            CGRequestScreenCaptureAccess()
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        })
    }
    static var fullDisk: PermissionRow {
        PermissionRow(title: "전체 디스크 접근", help: "알림 모아보기가 macOS 알림 기록을 읽는 데 씁니다. 허용한 뒤 Agua를 다시 켜 주세요.",
                      ok: { NotifCenter.shared.reload(force: true); return NotifCenter.shared.permission }, fix: {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        })
    }
    static var calendar: PermissionRow {
        PermissionRow(title: "캘린더", help: "시작 메뉴의 '오늘 일정'에 씁니다.", ok: { CalendarFeed.shared.authorized }, fix: {
            if CalendarFeed.shared.undetermined { CalendarFeed.shared.requestAccess() }
            else { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!) }
        })
    }
}

struct SwitcherKeysHelp: View {
    let keys: [(String, String)] = [
        ("Tab / ⇧Tab, 화살표", "고르기"), ("손 떼기 · Return", "고른 창으로"), ("Esc", "취소"),
        ("W", "고른 창 닫기"), ("Q", "고른 앱 종료"), ("H", "고른 앱 가리기"), ("1 ~ 9", "그 번호로 바로"),
    ]
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
            ForEach(keys, id: \.0) { k in
                GridRow {
                    Text(k.0).font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
                    Text(k.1).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct MusicStatus: View {
    @ObservedObject var np = NowPlaying.shared
    var body: some View {
        Text(np.helperOK ? (np.hasTrack ? "지금: \(np.title) — \(np.artist)" : "재생 중인 곡 없음")
                         : "재생 정보 도우미가 아직 응답하지 않았습니다")
            .font(.callout).foregroundStyle(.secondary)
    }
}

/// 앱 표시 화면 아래: 구분선 도구 + 앱별 '항상 표시'
struct AppsExtra: View {
    @ObservedObject var model = BarModel.shared
    @State private var query = ""
    var dividers: Int { model.pinnedEntries.filter(isDividerKey).count }

    var rows: [(path: String, name: String)] {
        var all = model.knownApps
        for p in model.alwaysShow where all[p] == nil {
            all[p] = FileManager.default.displayName(atPath: p).replacingOccurrences(of: ".app", with: "")
        }
        return all.map { ($0.key, $0.value) }
            .filter { query.isEmpty || $0.1.localizedCaseInsensitiveContains(query) }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    var body: some View {
        Section("구분선") {
            SettingLine(title: "구분선 \(dividers)개", help: "바에서 앱 아이콘이나 빈 곳을 우클릭해 넣고, 끌어서 옮기고, 마우스를 올려 ×로 지웁니다.") {
                HStack {
                    Button("끝에 추가") { model.addDividerAtEnd() }
                    Button("모두 지우기") { model.removeAllDividers() }.disabled(dividers == 0)
                }
            }
        }
        Section {
            TextField("앱 검색", text: $query).textFieldStyle(.roundedBorder)
            ForEach(rows, id: \.path) { r in
                HStack(spacing: 8) {
                    Image(nsImage: model.icon(for: r.path)).resizable().frame(width: 20, height: 20)
                    Text(r.name)
                    if model.pinnedEntries.contains(r.path) { Text("고정됨").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { model.alwaysShow.contains(r.path) || model.pinnedEntries.contains(r.path) },
                        set: { model.setAlwaysShow(r.path, $0) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                        .disabled(!model.hideEmptyApps || model.pinnedEntries.contains(r.path))
                }
            }
        } header: {
            HStack {
                Text("창이 없어도 항상 보일 앱")
                Spacer()
                Button("모두 해제") { model.alwaysShow.removeAll() }.disabled(model.alwaysShow.isEmpty).controlSize(.small)
            }
        } footer: {
            Text(model.hideEmptyApps ? "고정한 앱은 늘 보입니다." : "'창 없는 앱 숨기기'가 꺼져 있어 지금은 모든 실행 중인 앱이 보입니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - 위젯 설정

struct WidgetSettings: View {
    @ObservedObject var host = WidgetHost.shared
    @State private var auto = (WidgetHost.shared.widgets.first { $0 is AppActionsWidget } as? AppActionsWidget)?.autoFromMenus ?? true

    var body: some View {
        Form {
            Section {
                Text("위젯은 앱 아이콘에 숫자를 붙이거나, 호버 오버레이에 자기 화면과 액션을 넣는 플러그인입니다. 하나씩 켜고 끌 수 있습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("위젯") {
                ForEach(host.widgets, id: \.id) { w in
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(isOn: Binding(get: { host.isOn(w.id) }, set: { host.set(w.id, on: $0) })) {
                            Label(w.name, systemImage: w.symbol).font(.body.weight(.medium))
                        }
                        Text(w.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        detail(w)
                    }
                    .padding(.vertical, 3)
                }
            }
            Section("스크립트 위젯") {
                Text("widgets 폴더에 JSON 하나를 넣으면 위젯 하나가 생깁니다. 명령이 JSON(badge, items)을 출력하면 그대로 배지와 목록이 됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("폴더 열기") { NSWorkspace.shared.open(ScriptWidget.folder) }
                    Button("다시 읽기") { host.reloadScripts() }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder func detail(_ w: AppWidget) -> some View {
        if let s = w as? SessionsWidget, host.isOn(w.id) {
            let working = s.sessions.filter(\.working).count
            Text("지금 최근 6시간 세션 \(s.sessions.count)개(작업 중 \(working)) · 기록 갱신 \(s.newest.map { relativeAge($0.timeIntervalSince1970) } ?? "없음")")
                .font(.caption).monospacedDigit()
        } else if let a = w as? AppActionsWidget, host.isOn(w.id) {
            Toggle("실행 중인 앱의 '파일' 메뉴에서 '새 …' 항목 자동으로 가져오기", isOn: Binding(
                get: { auto }, set: { auto = $0; a.autoFromMenus = $0 }))
                .font(.caption)
            HStack {
                Text("actions.json · 직접 정한 액션 \(a.configuredCount)개").font(.caption)
                Spacer()
                Button("파일 열기") { NSWorkspace.shared.open(AppActionsWidget.file) }
                Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([AppActionsWidget.file]) }
            }
            if let e = a.loadError { Text(e).font(.caption).foregroundStyle(.red) }
        } else if let sw = w as? ScriptWidget, host.isOn(w.id) {
            if let e = sw.lastError {
                Text("마지막 실행 실패: \(e)").font(.caption).foregroundStyle(.red).lineLimit(2)
            } else if let r = sw.lastRun {
                Text("마지막 실행 \(relativeAge(r.timeIntervalSince1970)) · 배지 \(sw.output?.badge ?? "-") · 항목 \(sw.output?.items?.count ?? 0)개")
                    .font(.caption).monospacedDigit()
            }
        }
    }
}

