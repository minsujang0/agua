import AppKit
import EventKit
import SwiftUI

// MARK: - 트레이 칩: 에이전트 진행·결정함, 회의 카운트다운
// 1) 진행 칩: 에이전트(또는 아무 스크립트)가 `aguactl status "빌드 중 3/5" --progress 0.6`으로 바에 진행 상태를 띄운다.
//    같은 폴더(또는 --id)에서 다시 부르면 그 칩을 고친다. `--done`이면 끝남 표시가 잠깐 남았다가 빠진다.
// 2) 결정함: `aguactl ask "develop에 바로 머지할까요?" --options "머지,PR만"`이 결정 요청을 쌓는다.
//    칩을 눌러 결정함에서 고르면, `--wait`로 기다리던 에이전트가 그 답을 받는다(또는 `aguactl answer <id>`로 읽는다).
// 3) 회의 칩: 화상 회의 링크나 참석자가 있는 일정이 10분 안에 시작하면 "회의 4분"을 띄운다. 누르면 링크로 들어가고 음악을 멈춘다.
//    회의 중에는 "회의 중 · 12분 남음"으로 바뀌고, 그동안 들어온 결정 요청 알림은 모았다가 회의가 끝나면 한 번에 알린다.

enum ChipPrefs {
    static let agentChip = "chipAgentStatus"
    static let meetingChip = "chipMeeting"
    static let meetingLead = "chipMeetingLeadMinutes"
    static let meetingPauseMusic = "chipMeetingPauseMusic"
}

// MARK: 데이터

struct AgentStatus: Identifiable, Equatable, Codable {
    var id: String
    var text: String
    var detail: String
    var progress: Double?
    var state: String          // running | done | failed
    var updated: Double
    var cwd: String
}

struct Decision: Identifiable, Equatable, Codable {
    var id: String
    var question: String
    var context: String
    var options: [String]
    var created: Double
    var cwd: String
    var answer: String?        // nil = 아직, "" = 넘김
    var answeredAt: Double?
    var pending: Bool { answer == nil }
}

final class AgentInbox: ObservableObject {
    static let shared = AgentInbox()

    @Published private(set) var statuses: [AgentStatus] = []
    @Published private(set) var decisions: [Decision] = []
    /// 방금 낸 답(칩에 2초 '답함' 표시). nil이면 없음.
    @Published private(set) var justAnswered: String?
    private var justWork: DispatchWorkItem?
    /// 회의 중에 들어와 알림을 미룬 결정 요청 수
    private(set) var heldAlerts = 0
    private var timer: Timer?

    static let file = WidgetHost.supportDir.appendingPathComponent("inbox.json")
    /// 끝난 진행 표시가 칩에 남는 시간 / 결정함 목록에 남는 시간
    static let doneOnChip: TimeInterval = 180
    static let doneKeep: TimeInterval = 900
    /// 이만큼 소식이 없는 진행 표시는 멈춘 것으로 보고 지운다
    static let staleRunning: TimeInterval = 2 * 3600

