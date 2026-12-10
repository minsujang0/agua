import AppKit
import SwiftUI
import Combine
import IOKit
import IOKit.ps
import EventKit

// MARK: 트레이 상세 패널(배터리 · 시계)
//
// 트레이의 배터리 표시나 시계를 누르면 그 위에 유리 패널을 띄운다. 미디어 카드처럼 투명 패널 위에 유리 조각을 얹고,
// 모습은 시스템 라이트/다크를 따른다. `aguactl battery`, `aguactl clock`으로도 연다.

enum TrayPanelHost {
    enum Kind: String { case battery, clock }

    static var panel: GlassPanel?
    static var kind: Kind?
    static var closedAt = Date.distantPast
    static var closedKind: Kind?

    /// 누른 자리(마우스 x) 위에 연다. 같은 것을 다시 누르면 닫고, 다른 것을 누르면 바꿔 연다.
    static func toggle(_ k: Kind, fromCLI: Bool = false) {
        PreviewController.shared.hide()
        if let p = panel, p.isVisible {
            let same = kind == k
            p.dismiss()
            if same { return }
        } else if !fromCLI, closedKind == k, Date().timeIntervalSince(closedAt) < 0.3 {
            return   // 패널 밖 클릭으로 막 닫힌 그 버튼 클릭이면 다시 열지 않는다
        }
        let size = k == .battery ? BatteryPanel.size : ClockPanel.size
        let root: AnyView = k == .battery
            ? AnyView(BatteryPanel(close: { panel?.dismiss() }))
            : AnyView(ClockPanel(close: { panel?.dismiss() }))
        let p = GlassPanel(root, size: size, corner: 24, bare: true)
        p.onClose = { [weak p] in
            closedAt = Date(); closedKind = kind
            if panel === p { panel = nil; kind = nil }
        }
        let mouse = NSEvent.mouseLocation
        let screen = fromCLI ? (NSScreen.main ?? NSScreen.screens[0])
            : (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0])
        let midX = fromCLI ? screen.frame.maxX - size.width / 2 - 24 : mouse.x
        let x = min(max(midX - size.width / 2, screen.frame.minX + 8), screen.frame.maxX - size.width - 8)
        p.present(at: NSRect(x: x, y: screen.frame.minY + AppDelegate.barHeight + 10, width: size.width, height: size.height))
        panel = p; kind = k
    }
}

// MARK: 배터리 정보

struct BatteryInfo {
    var percent: Int
    var onAC: Bool
    var charging: Bool
    var fullyCharged: Bool
    var minutesToEmpty: Int?
    var minutesToFull: Int?
    var cycleCount: Int?
    var healthPercent: Int?          // 지금 완충 용량 / 설계 용량
    var designCapacity: Int?         // mAh
    var fullCapacity: Int?           // mAh
    var adapterName: String?
    var adapterWatts: Int?
    var systemWatts: Double?         // 지금 맥 전체가 쓰는 전력
    var batteryWatts: Double?        // 배터리로 들어가거나(+) 나가는(-) 전력
    var lowPower: Bool

    static func read() -> BatteryInfo? {
        guard let ps = BarModel.readBattery() else { return nil }
        var b = BatteryInfo(percent: ps.0, onAC: ps.1, charging: false, fullyCharged: false, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        // 남은 시간은 전원 소스 쪽이 macOS 메뉴와 같은 값을 준다
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for src in list {
                guard let d = IOPSGetPowerSourceDescription(info, src)?.takeUnretainedValue() as? [String: Any],
                      d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
                b.charging = d[kIOPSIsChargingKey] as? Bool ?? false
                b.fullyCharged = d[kIOPSIsChargedKey] as? Bool ?? false
                if let t = d[kIOPSTimeToEmptyKey] as? Int, t > 0 { b.minutesToEmpty = t }
                if let t = d[kIOPSTimeToFullChargeKey] as? Int, t > 0 { b.minutesToFull = t }
            }
        }
        // 성능·충전 횟수·어댑터·전력은 AppleSmartBattery 레지스트리에서
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if svc != 0 {
            defer { IOObjectRelease(svc) }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let r = props?.takeRetainedValue() as? [String: Any] {
                b.cycleCount = r["CycleCount"] as? Int
                let data = r["BatteryData"] as? [String: Any] ?? [:]
                let design = (r["DesignCapacity"] as? Int) ?? (data["DesignCapacity"] as? Int)
                let nominal = (r["NominalChargeCapacity"] as? Int) ?? (data["NominalChargeCapacity"] as? Int)
                    ?? (r["AppleRawMaxCapacity"] as? Int)
                b.designCapacity = design; b.fullCapacity = nominal
                if let d = design, let n = nominal, d > 0 { b.healthPercent = min(100, Int((Double(n) / Double(d) * 100).rounded())) }
                if let a = r["AdapterDetails"] as? [String: Any], (r["ExternalConnected"] as? Bool) ?? b.onAC {
                    b.adapterWatts = a["Watts"] as? Int
                    b.adapterName = (a["Name"] as? String) ?? (a["Description"] as? String)
                }
                if let t = r["PowerTelemetryData"] as? [String: Any], let load = t["SystemLoad"] as? Int, load > 0 {
                    b.systemWatts = Double(load) / 1000
                }
                if let v = r["Voltage"] as? Int, let a = r["Amperage"] as? Int, a != 0 {
                    b.batteryWatts = Double(v) * Double(a) / 1_000_000
                }
            }
        }
        return b
    }

