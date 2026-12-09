import AppKit
import SwiftUI

/// 내가 알림을 어떻게 다루는지로 채널마다 '실제로 챙겨 보는 정도'를 배운다.
///
/// 신호(채널 키와 앱 둘 다에 쌓는다):
///   알림을 눌러 엶 +1.0 · 더미를 펼쳐 봄 +0.4 · 밀어서 치움 −1.0 · 안 열고 '모두 읽음' −0.3 · 음소거 −2.0
/// 값은 14일 반감기로 바랜다(습관이 바뀌면 따라간다).
///
/// 점수 p(0~1) = 채널이 열릴 확률 추정. Beta(1,1) 사전분포에서 시작하고, 채널 기록이 적으면 앱 점수로 당긴다:
///   p_app = (pos_app + 1) / (n_app + 2)
///   p_ch  = (pos_ch + 3·p_app) / (n_ch + 3)
/// 예: Slack 전체는 자주 열지만(p_app 0.8) #random은 세 번 연달아 치웠다면
///   p = (0 + 2.4) / (3 + 3) = 0.40, 다섯 번이면 (0 + 2.4) / 8 = 0.30, 열 번이면 0.18.
///
/// 쓰는 곳:
///   - 우선순위: AI 주의 > 0이면 +2, 그 위에 p·1.5와 최신도(6시간 반감)를 더해 패널 채널 순서를 정한다.
///   - 주의 보정: 기록이 4 이상 쌓였고 p < 0.2면 AI가 주의를 매겨도 0으로, p > 0.8인데 AI가 0이면 1로.
///   - 요약 힌트: codex 입력에 채널마다 habit(자주 엶/대개 치움)을 실어 AI가 주의를 매길 때 참고하게 한다.
final class NotifPrior: ObservableObject {
    static let shared = NotifPrior()
    static let file = WidgetHost.supportDir.appendingPathComponent("notif-prior.json")
    static let halfLife: Double = 14 * 86400

    struct Stat: Codable { var pos = 0.0; var neg = 0.0; var at = 0.0 }
    enum Signal: Double { case open = 1.0, expand = 0.4, dismiss = -1.0, bulkRead = -0.3, mute = -2.0 }

    @Published private(set) var stats: [String: Stat] = [:]   // "ch:<채널 키>" · "app:<번들>"
    @Published private(set) var revision = 0

    init() {
        if let d = try? Data(contentsOf: Self.file), let s = try? JSONDecoder().decode([String: Stat].self, from: d) { stats = s }
    }

    /// 지금 시각 기준으로 바랜 값
    private func decayed(_ s: Stat?, now: Double) -> Stat {
        guard var s else { return Stat() }
        let f = pow(0.5, max(0, now - s.at) / Self.halfLife)
        s.pos *= f; s.neg *= f; s.at = now
        return s
    }

    func record(_ sig: Signal, channel key: String, bundle: String) {
        let now = Date().timeIntervalSince1970
        for k in ["ch:" + key, "app:" + bundle] {
            var s = decayed(stats[k], now: now)
            if sig.rawValue > 0 { s.pos += sig.rawValue } else { s.neg -= sig.rawValue }
            stats[k] = s
        }
        revision += 1
        save()
    }

    private var saveWork: DispatchWorkItem?
    private func save() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [stats] in
            if let d = try? JSONEncoder().encode(stats) { try? d.write(to: Self.file) }
        }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    /// (p, 근거량) — 근거량은 채널에 쌓인 신호 합
    func score(channel key: String, bundle: String) -> (p: Double, n: Double) {
        let now = Date().timeIntervalSince1970
        let a = decayed(stats["app:" + bundle], now: now)
        let pApp = (a.pos + 1) / (a.pos + a.neg + 2)
        let c = decayed(stats["ch:" + key], now: now)
        let n = c.pos + c.neg
        return ((c.pos + 3 * pApp) / (n + 3), n)
    }

    /// AI 주의 개수를 습관으로 보정한다
    func adjust(attention: Int, channel key: String, bundle: String, unread: Int) -> Int {
        let (p, n) = score(channel: key, bundle: bundle)
        guard n >= 4 else { return attention }
        if p < 0.2 { return 0 }
        if p > 0.8, attention == 0, unread > 0 { return 1 }
        return attention
    }

    /// 패널 정렬용 우선순위(클수록 위)
    func priority(_ ch: NotifChannel, attention: Int) -> Double {
        let (p, _) = score(channel: ch.key, bundle: ch.bundle)
        let age = Date().timeIntervalSince(ch.items.first?.date ?? .distantPast)
        let recency = pow(0.5, max(0, age) / (6 * 3600))
        return (attention > 0 ? 2 : 0) + 1.5 * p + recency
    }

    /// codex에 실을 한 줄 습관
    func habit(channel key: String, bundle: String) -> String {
        let (p, n) = score(channel: key, bundle: bundle)
        if n < 2 { return "기록 적음" }
        if p >= 0.7 { return "사용자가 자주 열어 봄" }
        if p <= 0.3 { return "사용자가 대개 안 보고 치움" }
        return "가끔 봄"
    }

    /// 지금 순위 설명(aguactl 검증용)
    func table(_ channels: [NotifChannel]) -> [[String: Any]] {
        channels.map { ch in
            let (p, n) = score(channel: ch.key, bundle: ch.bundle)
            return ["key": ch.key, "p": (p * 100).rounded() / 100, "n": (n * 10).rounded() / 10]
        }
    }
}

