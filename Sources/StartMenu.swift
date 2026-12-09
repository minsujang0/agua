import AppKit
import SwiftUI

// MARK: - 시작 메뉴
// 구조: 검색창 + (검색어 없을 때) 섹션들 + (검색어 있을 때) 결과 목록 + 아래 사용자·전원 줄.
// 확장은 StartProvider 하나를 만들어 StartRegistry에 넣으면 된다.
//   section()  : 검색어가 없을 때 보이는 블록(고정됨, 추천 …)
//   search(q)  : 검색 결과(앱, 앱 액션, AI 세션 …). 모든 제공자의 결과를 모아 그룹으로 보여 준다.

struct StartResult: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let icon: NSImage?
    let symbol: String?
    /// 정렬용 점수(높을수록 위)
    let score: Int
    let run: () -> Void
    /// 우클릭 메뉴(앱 결과는 고정 메뉴가 따로 붙는다)
    var menu: [StartAction] = []
}

struct StartAction: Identifiable {
    let id = UUID()
    let title: String
    let symbol: String
    let run: () -> Void
}

protocol StartProvider: AnyObject {
    var id: String { get }
    var title: String { get }
    func section(close: @escaping () -> Void) -> AnyView?
    func search(_ q: String) -> [StartResult]
}

extension StartProvider {
    func section(close: @escaping () -> Void) -> AnyView? { nil }
    func search(_ q: String) -> [StartResult] { [] }
}

final class StartRegistry {
    static let shared = StartRegistry()
    private(set) var providers: [StartProvider] = []

    private init() {
        providers = [CalendarStartProvider(), SystemStartProvider(), PinnedStartProvider(), RecommendedStartProvider(),
                     ReposStartProvider(), FilesStartProvider(), CalcStartProvider(), AppsStartProvider(),
                     ActionsStartProvider(), SessionsStartProvider(), ElsewhereStartProvider()]
    }

    func register(_ p: StartProvider) { providers.append(p) }
}

/// 검색어 일치 점수: 앞부분 일치 > 단어 시작 일치 > 포함. 없으면 nil.
func matchScore(_ text: String, _ q: String) -> Int? {
    let t = text.lowercased(), k = q.lowercased()
    if t.hasPrefix(k) { return 300 }
    if t.contains(" " + k) { return 200 }
    if t.contains(k) { return 100 }
    return nil
}

/// 카드가 반 폭으로 놓였는지(레포·파일 카드가 나란히 설 때). 섹션은 이 값으로 한 줄짜리 목록으로 바꾼다.
private struct StartNarrowKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var startNarrow: Bool {
        get { self[StartNarrowKey.self] }
        set { self[StartNarrowKey.self] = newValue }
    }
}

/// 섹션 안 결과 목록: 넓으면 2열, 반 폭이면 1열
struct StartGrid: View {
    let rows: [StartResult]
    var wideLimit = 6
    var narrowLimit = 3
    let close: () -> Void
    @Environment(\.startNarrow) private var narrow
    var body: some View {
        let cols = narrow ? [GridItem(.flexible())] : [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
        LazyVGrid(columns: cols, spacing: 4) {
            ForEach(rows.prefix(narrow ? narrowLimit : wideLimit)) { r in StartRow(result: r, selected: false, compact: true, close: close) }
        }
    }
}

// MARK: 최근 실행 앱 기록(추천에 씀)

final class RecentApps {
    static let shared = RecentApps()
    private let key = "recentApps"
    private(set) var paths: [String]

    private init() {
        paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  a.activationPolicy == .regular, let p = a.bundleURL?.path, p.hasSuffix(".app"),
                  a.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self?.note(p)
        }
    }

    func note(_ p: String) {
        paths.removeAll { $0 == p }
        paths.insert(p, at: 0)
        paths = Array(paths.prefix(16))
        UserDefaults.standard.set(paths, forKey: key)
    }
}

// MARK: 기본 제공자

/// 시작 메뉴에 고정한 앱(처음엔 바에 고정한 앱으로 채운다)
final class PinnedStartProvider: StartProvider {
    let id = "pinned"
    let title = "고정됨"
    static let key = "startPinned"

    static var paths: [String] {
        get {
            if let a = UserDefaults.standard.stringArray(forKey: key) { return a }
            return BarModel.shared.pinnedEntries.filter { !isDividerKey($0) }
        }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func toggle(_ p: String) {
        var a = paths
        if let i = a.firstIndex(of: p) { a.remove(at: i) } else { a.append(p) }
        paths = a
    }

    func section(close: @escaping () -> Void) -> AnyView? {
        let ps = Self.paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !ps.isEmpty else { return nil }
        return AnyView(StartBlock(title: title) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7), spacing: 4) {
                ForEach(ps, id: \.self) { p in PinnedTile(path: p, close: close) }
            }
        })
    }
}