    private init() {
        if let d = try? Data(contentsOf: Self.file),
           let o = try? JSONDecoder().decode(Saved.self, from: d) {
            statuses = o.statuses; decisions = o.decisions
        }
        prune()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.prune() }
    }

    private struct Saved: Codable { var statuses: [AgentStatus]; var decisions: [Decision] }

    private func save() {
        guard let d = try? JSONEncoder().encode(Saved(statuses: statuses, decisions: decisions)) else { return }
        try? d.write(to: Self.file, options: .atomic)
    }

    var pending: [Decision] { decisions.filter(\.pending).sorted { $0.created < $1.created } }
    var running: [AgentStatus] { statuses.filter { $0.state == "running" }.sorted { $0.updated > $1.updated } }
    /// 칩에 보일 최근 끝난 것
    var recentDone: AgentStatus? {
        let now = Date().timeIntervalSince1970
        return statuses.filter { $0.state != "running" && now - $0.updated < Self.doneOnChip }.max { $0.updated < $1.updated }
    }

    private func prune() {
        let now = Date().timeIntervalSince1970
        let s = statuses.filter { $0.state == "running" ? now - $0.updated < Self.staleRunning : now - $0.updated < Self.doneKeep }
        let d = decisions.filter { $0.pending || now - ($0.answeredAt ?? 0) < 86400 }
        if s != statuses || d != decisions { statuses = s; decisions = d; save() }
        else { objectWillChange.send() }   // 끝남 표시가 칩에서 빠지는 시각을 반영
    }

    // MARK: 바꾸기(aguactl에서 부른다)

    @discardableResult
    func setStatus(id: String, text: String, detail: String, progress: Double?, state: String, cwd: String) -> AgentStatus {
        let st = AgentStatus(id: id, text: text, detail: detail, progress: progress.map { min(max($0, 0), 1) },
                             state: state, updated: Date().timeIntervalSince1970, cwd: cwd)
        if let i = statuses.firstIndex(where: { $0.id == id }) {
            var merged = st
            if text.isEmpty { merged.text = statuses[i].text }      // --done만 부르면 앞 문구를 그대로 둔다
            if detail.isEmpty, state == "running" { merged.detail = statuses[i].detail }
            statuses[i] = merged
        } else { statuses.append(st) }
        save()
        return st
    }

    func clearStatus(id: String) {
        statuses.removeAll { $0.id == id }
        save()
    }

    func ask(question: String, options: [String], context: String, cwd: String, id: String?) -> Decision {
        let did = id ?? String(UUID().uuidString.prefix(8)).lowercased()
        let d = Decision(id: did, question: question, context: context, options: options,
                         created: Date().timeIntervalSince1970, cwd: cwd, answer: nil, answeredAt: nil)
        decisions.removeAll { $0.id == did }
        decisions.append(d)
        save()
        if MeetingClock.shared.inMeeting {
            heldAlerts += 1
        } else {
            WaitCycleHUD.shared.show(title: question, detail: "결정 요청 · " + (cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent),
                                     step: nil, symbol: "questionmark.bubble.fill", tint: .orange)
        }
        return d
    }

    func answer(id: String, value: String) -> Bool {
        guard let i = decisions.firstIndex(where: { $0.id == id }) else { return false }
        decisions[i].answer = value
        decisions[i].answeredAt = Date().timeIntervalSince1970
        save()
        justAnswered = value
        justWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.justAnswered = nil }
        justWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
        return true
    }

    func decision(_ id: String) -> Decision? { decisions.first { $0.id == id } }

    /// 회의가 끝나면 미뤄 둔 결정 요청 알림을 한 번에 띄운다
    func flushHeld() {
        guard heldAlerts > 0 else { return }
        let n = heldAlerts
        heldAlerts = 0
        WaitCycleHUD.shared.show(title: "회의 중 결정 요청 \(n)건", detail: "바의 결정 칩을 눌러 확인하세요",
                                 step: nil, symbol: "questionmark.bubble.fill", tint: .orange)
    }

    static func json(_ s: AgentStatus) -> [String: Any] {
        var o: [String: Any] = ["id": s.id, "text": s.text, "detail": s.detail, "state": s.state, "updated": s.updated, "cwd": s.cwd]
        if let p = s.progress { o["progress"] = p }
        return o
    }
    static func json(_ d: Decision) -> [String: Any] {
        var o: [String: Any] = ["id": d.id, "question": d.question, "context": d.context, "options": d.options,
                                "created": d.created, "cwd": d.cwd, "pending": d.pending]
        if let a = d.answer { o["answer"] = a }
        return o
    }
}

// MARK: 회의 시계

final class MeetingClock: ObservableObject {
    static let shared = MeetingClock()

    struct Meeting: Equatable {
        let id: String
        let title: String
        let start: Date
        let end: Date
        let link: URL?
    }

    @Published private(set) var next: Meeting?      // lead분 안에 시작하는 회의
    @Published private(set) var current: Meeting?   // 지금 진행 중인 회의
    @Published private(set) var now = Date()
    var inMeeting: Bool { current != nil }

    private var timer: Timer?
    private var lastReload = Date.distantPast
    /// aguactl meeting-test로 넣는 가짜 회의(캘린더 권한 없이 칩을 확인하는 용도). 끝나면 저절로 빠진다.
    var fake: Meeting?

    var enabled: Bool { UserDefaults.standard.object(forKey: ChipPrefs.meetingChip) as? Bool ?? true }
    var lead: Double { UserDefaults.standard.object(forKey: ChipPrefs.meetingLead) as? Double ?? 10 }