    /// 한 줄 상태: "충전 중 · 완충까지 1시간 12분" 같은 말
    var statusLine: String {
        if charging { return minutesToFull.map { "충전 중 · 완충까지 \(Self.dur($0))" } ?? "충전 중" }
        if onAC { return fullyCharged || percent >= 100 ? "완충됨 · 전원 연결됨" : "전원 연결됨 · 충전 대기" }
        return minutesToEmpty.map { "배터리 사용 중 · \(Self.dur($0)) 남음" } ?? "배터리 사용 중 · 남은 시간 계산 중"
    }

    static func dur(_ m: Int) -> String { m >= 60 ? "\(m / 60)시간 \(m % 60)분" : "\(m)분" }
}

// MARK: 배터리 패널

struct BatteryPanel: View {
    var close: () -> Void
    @State private var info = BatteryInfo.read()
    private let tick = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    static let size = NSSize(width: 340, height: 340)

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            if let b = info {
                VStack(alignment: .leading, spacing: 16) {
                    header(b)
                    stats(b)
                }
                .padding(18)
                .glassCard(24)
                footer(b)
            } else {
                Text("이 맥에는 배터리가 없습니다").font(.system(size: 13)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(24).glassCard(24)
            }
        }
        .background(Color.clear.contentShape(Rectangle()).onTapGesture { close() })
        .onReceive(tick) { _ in info = BatteryInfo.read() }
    }

    func color(_ b: BatteryInfo) -> Color {
        if b.charging || b.onAC { return .green }
        if b.lowPower { return .yellow }
        return b.percent <= 20 ? .red : .primary
    }

    func header(_ b: BatteryInfo) -> some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.12), lineWidth: 7)
                Circle().trim(from: 0, to: CGFloat(b.percent) / 100)
                    .stroke(color(b), style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: b.charging ? "bolt.fill" : b.onAC ? "powerplug.fill" : "battery.75")
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(color(b))
            }
            .frame(width: 66, height: 66)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(b.percent)%").font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(b.statusLine).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    func stats(_ b: BatteryInfo) -> some View {
        let cells: [(String, String, String)] = [
            ("heart", "배터리 성능", b.healthPercent.map { "\($0)%" } ?? "—"),
            ("arrow.triangle.2.circlepath", "충전 횟수", b.cycleCount.map { "\($0)회" } ?? "—"),
            ("bolt.horizontal", "지금 쓰는 전력", b.systemWatts.map { String(format: "%.1fW", $0) } ?? "—"),
            ("powerplug", "어댑터", b.adapterWatts.map { "\($0)W" } ?? (b.onAC ? "연결됨" : "없음")),
        ]
        return VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(cells, id: \.1) { c in
                    VStack(alignment: .leading, spacing: 3) {
                        Label(c.1, systemImage: c.0).font(.system(size: 10.5)).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                        Text(c.2).font(.system(size: 16, weight: .semibold, design: .rounded)).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.06)))
                }
            }
            if let full = b.fullCapacity, let design = b.designCapacity {
                // 어댑터 와트는 위 칸에 있으니 여기엔 용량만 둔다(이름까지 붙이면 패널 폭을 넘어 끝이 잘린다)
                Text("완충 용량 \(full) mAh · 새것일 때 \(design) mAh")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1).minimumScaleFactor(0.85)
            }
        }
    }

    func footer(_ b: BatteryInfo) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: b.lowPower ? "tortoise.fill" : "tortoise")
                Text(b.lowPower ? "저전력 모드 켜짐" : "저전력 모드 꺼짐")
            }
            .font(.system(size: 12)).foregroundStyle(b.lowPower ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
            Spacer(minLength: 0)
            Button {
                close()
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!)
            } label: {
                Text("배터리 설정").font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassCard(20)
    }
}

// MARK: 시계 패널