/// 앱·채널 음소거. 음소거된 알림은 칩 개수와 패널에서 빠진다(알림 기록 자체는 그대로).
/// 키: "app:<번들>" 또는 "ch:<채널 키>", 값: 풀리는 시각(계속이면 distantFuture).
final class NotifMute: ObservableObject {
    static let shared = NotifMute()
    static let key = "notifMutes"
    @Published private(set) var until: [String: Double] = [:]

    init() {
        let d = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        until = d.filter { $0.value > now }
    }

    enum Span: CaseIterable {
        case hour, today, forever
        var title: String { switch self { case .hour: "1시간"; case .today: "오늘 하루"; case .forever: "계속" } }
        var end: Double {
            switch self {
            case .hour: return Date().addingTimeInterval(3600).timeIntervalSince1970
            case .today:
                let cal = Calendar.current
                return (cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date())) ?? Date()).timeIntervalSince1970
            case .forever: return Date.distantFuture.timeIntervalSince1970   // 설정 plist에 무한대는 못 넣는다
            }
        }
    }

    func isMuted(_ n: AppNotif) -> Bool { active("app:" + n.bundle) || active("ch:" + n.channelKey) }
    func active(_ k: String) -> Bool { (until[k] ?? 0) > Date().timeIntervalSince1970 }

    func muteApp(_ bundle: String, _ s: Span) { set("app:" + bundle, s.end); NotifPrior.shared.record(.mute, channel: "", bundle: bundle) }
    func muteChannel(_ ch: NotifChannel, _ s: Span) { set("ch:" + ch.key, s.end); NotifPrior.shared.record(.mute, channel: ch.key, bundle: ch.bundle) }
    func unmute(_ k: String) { until[k] = nil; persist() }

    private func set(_ k: String, _ end: Double) { until[k] = end; persist() }
    private func persist() {
        let now = Date().timeIntervalSince1970
        until = until.filter { $0.value > now }
        UserDefaults.standard.set(until, forKey: Self.key)
        NotifCenter.shared.bumpRevision()
    }

    /// 지금 걸린 음소거 목록(이름, 남은 시간)
    var list: [(key: String, label: String, left: String)] {
        let now = Date().timeIntervalSince1970
        return until.filter { $0.value > now }.sorted { $0.key < $1.key }.map { k, v in
            let label: String
            if k.hasPrefix("app:") { label = NotifCenter.appName(String(k.dropFirst(4))) }
            else {
                // 채널 키는 "<번들>|…"(Slack은 팀·채널 ID라 이름은 최근 알림에서 찾는다)
                let rest = String(k.dropFirst(3))
                let bundle = rest.split(separator: "|").first.map(String.init) ?? rest
                let name = NotifChannel.group(NotifCenter.shared.items).first { $0.key == rest }?.name
                label = "\(NotifCenter.appName(bundle)) · \(name ?? "채널")"
            }
            let left = v > now + 365 * 86400 ? "계속" : (v - now < 3600 ? "\(Int((v - now) / 60))분 남음" : "\(Int((v - now) / 3600))시간 남음")
            return (k, label, left)
        }
    }
}

/// 우클릭 '음소거' 하위 메뉴
struct MuteMenu: View {
    let title: String
    let action: (NotifMute.Span) -> Void
    var body: some View {
        Menu(title) {
            ForEach(NotifMute.Span.allCases, id: \.self) { s in Button(s.title) { action(s) } }
        }
    }
}