    func start() {
        guard timer == nil else { return }
        tick()
        // 10초마다: 분 단위 표시라 이 정도면 충분하고, 일정 계산은 캐시만 읽어 가볍다
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// 회의로 볼 일정: 화상 회의 링크가 있거나, 나 말고 참석자가 있는 일정. 개인 블록(집중 시간 등)은 뺀다.
    static func isMeeting(_ e: EKEvent) -> Bool {
        if CalendarFeed.meetingLink(e) != nil { return true }
        return (e.attendees?.count ?? 0) >= 2
    }

    func tick() {
        let cal = CalendarFeed.shared
        // 자정을 넘거나 오래 지나면 다시 받는다(바뀐 일정은 EKEventStoreChanged가 따로 알린다)
        if Date().timeIntervalSince(lastReload) > 600 { lastReload = Date(); cal.reload() }
        now = Date()
        if let f = fake, f.end <= now { fake = nil }
        guard enabled, cal.authorized || fake != nil else { next = nil; setCurrent(nil); return }
        func m(_ e: EKEvent) -> Meeting {
            Meeting(id: e.calendarItemIdentifier, title: e.title ?? "회의", start: e.startDate, end: e.endDate, link: CalendarFeed.meetingLink(e))
        }
        let all = (cal.authorized ? cal.upcoming(limit: 8).filter(Self.isMeeting).map(m) : []) + (fake.map { [$0] } ?? [])
        let evs = all.sorted { $0.start < $1.start }
        let cur = evs.first { $0.start <= now && $0.end > now }
        let nx = evs.first { $0.start > now && $0.start.timeIntervalSince(now) <= lead * 60 }
        if nx != next { next = nx }
        setCurrent(cur)
    }

    private func setCurrent(_ c: Meeting?) {
        guard c != current else { return }
        let was = current != nil
        current = c
        if was && c == nil { AgentInbox.shared.flushHeld() }
    }

    /// 칩에 보일 회의: 곧 시작할 회의가 2분 안이면 그쪽(진행 중 회의 끝물에 다음 회의로 넘어가게), 아니면 진행 중 회의
    var shown: (Meeting, upcoming: Bool)? {
        if let n = next, current == nil || n.start.timeIntervalSince(now) <= 120 { return (n, true) }
        if let c = current { return (c, false) }
        return nil
    }

    func join(_ m: Meeting) {
        if let u = m.link { NSWorkspace.shared.open(u) }
        else { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")) }
        let pause = UserDefaults.standard.object(forKey: ChipPrefs.meetingPauseMusic) as? Bool ?? true
        if pause, NowPlaying.shared.playing { NowPlaying.shared.send("toggle") }
    }
}

// MARK: 칩 화면

/// 트레이 알약 안 칩들(회의 · 에이전트). 보일 게 없으면 자리를 차지하지 않는다.
struct LiveChips: View {
    @ObservedObject var inbox = AgentInbox.shared
    @ObservedObject var clock = MeetingClock.shared
    @AppStorage(ChipPrefs.agentChip) var agentOn = true
    /// 알약 테마: 트레이 밖에 따로 뜬 유리 캡슐(알약과 같은 높이 계열)
    var standalone = false

    var body: some View {
        Group {
            NotifChip()
            if let s = clock.shown { MeetingChip(meeting: s.0, upcoming: s.upcoming, now: clock.now) }
            if agentOn { AgentChip(inbox: inbox) }
        }
        .environment(\.chipStandalone, standalone)
    }
}

private struct ChipStandaloneKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var chipStandalone: Bool { get { self[ChipStandaloneKey.self] } set { self[ChipStandaloneKey.self] = newValue } }
}

extension String {
    /// 칩 글자 자르기. frame(maxWidth:)로 자르면 트레이 HStack에서 칩이 최대 폭까지 늘어난다(실측).
    func clip(_ n: Int) -> String { count > n ? String(prefix(n - 1)) + "…" : self }
}

struct ChipShell<Content: View>: View {
    var tint: Color = .white
    var strong = false
    @ViewBuilder var content: Content
    @State private var hover = false
    @Environment(\.chipStandalone) private var standalone

    var body: some View {
        let h: CGFloat = standalone ? (BarView.pillHeight * 0.78).rounded() : 30
        HStack(spacing: 6) { content }
            .font(.system(size: standalone ? 12.5 : 11.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, standalone ? 16 : 10)
            .frame(height: h)
            .background {
                if standalone {
                    // 시작·에이전트 버튼처럼 알약 밖에 따로 뜬 유리. 강조 칩은 유리 위에 색을 옅게 얹는다.
                    ZStack {
                        GlassSurface(corner: h / 2)
                        Capsule().fill(strong ? tint.opacity(hover ? 0.36 : 0.26) : Color.white.opacity(hover ? 0.08 : 0))
                    }
                } else {
                    Capsule().fill(strong ? tint.opacity(hover ? 0.42 : 0.32) : Color.white.opacity(hover ? 0.16 : 0.09))
                }
            }
            .overlay(Capsule().stroke(strong ? tint.opacity(0.55) : Color.white.opacity(standalone ? 0 : 0.10), lineWidth: 0.5))
            .contentShape(Capsule())
            .alwaysHover { hover = $0 }
            .transition(.scale(scale: 0.85).combined(with: .opacity))
    }
}

struct MeetingChip: View {
    let meeting: MeetingClock.Meeting
    let upcoming: Bool
    let now: Date
    @Environment(\.barTight) private var tight