/// 최근에 쓴 앱 + 최근 AI 세션
final class RecommendedStartProvider: StartProvider {
    let id = "recommended"
    let title = "추천"

    func section(close: @escaping () -> Void) -> AnyView? {
        let pinned = Set(PinnedStartProvider.paths)
        var apps: [StartResult] = []
        for p in RecentApps.shared.paths where !pinned.contains(p) && FileManager.default.fileExists(atPath: p) {
            let name = FileManager.default.displayName(atPath: p).replacingOccurrences(of: ".app", with: "")
            apps.append(StartResult(id: "app:" + p, title: name, subtitle: "최근 사용", icon: BarModel.shared.icon(for: p),
                                    symbol: nil, score: 0) { BarModel.shared.launch(p) })
            if apps.count >= 4 { break }
        }
        var sessions: [StartResult] = []
        if let w = WidgetHost.shared.widgets.first(where: { $0 is SessionsWidget }) as? SessionsWidget,
           WidgetHost.shared.isOn(w.id) {
            for s in w.sessions.prefix(4) {
                let app = s.app.isEmpty ? nil : s.app
                sessions.append(StartResult(id: "s:" + s.id, title: s.headline,
                                        subtitle: (s.working ? "작업 중 · " : "입력 대기 · ") + relativeAge(s.updated),
                                        icon: app.map { BarModel.shared.icon(for: $0) }, symbol: "bubble.left", score: 0) {
                    if let app { SessionsWidget.open(s, appPath: app) }
                })
            }
        }
        // 앱 2 + 세션 2(한쪽이 모자라면 다른 쪽으로 채움). 2열 두 줄.
        let nApps = min(apps.count, max(2, 4 - sessions.count))
        let rows = Array(sessions.prefix(4 - nApps)) + apps.prefix(nApps)
        guard !rows.isEmpty else { return nil }
        return AnyView(StartBlock(title: title) { StartGrid(rows: rows, wideLimit: 4, close: close) })
    }
}

final class AppsStartProvider: StartProvider {
    let id = "apps"
    let title = "앱"
    private lazy var catalog = AppCatalog.all()

    func search(_ q: String) -> [StartResult] {
        catalog.compactMap { a in
            guard let s = matchScore(a.name, q) else { return nil }
            let recent = RecentApps.shared.paths.firstIndex(of: a.path).map { 50 - $0 } ?? 0
            return StartResult(id: "app:" + a.path, title: a.name, subtitle: "앱", icon: BarModel.shared.icon(for: a.path),
                               symbol: nil, score: s + recent) { BarModel.shared.launch(a.path) }
        }
    }
}

/// 위젯이 내놓는 앱별 액션(인텐트)을 검색으로 바로 실행
final class ActionsStartProvider: StartProvider {
    let id = "actions"
    let title = "액션"

    func search(_ q: String) -> [StartResult] {
        var out: [StartResult] = []
        for case .app(let item) in BarModel.shared.entries {
            for a in WidgetHost.shared.actions(for: item) {
                let hay = a.title + " " + item.name
                guard let s = matchScore(a.title, q) ?? matchScore(hay, q).map({ $0 - 50 }) else { continue }
                out.append(StartResult(id: "act:\(item.path):\(a.id)", title: a.title, subtitle: item.name + " 액션",
                                       icon: item.icon, symbol: a.symbol, score: s - 20, run: a.run))
            }
        }
        return out
    }
}

final class SessionsStartProvider: StartProvider {
    let id = "sessions"
    let title = "AI 세션"

    func search(_ q: String) -> [StartResult] {
        guard let w = WidgetHost.shared.widgets.first(where: { $0 is SessionsWidget }) as? SessionsWidget,
              WidgetHost.shared.isOn(w.id) else { return [] }
        return w.sessions.compactMap { s in
            guard let sc = matchScore(s.headline + " " + s.project, q), !s.app.isEmpty else { return nil }
            return StartResult(id: "s:" + s.id, title: s.headline, subtitle: s.project + " · " + relativeAge(s.updated),
                               icon: BarModel.shared.icon(for: s.app), symbol: nil, score: sc - 40) {
                SessionsWidget.open(s, appPath: s.app)
            }
        }
    }
}