struct ClockPanel: View {
    var close: () -> Void
    @State private var month = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: Date()))!
    /// 오늘 남은 일정이 없을 때 대신 보여 줄 앞으로 7일 안의 일정(패널을 열 때 한 번 뒤에서 받는다)
    @State private var later: [EKEvent] = []

    static let size = NSSize(width: 340, height: 580)

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 2) {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.timeFmt.string(from: ctx.date))
                            .font(.system(size: 38, weight: .semibold, design: .rounded)).monospacedDigit()
                        Text(Self.longDateFmt.string(from: ctx.date)).font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .glassCard(24)

            MonthGrid(month: $month).padding(16).glassCard(24)

            agenda.padding(.horizontal, 16).padding(.vertical, 12).glassCard(20)
        }
        .onAppear(perform: loadLater)
        .background(Color.clear.contentShape(Rectangle()).onTapGesture { close() })
    }

    var agenda: some View {
        let feed = CalendarFeed.shared
        let today = feed.upcoming(limit: 3)
        let evs = today.isEmpty ? later : today
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(today.isEmpty && !later.isEmpty ? "다음 일정" : "오늘 남은 일정").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { close(); CalendarFeed.openCalendarApp() } label: {
                    Text("캘린더 열기").font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            if feed.undetermined {
                Button { feed.requestAccess() } label: {
                    Label("캘린더 연결", systemImage: "calendar.badge.plus").font(.system(size: 12))
                }.buttonStyle(.plain)
            } else if evs.isEmpty {
                Text("앞으로 7일 동안 일정이 없습니다").font(.system(size: 12)).foregroundStyle(.tertiary)
            } else {
                ForEach(evs, id: \.calendarItemIdentifier) { e in
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5).fill(Color(nsColor: e.calendar?.color ?? .systemGray)).frame(width: 3, height: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.title ?? "일정").font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Text(Self.dayLabel(e.startDate) + Self.hm.string(from: e.startDate) + " – " + Self.hm.string(from: e.endDate))
                                .font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    /// 오늘 일정이면 빈칸, 아니면 "내일 " · "12월 14일 (일) " 같은 날짜 머리
    static func dayLabel(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "" }
        if cal.isDateInTomorrow(d) { return "내일 " }
        return dayFmt.string(from: d) + " "
    }

    func loadLater() {
        let feed = CalendarFeed.shared
        guard feed.authorized else { return }
        let store = feed.store
        DispatchQueue.global(qos: .userInitiated).async {
            let now = Date()
            let pred = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(7 * 86400), calendars: nil)
            let evs = store.events(matching: pred)
                .filter { !$0.isAllDay && $0.status != .canceled && $0.startDate > now }
                .sorted { $0.startDate < $1.startDate }
            DispatchQueue.main.async { later = Array(evs.prefix(3)) }
        }
    }

    static let dayFmt: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = "M월 d일 (E)"; return f }()
    static let timeFmt: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = "a h:mm:ss"; return f }()
    static let longDateFmt: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = "yyyy년 M월 d일 EEEE"; return f }()
    static let hm: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = "a h:mm"; return f }()
}

/// 한 달 달력. 오늘은 채운 동그라미, 지난달·다음달 날짜는 흐리게.
struct MonthGrid: View {
    @Binding var month: Date
    private let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.locale = Locale(identifier: "ko_KR"); c.firstWeekday = 1; return c }()
    private static let titleFmt: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = "yyyy년 M월"; return f }()

    var days: [Date] {
        let first = month
        let lead = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        let start = cal.date(byAdding: .day, value: -lead, to: first)!
        return (0..<42).map { cal.date(byAdding: .day, value: $0, to: start)! }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(Self.titleFmt.string(from: month)).font(.system(size: 14, weight: .semibold))
                Spacer()
                Group {
                    navButton("chevron.up") { step(-1) }
                    Button("오늘") { month = cal.date(from: cal.dateComponents([.year, .month], from: Date()))! }
                        .font(.system(size: 11, weight: .medium)).buttonStyle(.plain).foregroundStyle(.secondary)
                    navButton("chevron.down") { step(1) }
                }
            }
            let cols = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
            LazyVGrid(columns: cols, spacing: 4) {
                ForEach(Array(["일", "월", "화", "수", "목", "금", "토"].enumerated()), id: \.offset) { i, s in
                    Text(s).font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(i == 0 ? AnyShapeStyle(Color.red.opacity(0.75)) : AnyShapeStyle(.secondary))
                }
                ForEach(days, id: \.self) { d in
                    let inMonth = cal.isDate(d, equalTo: month, toGranularity: .month)
                    let today = cal.isDateInToday(d)
                    let sunday = cal.component(.weekday, from: d) == 1
                    Text("\(cal.component(.day, from: d))")
                        .font(.system(size: 12, weight: today ? .bold : .regular)).monospacedDigit()
                        .foregroundStyle(today ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                                         : sunday ? AnyShapeStyle(Color.red.opacity(inMonth ? 0.8 : 0.35))
                                         : inMonth ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                        .frame(width: 30, height: 30)
                        .background { if today { Circle().fill(Color.primary) } }
                }
            }
        }
        // 트랙패드로 위·아래 넘기기 대신 버튼만 둔다(스크롤 이벤트는 바 패널과 섞인다)
    }

    func navButton(_ sym: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: sym).font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24).background(Circle().fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
    }

    func step(_ n: Int) { month = cal.date(byAdding: .month, value: n, to: month)! }
}