    var minutes: Int {
        let t = upcoming ? meeting.start.timeIntervalSince(now) : meeting.end.timeIntervalSince(now)
        return max(0, Int((t / 60).rounded(.up)))
    }

    var body: some View {
        let soon = upcoming && meeting.start.timeIntervalSince(now) <= 60
        ChipShell(tint: soon ? .red : Color(red: 0.35, green: 0.62, blue: 1.0), strong: upcoming) {
            Image(systemName: meeting.link != nil ? "video.fill" : "person.2.fill").font(.system(size: 10.5))
            if upcoming {
                Text(soon ? "곧 시작" : "회의 \(minutes)분").monospacedDigit()
            } else {
                Text("회의 중 · \(minutes)분 남음").monospacedDigit()
            }
            if !tight { Text(meeting.title.clip(18)).foregroundStyle(.white.opacity(0.75)) }
        }
        .onTapGesture { MeetingClock.shared.join(meeting) }
        .help(upcoming ? "\(meeting.title) — 누르면 회의에 들어가고 음악을 멈춥니다" : "\(meeting.title) — 회의 중에는 결정 요청 알림을 모아 둡니다")
    }
}

struct AgentChip: View {
    @ObservedObject var inbox: AgentInbox
    @State private var frame = CGRect.zero
    @State private var lift: CGFloat = 0
    @Environment(\.chipStandalone) private var standalone

    var body: some View {
        // 알약 테마: 결정 요청은 바의 AI 버튼이 옆으로 펼쳐져 받는다(AgentDecisionPill). 여기는 진행·끝남만.
        let pending = standalone ? [] : inbox.pending
        let running = inbox.running
        Group {
            if let first = pending.first {
                // 결정 요청이 오면 칩이 옆으로 펼쳐지며 그 자리에서 고르거나 답을 적는다(결정함을 안 열어도 된다)
                DecisionStrip(decision: first, count: pending.count, openInbox: { InboxPanelHost.toggle(from: frame) })
                    .id(first.id)
            } else if let a = inbox.justAnswered {
                ChipShell {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(a.isEmpty ? "넘김" : "답함 · " + a.clip(16))
                }
            } else if let top = running.first {
                ChipShell {
                    ProgressRing(value: top.progress)
                    Text(top.text.clip(24))
                    if running.count > 1 {
                        Text("+\(running.count - 1)").foregroundStyle(.white.opacity(0.6)).monospacedDigit()
                    }
                }
                .onTapGesture { InboxPanelHost.toggle(from: frame) }
            } else if let done = inbox.recentDone {
                ChipShell {
                    Image(systemName: done.state == "failed" ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(done.state == "failed" ? Color.red : Color.green)
                    Text(done.text.clip(24))
                }
                .opacity(0.85)
                .onTapGesture { InboxPanelHost.toggle(from: frame) }
            }
        }
        .offset(y: lift)
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in frame = f }
        })
        // 새 결정 요청이 들어오면 Dock 아이콘처럼 두 번 튄다(회의 중엔 조용히)
        .onChange(of: pending.count) { old, new in if new > old, !MeetingClock.shared.inMeeting { bounce() } }
        .animation(.easeOut(duration: 0.2), value: inbox.recentDone?.id)
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: pending.first?.id)
        .animation(.easeOut(duration: 0.2), value: running.count)
        .animation(.easeOut(duration: 0.2), value: inbox.justAnswered)
    }

    func bounce() {
        Task { @MainActor in
            for h in [CGFloat(-6), -3] {
                withAnimation(.easeOut(duration: 0.16)) { lift = h }
                try? await Task.sleep(for: .milliseconds(160))
                withAnimation(.interpolatingSpring(stiffness: 420, damping: 14)) { lift = 0 }
                try? await Task.sleep(for: .milliseconds(260))
            }
        }
    }
}

/// 펼쳐진 결정 칩: [? 질문 | 선택지 버튼들 또는 답 입력칸 | 1/3 · ⋯ · ×]
/// 처음엔 질문만 보이는 칩으로 나타났다가 스프링으로 옆으로 늘어나며 버튼이 미끄러져 들어온다.
struct DecisionStrip: View {
    let decision: Decision
    let count: Int
    var openInbox: () -> Void
    @State private var open = false
    @State private var text = ""
    @Environment(\.chipStandalone) private var standalone