// MARK: 검색(디바운스 + 파일은 백그라운드)
// 예전엔 body가 그려질 때마다, 또 결과 줄마다 모든 제공자 검색을 다시 돌려 한 글자에 수십 번 검색했다.
// 이제 입력이 80ms 멈추면 한 번만 돌리고, 3만 개짜리 파일 매칭은 백그라운드에서 한 뒤 뒤늦게 붙인다.

@MainActor
final class StartSearch: ObservableObject {
    typealias Group = (title: String, items: [StartResult])
    @Published private(set) var groups: [Group] = []
    @Published private(set) var flat: [StartResult] = []
    /// 지금 groups가 어떤 검색어의 결과인지(입력 중엔 바로 전 검색어)
    @Published private(set) var doneQuery = ""
    private var task: Task<Void, Never>?

    func update(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespaces)
        task?.cancel()
        guard !q.isEmpty else { groups = []; flat = []; doneQuery = ""; return }
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self, !Task.isCancelled else { return }
            let providers = StartRegistry.shared.providers
            var gs = providers.filter { $0.id != "files" }.compactMap { Self.group($0, $0.search(q)) }
            self.publish(gs, q)
            guard q.count >= 2, Calc.eval(q) == nil, let fp = providers.first(where: { $0.id == "files" }) else { return }
            let snap = FileSearch.shared.entries, k = q.lowercased()
            let hits = await Task.detached(priority: .userInitiated) { FileSearch.match(snap, k) }.value
            guard !Task.isCancelled else { return }
            let rs = hits.enumerated().map { i, h in FilesStartProvider.result(h.0.path, score: h.1 - 60 - i) }
            if let g = Self.group(fp, rs) { gs.append(g) }
            self.publish(gs, q)
        }
    }

    private static func group(_ p: StartProvider, _ rs: [StartResult]) -> Group? {
        let r = rs.sorted { $0.score > $1.score }.prefix(p.id == "apps" || p.id == "files" ? 6 : 4)
        return r.isEmpty ? nil : (p.title, Array(r))
    }

    private func publish(_ gs: [Group], _ q: String) {
        let sorted = gs.sorted { ($0.items.first?.score ?? 0) > ($1.items.first?.score ?? 0) }
        groups = sorted
        flat = sorted.flatMap(\.items)
        doneQuery = q
    }
}

// MARK: 화면
// 모양(A+B): 바 바로 위에 검색 알약 하나와 둥근 버튼(설정·잠금·전원).
//  - 검색어가 없으면 그 위로 제공자 섹션이 각각 떠 있는 유리 카드로 쌓인다(카드 보드).
//  - 치기 시작하면 카드가 빠지고 결과 카드 한 장이 알약 위로 자란다.
// 창 자체는 투명이고 아래에 붙어 있다. 빈 곳을 누르면 닫힌다.

/// 다시 쓰는 시작 패널에 '새로 열렸다'를 알리는 통로
final class StartMenuSession: ObservableObject {
    static let shared = StartMenuSession()
    @Published var generation = 0
    /// 처음엔 숨김: 앱 시작 때 화면 밖에서 미리 그려 둘 때 카드가 떠 있는 상태로 굳지 않게
    @Published var visible = false
    var query = ""
    func opened(query: String) { self.query = query; generation &+= 1; visible = true }
    func closed() { visible = false }
}

struct StartMenu: View {
    static let size = NSSize(width: 560, height: 820)
    @ObservedObject private var session = StartMenuSession.shared
    var close: () -> Void
    var initialQuery = ""
    @State private var query = ""
    @State private var selected = 0
    @FocusState private var focused: Bool
    @ObservedObject private var live = StartLive.shared
    @StateObject private var search = StartSearch()