    var body: some View {
        ChipShell(tint: .orange, strong: true) {
            Image(systemName: "questionmark.bubble.fill").font(.system(size: 12))
            Text(decision.question.clip(open ? 30 : 18))
                .onTapGesture { openInbox() }
                .help(decision.context.isEmpty ? decision.question : decision.question + "\n\n" + decision.context)
            if open {
                Group {
                    if decision.options.isEmpty {
                        HStack(spacing: 4) {
                            TextField("답 입력 후 Return", text: $text)
                                .textFieldStyle(.plain).font(.system(size: 12))
                                .frame(width: 170)
                                .onSubmit { send(text) }
                            Button { send(text) } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 15)) }
                                .buttonStyle(.plain).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        .padding(.horizontal, 9).frame(height: standalone ? 28 : 22)
                        .background(Capsule().fill(Color.black.opacity(0.22)))
                    } else {
                        ForEach(decision.options.prefix(3), id: \.self) { o in OptionButton(title: o.clip(12)) { send(o) } }
                    }
                    if count > 1 { Text("1/\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(0.7)) }
                    if decision.options.count > 3 || !decision.context.isEmpty {
                        Button { openInbox() } label: { Image(systemName: "ellipsis.circle").font(.system(size: 13)) }
                            .buttonStyle(.plain).help("결정함에서 전체 보기")
                    }
                    Button { send("") } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).help("넘기기: 답하지 않고 뺍니다")
                }
                // 칩 폭이 먼저 늘고 버튼은 그다음에 나타난다. 함께 들어오면 늘어나는 도중 버튼이 칩 밖(트레이 위)에 먼저 그려진다(녹화로 확인).
                .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.22)), removal: .opacity))
            } else if count > 1 {
                Text("\(count)").monospacedDigit()
            }
        }
        .onAppear {
            // 다음 프레임에 펼친다: 칩이 먼저 나타난 뒤 옆으로 늘어나는 게 보이도록
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) { open = true }
            }
        }
    }

    func send(_ v: String) {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = AgentInbox.shared.answer(id: decision.id, value: t)
        // 바가 키 입력을 받은 채로 남지 않게, 원래 앞에 있던 앱 창에 키보드를 돌려준다
        if let w = NSApp.keyWindow, w is BarPanel { w.resignKey(); NSWorkspace.shared.frontmostApplication?.activate() }
    }
}

// MARK: AI 버튼 대기열: 결정 요청 + 답을 마친 세션

/// AI 버튼이 펼쳐져 보여 줄 것 하나
enum AttentionItem: Identifiable, Equatable {
    case decision(Decision)
    case session(ChatSession)
    var id: String {
        switch self { case .decision(let d): return "d:" + d.id; case .session(let s): return "s:" + s.id + ":\(s.updated)" }
    }
}

/// 답을 마친 세션 감시. 세션 기록을 읽을 때마다 '작업 중 → 대기'로 바뀐 세션을 적어 둔다.
/// AI 버튼에 띄우는 기준(모두 만족):
///  1. Agua가 '작업 중 → 대기' 전환을 직접 봤다(막 답을 마침). Agua를 켜기 직전 10분 안에 끝난 것도 넣는다.
///     처음부터 대기였던 세션(새 창, 몇 시간 묵은 세션)은 넣지 않는다.
///  2. 아직 안 열어 봤다(⌥Esc 순회·바 목록·여기서 '열기'·'확인' 중 하나로 열면 빠진다).
///  3. 예약 작업처럼 스캔으로만 잡힌 세션이 아니다(설정 '예약 작업 세션도 순회'를 따른다).
///  4. 끝난 지 1시간이 안 됐다(그보다 오래된 건 ⌥Esc 순회와 에이전트 패널로 본다).
/// 순서: 결정 요청(에이전트가 멈춰서 기다림)이 먼저, 그다음 세션은 먼저 끝난 것부터.
final class SessionWatch: ObservableObject {
    static let shared = SessionWatch()
    @Published private(set) var completedAt: [String: Double] = [:]
    private var primed = false
    static let keep: TimeInterval = 3600

    func update(old: [ChatSession], new: [ChatSession]) {
        let now = Date().timeIntervalSince1970
        let prev = Dictionary(old.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        var c = completedAt.filter { now - $0.value < Self.keep }
        for s in new {
            if s.state == "working" { c[s.id] = nil; continue }
            guard s.state == "waiting" else { continue }
            if let p = prev[s.id] {
                if p == "working" { c[s.id] = now }
            } else if !primed, now - s.updated < 600, c[s.id] == nil {
                c[s.id] = s.updated
            }
        }
        primed = true
        if c != completedAt { completedAt = c }
    }

    func ready(_ all: [ChatSession]) -> [ChatSession] {
        let scanned = UserDefaults.standard.bool(forKey: WaitCyclePrefs.includeScanned)
        return all.filter { s in
            s.state == "waiting" && completedAt[s.id] != nil && WaitCycle.shared.isUnseen(s)
                && (scanned || !s.scanned || s.tool == "agy")
        }
        .sorted { (completedAt[$0.id] ?? 0) < (completedAt[$1.id] ?? 0) }
    }

    /// 본 표시가 바뀌면(열기·확인) 다시 그리게 한다
    func touched() { objectWillChange.send() }

    /// '다음' 버튼으로 미룬 항목 id(미룬 순서). 미룬 건 대기열 맨 뒤로 간다. 처리되면 저절로 빠진다.
    @Published private(set) var skipped: [String] = []

    func skip(_ item: AttentionItem) {
        skipped.removeAll { $0 == item.id }
        skipped.append(item.id)
        if skipped.count > 50 { skipped.removeFirst(skipped.count - 50) }
    }

    static func queue(inbox: AgentInbox, sessions: [ChatSession]) -> [AttentionItem] {
        let all = inbox.pending.map(AttentionItem.decision) + shared.ready(sessions).map(AttentionItem.session)
        let sk = shared.skipped
        if sk.isEmpty { return all }
        let rank = Dictionary(uniqueKeysWithValues: sk.enumerated().map { ($1, $0) })
        // 안 미룬 것은 원래 순서 그대로 앞에, 미룬 것은 미룬 순서대로 뒤에
        return all.filter { rank[$0.id] == nil } + all.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
    }
}

/// 알약 테마의 AI 버튼(시작 버튼 옆 두 번째 동그라미)이 대기열에 뭔가 있으면 이 모양이 된다:
/// 동그라미가 오른쪽으로 늘어나 캡슐이 되고, 그 안에 첫 항목이 들어온다.
///  - 결정 요청(주황): [✦ | 질문 | 선택지 또는 답 입력칸 | 1/3 · ⋯ · ×]
///  - 답을 마친 세션(초록): [✦ | ● 세션 제목 · 마지막 답 한 줄 | 열기 · 확인 | 1/3]
/// 처리하면 다음 항목으로 넘어가고, 남은 게 없으면 다시 동그라미로 줄어든다.
struct AgentAttentionPill: View {
    let item: AttentionItem
    let count: Int
    var glowing: Bool
    var tapIcon: () -> Void
    var openInbox: () -> Void
    @State private var open = false
    @State private var text = ""
    @Environment(\.barTight) private var tight
    var d: CGFloat { BarView.pillHeight }
    static let doneTint = Color(red: 0.25, green: 0.78, blue: 0.52)