    var flat: [StartResult] { search.flat }

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            Group {
                if query.isEmpty { board } else { resultsCard }
            }
            HStack(spacing: 8) {
                searchPill
                RoundGlassButton(symbol: "gearshape", help: "Agua 설정") { close(); AppDelegate.shared.openSettings() }
                RoundGlassButton(symbol: "lock", help: "화면 잠금") {
                    close()
                    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["displaysleepnow"]; try? p.run()
                }
                powerButton
            }
            .staggerIn(0)
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color.clear.contentShape(Rectangle()).onTapGesture { close() })
        .environment(\.staggerVisible, session.visible)
        .onAppear {
            StartLive.shared.menuOpened()
            if !initialQuery.isEmpty { query = initialQuery; search.update(initialQuery) }
            DispatchQueue.main.async { focused = true }
        }
        .onChange(of: session.generation) { _, _ in
            StartLive.shared.menuOpened()
            selected = 0
            query = session.query
            search.update(session.query)
            DispatchQueue.main.async { focused = true }
        }
    }

    // MARK: 카드 보드(검색어 없을 때)

    /// 카드 배치(위→아래). 한 줄에 둘이면 반 폭으로 나란히. 여기 없는 제공자(확장)는 맨 위에 한 줄씩.
    /// 자주 누르는 것(빠른 설정·고정 앱)이 검색 알약 바로 위에 오게 한다.
    static let bare: Set<String> = ["system"]
    static let layout: [[String]] = [["calendar"], ["recommended"], ["repos", "files"], ["pinned"], ["system"]]

    @ViewBuilder var board: some View {
        let views = Dictionary(StartRegistry.shared.providers.compactMap { p in p.section(close: close).map { (p.id, $0) } },
                               uniquingKeysWith: { a, _ in a })
        let known = Set(Self.layout.flatMap { $0 })
        let extra = StartRegistry.shared.providers.map(\.id).filter { !known.contains($0) && views[$0] != nil }.map { [$0] }
        let lines = (extra + Self.layout).map { $0.filter { views[$0] != nil } }.filter { !$0.isEmpty }
        let stack = VStack(spacing: 10) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, ids in
                HStack(alignment: .top, spacing: 10) {
                    ForEach(ids, id: \.self) { id in
                        if Self.bare.contains(id) {
                            views[id]!   // 스스로 유리 조각들로 된 섹션(빠른 설정)은 카드로 감싸지 않는다
                        } else {
                            views[id]!
                                .padding(12)
                                .frame(maxWidth: .infinity, maxHeight: ids.count > 1 ? .infinity : nil, alignment: .topLeading)
                                .glassCard(20)
                                .environment(\.startNarrow, ids.count > 1)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .staggerIn(lines.count - i)   // 알약에 가까운 아래 카드부터 떠오른다
            }
        }
        // 다 들어가면 그대로, 넘치면 스크롤(맨 아래가 보이게, 위 끝은 흐리게)
        ViewThatFits(in: .vertical) {
            stack
            ScrollView(.vertical, showsIndicators: false) { stack.padding(.top, 24) }
                .defaultScrollAnchor(.bottom)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06)],
                                     startPoint: .top, endPoint: .bottom))
        }
    }

    // MARK: 결과 카드(검색어 있을 때)

    var resultsCard: some View {
        let body = results.padding(8)
        return ViewThatFits(in: .vertical) {
            body
            ScrollView(.vertical, showsIndicators: false) { body }.frame(maxHeight: 520)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(20)
    }

    var searchPill: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
            TextField("앱, 레포, 파일, 설정 검색 · 계산", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($focused)
                .onSubmit { run(selected) }
                .onChange(of: query) { _, q in selected = 0; search.update(q) }
                .onKeyPress(.downArrow) { selected = min(selected + 1, max(flat.count - 1, 0)); return .handled }
                .onKeyPress(.upArrow) { selected = max(selected - 1, 0); return .handled }
            if !query.isEmpty {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary).onTapGesture { query = "" }
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .glassCard(24)
    }

    var powerButton: some View {
        Menu {
            Button("잠자기") { script("tell application \"System Events\" to sleep") }
            Button("재시동…") { script("tell application \"System Events\" to restart") }
            Button("시스템 종료…") { script("tell application \"System Events\" to shut down") }
            Divider()
            Button("로그아웃") { script("tell application \"System Events\" to log out") }
        } label: {
            Image(systemName: "power").font(.system(size: 14, weight: .medium))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .frame(width: 48, height: 48)
        .glassCard(24)
        .help("전원")
    }

    @ViewBuilder var results: some View {
        let gs = search.groups
        let index = Dictionary(search.flat.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        if gs.isEmpty {
            Group {
                if search.doneQuery == query.trimmingCharacters(in: .whitespaces) {
                    Text("‘\(query)’ 결과 없음").foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 18)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(gs, id: \.title) { g in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(g.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 10)
                        ForEach(g.items) { r in
                            StartRow(result: r, selected: index[r.id] == selected, compact: false, close: close)
                        }
                    }
                }
            }
        }
    }

    func script(_ s: String) { close(); NSAppleScript(source: s)?.executeAndReturnError(nil) }

    func run(_ i: Int) {
        let f = flat
        guard f.indices.contains(i) else { return }
        close()
        f[i].run()
    }
}

/// 검색 알약 옆 둥근 유리 버튼
struct RoundGlassButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 14, weight: .medium))
            .frame(width: 48, height: 48)
            .glassCard(24)
            .scaleEffect(hover ? 1.08 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: hover)
            .contentShape(Circle())
            .alwaysHover { hover = $0 }
            .onTapGesture(perform: action)
            .help(help)
    }
}