    var tint: Color { if case .decision = item { return .orange }; return Self.doneTint }

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if glowing { FlowingSymbol(symbol: "sparkles", size: 20 * BarLook.k) }
                else { Image(systemName: "sparkles").font(.system(size: 20 * BarLook.k, weight: .semibold)).foregroundStyle(.white) }
            }
            .frame(width: d, height: d)
            .contentShape(Circle())
            .onTapGesture(perform: tapIcon)
            if open {
                // 다음 항목으로 넘어갈 때는 내용만 짧게 교차 페이드하고 캡슐 폭은 차이만큼만 움직인다
                ZStack(alignment: .leading) {
                    HStack(spacing: 8) {
                        switch item {
                        case .decision(let dq): decisionBody(dq)
                        case .session(let s): sessionBody(s)
                        }
                    }
                    .id(item.id)
                    .transition(.opacity.animation(.easeOut(duration: 0.12)))
                }
                .padding(.trailing, 18)
                // 캡슐이 먼저 늘고 내용은 그다음에 나타난다(늘어나는 도중 내용이 캡슐 밖에 그려지지 않게)
                .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.24)), removal: .opacity.animation(.easeOut(duration: 0.1))))
            }
        }
        .environment(\.chipStandalone, true)
        .foregroundStyle(.white)
        .frame(height: d)
        .background {
            ZStack {
                GlassSurface(corner: d / 2)
                BarTintWash(corner: d / 2)
                Capsule().fill(tint.opacity(open ? 0.26 : 0.4))
            }
        }
        .overlay(Capsule().stroke(tint.opacity(0.55), lineWidth: 0.6))
        .animation(.spring(response: 0.32, dampingFraction: 0.92), value: item.id)
        .onChange(of: item.id) { _, _ in text = "" }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { open = true }
            }
        }
    }

    @ViewBuilder func decisionBody(_ dq: Decision) -> some View {
        Text(dq.question.clip(tight ? 16 : 34))
            .font(.system(size: 13.5 * BarLook.k, weight: .semibold)).lineLimit(1)
            .onTapGesture(perform: openInbox)
            .help(dq.context.isEmpty ? dq.question : dq.question + "\n\n" + dq.context)
        if dq.options.isEmpty {
            HStack(spacing: 4) {
                TextField("답 입력 후 Return", text: $text)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .frame(width: 190)
                    .onSubmit { answer(dq, text) }
                Button { answer(dq, text) } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 17)) }
                    .buttonStyle(.plain).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 11).frame(height: (d * 0.6).rounded())
            .background(Capsule().fill(Color.black.opacity(0.25)))
        } else {
            ForEach(dq.options.prefix(3), id: \.self) { o in OptionButton(title: o.clip(12)) { answer(dq, o) } }
        }
        counter
        if dq.options.count > 3 || !dq.context.isEmpty {
            Button(action: openInbox) { Image(systemName: "ellipsis.circle").font(.system(size: 14)) }
                .buttonStyle(.plain).help("결정함에서 전체 보기")
        }
        Button { answer(dq, "") } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)) }
            .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).help("넘기기: 답하지 않고 뺍니다")
    }

    @ViewBuilder func sessionBody(_ s: ChatSession) -> some View {
        Circle().fill(Self.doneTint).frame(width: 7, height: 7)
        VStack(alignment: .leading, spacing: 1) {
            Text(s.headline.clip(tight ? 14 : 30)).font(.system(size: 13 * BarLook.k, weight: .semibold)).lineLimit(1)
            let sub = [s.project, s.cleanReply].filter { !$0.isEmpty }.joined(separator: " · ")
            if !sub.isEmpty { Text(sub.clip(tight ? 16 : 40)).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7)).lineLimit(1) }
        }
        .help(s.cleanReply)
        OptionButton(title: "열기") {
            SessionsWidget.open(s, appPath: WaitCycle.appPath(for: s))   // 열면 본 표시가 붙어 대기열에서 빠진다
        }
        Button {
            WaitCycle.shared.markSeen(s)
        } label: { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)) }
            .buttonStyle(.plain).foregroundStyle(.white.opacity(0.8)).help("확인: 열지 않고 대기열에서 뺍니다(새 답이 오면 다시 뜹니다)")
        counter
    }

    @ViewBuilder var counter: some View {
        if count > 1 {
            HStack(spacing: 4) {
                Text("1/\(count)").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                Button { withAnimation(.easeOut(duration: 0.15)) { SessionWatch.shared.skip(item) } } label: {
                    Image(systemName: "chevron.right.circle.fill").font(.system(size: 17))
                }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.85))
                .help("다음: 이건 나중에 보고 다음 항목으로 넘어갑니다(대기열 맨 뒤로)")
            }
        }
    }

    func answer(_ dq: Decision, _ v: String) {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = AgentInbox.shared.answer(id: dq.id, value: t)
        if let w = NSApp.keyWindow, w is BarPanel { w.resignKey(); NSWorkspace.shared.frontmostApplication?.activate() }
    }
}

struct OptionButton: View {
    let title: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.chipStandalone) private var standalone
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, standalone ? 13 : 11).frame(height: standalone ? (BarView.pillHeight * 0.6).rounded() : 22)
                .background(Capsule().fill(Color.white.opacity(hover ? 0.32 : 0.20)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .alwaysHover { hover = $0 }
    }
}

/// 진행률이 있으면 채워지는 고리, 없으면 도는 고리
struct ProgressRing: View {
    let value: Double?
    @State private var spin = false
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.22), lineWidth: 2)
            Circle().trim(from: 0, to: value ?? 0.28)
                .stroke(Color(red: 0.45, green: 0.72, blue: 1.0), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90 + (value == nil && spin ? 360 : 0)))
                .animation(value == nil ? .linear(duration: 1.1).repeatForever(autoreverses: false) : .easeOut(duration: 0.3), value: spin)
                .animation(.easeOut(duration: 0.3), value: value)
        }
        .frame(width: 13, height: 13)
        .onAppear { spin = true }
    }
}

// MARK: 결정함 패널

enum InboxPanelHost {
    static var panel: GlassPanel?
    static var closedAt = Date.distantPast
    static let size = NSSize(width: 420, height: 480)