struct StartBlock<Content: View>: View {
    let title: String
    var trailing: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if let trailing { Text(trailing).font(.system(size: 10.5)).foregroundStyle(.tertiary) }
            }
            .padding(.horizontal, 4)
            content
        }
    }
}

/// 고정 앱: 독처럼 아이콘만. 이름은 마우스를 올리면 아이콘 아래 작게 뜬다.
struct PinnedTile: View {
    let path: String
    let close: () -> Void
    @ObservedObject private var model = BarModel.shared
    @State private var hover = false
    var name: String { FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "") }
    /// 바와 같은 표시: 실행 중이면 아이콘 아래 창 개수만큼 점(최대 3), 앞에 있는 앱이면 강조색
    var item: AppItem? { model.appItems.first { $0.path == path } }
    var body: some View {
        Image(nsImage: model.icon(for: path)).resizable().frame(width: 44, height: 44)
            .scaleEffect(hover ? 1.12 : 1, anchor: .bottom)
            .frame(maxWidth: .infinity).frame(height: 62)
            .overlay(alignment: .bottom) {
                if let it = item, let app = it.running {
                    WindowDots(count: it.windows.count, front: app.processIdentifier == model.frontPID && !app.isHidden,
                               idle: Color.primary.opacity(0.5))
                        .padding(.bottom, 2)
                        .help("창 \(it.windows.count)개")
                }
            }
            .glassLens(hover, corner: 16)
            .overlay(alignment: .bottom) {
                if hover {
                    Text(name).font(.system(size: 10, weight: .medium)).lineLimit(1).fixedSize()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(.regularMaterial))
                        .offset(y: 10).transition(.opacity)
                }
            }
            .zIndex(hover ? 1 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.65), value: hover)
            .contentShape(Rectangle())
            .alwaysHover { hover = $0 }
            .onTapGesture { close(); BarModel.shared.launch(path) }
            .help(name)
            .contextMenu {
                Button("시작 메뉴에서 고정 해제") { PinnedStartProvider.toggle(path) }
                Button(BarModel.shared.pinnedEntries.contains(path) ? "작업 표시줄에서 고정 해제" : "작업 표시줄에 고정") {
                    BarModel.shared.togglePin(path)
                }
            }
    }
}

struct StartRow: View {
    let result: StartResult
    let selected: Bool
    let compact: Bool
    let close: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                if let i = result.icon { Image(nsImage: i).resizable().frame(width: compact ? 28 : 26, height: compact ? 28 : 26) }
                else if let s = result.symbol { Image(systemName: s).font(.system(size: 15)).frame(width: 26, height: 26) }
                if result.icon != nil, let s = result.symbol {
                    Image(systemName: s).font(.system(size: 8, weight: .bold)).padding(2)
                        .background(Circle().fill(.background)).offset(x: 3, y: 3)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(result.title).font(.system(size: 12.5)).lineLimit(1)
                Text(result.subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if selected { Image(systemName: "return").font(.system(size: 10)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 10)
        .frame(height: compact ? 44 : 40)
        .glassLens(selected || hover)
        .contentShape(Rectangle())
        .alwaysHover { hover = $0 }
        .onTapGesture { close(); result.run() }
        .contextMenu {
            ForEach(result.menu) { a in
                Button { close(); a.run() } label: { Label(a.title, systemImage: a.symbol) }
            }
            if result.id.hasPrefix("app:") {
                let p = String(result.id.dropFirst(4))
                Button(PinnedStartProvider.paths.contains(p) ? "시작 메뉴에서 고정 해제" : "시작 메뉴에 고정") { PinnedStartProvider.toggle(p) }
                Button(BarModel.shared.pinnedEntries.contains(p) ? "작업 표시줄에서 고정 해제" : "작업 표시줄에 고정") { BarModel.shared.togglePin(p) }
            }
        }
    }
}

struct FooterButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 13, weight: .medium))
            .frame(width: 30, height: 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Ink.hover : Color.clear))
            .contentShape(Rectangle())
            .alwaysHover { hover = $0 }
            .onTapGesture(perform: action)
            .help(help)
    }
}