    static func toggle(from frame: CGRect) {
        PreviewController.shared.hide()
        if let p = panel, p.isVisible { p.dismiss(); return }
        if Date().timeIntervalSince(closedAt) < 0.3 { return }
        let p = GlassPanel(InboxPanel(close: { panel?.dismiss() }), size: size, corner: 22, bare: true)
        p.onClose = { closedAt = Date(); panel = nil }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        // frame은 SwiftUI 전역 좌표(바 창 기준). 바 위쪽에 칩 가운데를 맞춰 띄운다.
        let midX = frame == .zero ? screen.frame.maxX - size.width / 2 - 20 : screen.frame.minX + frame.midX
        let x = min(max(midX - size.width / 2, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        p.present(at: NSRect(x: x, y: screen.frame.minY + AppDelegate.barHeight + 10, width: size.width, height: size.height))
        panel = p
    }
}

struct InboxPanel: View {
    @ObservedObject var inbox = AgentInbox.shared
    var close: () -> Void

    var body: some View {
        let pending = inbox.pending
        let running = inbox.running
        let done = inbox.statuses.filter { $0.state != "running" }.sorted { $0.updated > $1.updated }
        let answered = inbox.decisions.filter { !$0.pending }.sorted { ($0.answeredAt ?? 0) > ($1.answeredAt ?? 0) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("결정함").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Text("에이전트가 보낸 진행 상황과 결정 요청").font(.system(size: 11)).foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 8)
            if pending.isEmpty && running.isEmpty && done.isEmpty && answered.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.system(size: 24)).foregroundStyle(.tertiary)
                    Text("비어 있습니다").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text("aguactl status · aguactl ask").font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 4) {
                        if !pending.isEmpty { group("결정 요청 \(pending.count)") }
                        ForEach(pending) { d in DecisionCard(decision: d) }
                        if !running.isEmpty { group("진행 중 \(running.count)") }
                        ForEach(running) { s in StatusRow(status: s) }
                        if !done.isEmpty || !answered.isEmpty { group("최근") }
                        ForEach(done) { s in StatusRow(status: s) }
                        ForEach(answered.prefix(5)) { d in AnsweredRow(decision: d) }
                    }
                }
            }
        }
        .padding(.top, 14).padding(.horizontal, 8).padding(.bottom, 8)
        .frame(width: InboxPanelHost.size.width, height: InboxPanelHost.size.height, alignment: .top)
        .glassCard(22)
    }

    func group(_ t: String) -> some View {
        Text(t).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.tertiary)
            .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
    }
}

private func folder(_ cwd: String) -> String { cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent }
private func ago(_ t: Double) -> String {
    let s = Int(Date().timeIntervalSince1970 - t)
    return s < 60 ? "방금" : s < 3600 ? "\(s / 60)분 전" : "\(s / 3600)시간 전"
}

struct DecisionCard: View {
    let decision: Decision
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "questionmark.bubble.fill").foregroundStyle(.orange).font(.system(size: 12))
                Text(decision.question).font(.system(size: 12.5, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(ago(decision.created)).font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
            if !decision.context.isEmpty {
                Text(decision.context).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(4)
            }
            HStack(spacing: 6) {
                if decision.options.isEmpty {
                    TextField("답을 적고 Return", text: $text)
                        .textFieldStyle(.plain).font(.system(size: 12))
                        .padding(.horizontal, 9).frame(height: 26)
                        .background(Capsule().fill(Ink.chip))
                        .onSubmit { send(text) }
                } else {
                    ForEach(decision.options, id: \.self) { o in
                        Button(o) { send(o) }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 11).frame(height: 26)
                            .background(Capsule().fill(Ink.chip))
                            .overlay(Capsule().stroke(Ink.line, lineWidth: 0.5))
                    }
                }
                Spacer(minLength: 0)
                Button("넘기기") { send("") }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                    .help("답하지 않고 결정함에서 뺍니다. 기다리던 에이전트는 빈 답을 받습니다.")
            }
            if !decision.cwd.isEmpty {
                Text(folder(decision.cwd) + " · " + decision.id).font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.chip))
    }

    func send(_ v: String) { _ = AgentInbox.shared.answer(id: decision.id, value: v.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

struct StatusRow: View {
    let status: AgentStatus
    var body: some View {
        HStack(spacing: 9) {
            Group {
                switch status.state {
                case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case "failed": Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                default: ProgressRing(value: status.progress)
                }
            }
            .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.text).font(.system(size: 12)).lineLimit(1)
                let sub = [folder(status.cwd), status.detail].filter { !$0.isEmpty }.joined(separator: " · ")
                if !sub.isEmpty { Text(sub).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 4)
            if let p = status.progress, status.state == "running" {
                Text("\(Int(p * 100))%").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(ago(status.updated)).font(.system(size: 10.5)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

struct AnsweredRow: View {
    let decision: Decision
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "checkmark.bubble").foregroundStyle(.secondary).frame(width: 16)
            Text(decision.question).font(.system(size: 12)).lineLimit(1).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text((decision.answer ?? "").isEmpty ? "넘김" : decision.answer!).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}
