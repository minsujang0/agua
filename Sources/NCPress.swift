import AppKit

/// 알림 센터에 남아 있는 원래 알림을 접근성 API로 대신 누른다.
/// 시스템이 그 앱에 '알림이 눌렸다'는 신호를 그대로 보내므로 앱이 원래 가던 곳(카톡 채팅방, Slack 스레드 등)으로 정확히 간다.
/// 알림 센터 패널이 닫혀 있어도 NotificationCenter 프로세스의 "Notification Center" 창에 항목이 살아 있고,
/// 항목의 AXIdentifier가 알림 DB record.uuid와 같다(macOS 27에서 확인).
/// 묶음(스택)은 맨 위 알림의 uuid를 달고 있고, 한 번 누르면 펼쳐지기만 한다. 그래서 스택이면 펼친 뒤 다시 찾아 누른다.
enum NCPress {
    static let prefKey = "notifOpenViaNC"
    static var enabled: Bool { UserDefaults.standard.object(forKey: prefKey) as? Bool ?? true }

    /// 마지막 시도에서 거친 단계(검증용)
    nonisolated(unsafe) static var last = ""
    /// 눌렀으면 true. 알림 센터에서 이미 지워졌거나 찾지 못하면 false(호출 쪽이 딥링크로 연다).
    static func press(uuid: String, appName: String) -> Bool {
        last = "start trusted=\(AXIsProcessTrusted())"
        guard !uuid.isEmpty, AXIsProcessTrusted(),
              let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first
        else { return false }
        let root = AXUIElementCreateApplication(nc.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1.0)

        if let e = find(root, id: uuid) { return hit(e, root: root, uuid: uuid) }
        // 스택 안쪽 알림은 펼치기 전엔 트리에 없다: 같은 앱의 스택을 펼치고 다시 찾는다
        let stacks = alerts(root).filter { subrole($0) == "AXNotificationCenterAlertStack" && desc($0).hasPrefix(appName) }
        guard !stacks.isEmpty else { return false }
        for s in stacks { AXUIElementPerformAction(s, kAXPressAction as CFString) }
        Thread.sleep(forTimeInterval: 0.4)
        if let e = find(root, id: uuid) { return hit(e, root: root, uuid: uuid) }
        return false
    }

    private static func hit(_ e: AXUIElement, root: AXUIElement, uuid: String) -> Bool {
        last += " hit:\(subrole(e))"
        if subrole(e) == "AXNotificationCenterAlertStack" {
            let r1 = AXUIElementPerformAction(e, kAXPressAction as CFString); last += " expand=\(r1.rawValue)"
            Thread.sleep(forTimeInterval: 0.4)
            let again = find(root, id: uuid); last += " again=\(again.map(subrole) ?? "nil")"
            guard let again, subrole(again) == "AXNotificationCenterAlert" else { return false }
            return AXUIElementPerformAction(again, kAXPressAction as CFString) == .success
        }
        return AXUIElementPerformAction(e, kAXPressAction as CFString) == .success
    }

    // MARK: 닫기(Agua에서 치우거나 읽은 알림을 알림 센터에서도 지운다)

    private static let closeQueue = DispatchQueue(label: "agua.ncclose", qos: .utility)
    static let closePrefKey = "notifSyncNC"
    static var closeEnabled: Bool { UserDefaults.standard.object(forKey: closePrefKey) as? Bool ?? true }
    /// 마지막 닫기 결과(검증용)
    nonisolated(unsafe) static var lastClose = ""
    nonisolated(unsafe) static var lastWindows: [String] = []

    /// 이 uuid들의 알림을 알림 센터에서 닫는다. 뒤에서 돌고, 이미 없는 건 건너뛴다.
    /// 한 건짜리 항목은 '닫기' 동작을 부른다. 묶음(스택)은 '모두 지우기'를 부르면 묶음 안 다른 알림까지 지워지므로,
    /// 펼친 뒤 안쪽 항목을 하나씩 닫는다.
    static func close(uuids: [String], appNames: Set<String>) {
        let want = Set(uuids.filter { !$0.isEmpty })
        guard closeEnabled, !want.isEmpty else { return }
        closeQueue.async {
            guard AXIsProcessTrusted(),
                  let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else { return }
            let root = AXUIElementCreateApplication(nc.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 1.0)
            var left = want, closed = 0, expanded = 0
            func sweep() {
                for e in alerts(root) where subrole(e) == "AXNotificationCenterAlert" {
                    guard let id = attr(e, kAXIdentifierAttribute) as? String, left.contains(id) else { continue }
                    if perform(e, names: ["닫기", "Close"]) { closed += 1; left.remove(id) }
                }
            }
            sweep()
            if !left.isEmpty {
                // 남은 건 묶음 안에 있다: 그 앱의 묶음을 펼치고 다시 찾는다
                let stacks = alerts(root).filter { e in subrole(e) == "AXNotificationCenterAlertStack" && appNames.contains { desc(e).hasPrefix($0) } }
                for st in stacks { AXUIElementPerformAction(st, kAXPressAction as CFString); expanded += 1 }
                if expanded > 0 { Thread.sleep(forTimeInterval: 0.4); sweep() }
            }
            lastClose = "want=\(want.count) closed=\(closed) expanded=\(expanded) left=\(left.count)"
        }
    }

    /// 이름이 '…'로 시작하는 동작(현지화된 이름, 예: "Name:닫기\nTarget:…")을 부른다
    private static func perform(_ e: AXUIElement, names: [String]) -> Bool {
        var arr: CFArray?
        guard AXUIElementCopyActionNames(e, &arr) == .success, let acts = arr as? [String] else { return false }
        guard let a = acts.first(where: { act in names.contains { act.hasPrefix("Name:\($0)\n") || act == $0 } }) else { return false }
        return AXUIElementPerformAction(e, a as CFString) == .success
    }

    /// 진단: 알림 센터에 지금 있는 모든 항목 id(묶음은 펼쳐서 안쪽까지). 누르지는 않는다.
    static func allIDs(expandApps: Set<String>) -> (ids: Set<String>, stacks: [String: Int]) {
        guard AXIsProcessTrusted(),
              let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else { return ([], [:]) }
        let root = AXUIElementCreateApplication(nc.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1.0)
        var stacks: [String: Int] = [:]
        for st in alerts(root) where subrole(st) == "AXNotificationCenterAlertStack" {
            let d = desc(st)
            guard let app = expandApps.first(where: { d.hasPrefix($0) }) else { continue }
            stacks[app, default: 0] += 1
            AXUIElementPerformAction(st, kAXPressAction as CFString)
        }
        if !stacks.isEmpty { Thread.sleep(forTimeInterval: 0.5) }
        return (Set(alerts(root).compactMap { attr($0, kAXIdentifierAttribute) as? String }), stacks)
    }

    /// 진단: 알림 센터 항목들의 subrole·uuid·설명·동작 이름(aguactl ncprobe)
    static func probe() -> [[String: Any]] {
        guard AXIsProcessTrusted(),
              let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else { return [] }
        let root = AXUIElementCreateApplication(nc.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1.0)
        let ws = (attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? []).map { (attr($0, kAXTitleAttribute) as? String) ?? "?" }
        lastWindows = ws
        return alerts(root).prefix(6).map { e in
            var names: CFArray?
            AXUIElementCopyActionNames(e, &names)
            return ["subrole": subrole(e), "id": attr(e, kAXIdentifierAttribute) as? String ?? "",
                    "desc": String(desc(e).prefix(30)), "actions": (names as? [String]) ?? []] as [String: Any]
        }
    }

    private static func attr(_ e: AXUIElement, _ k: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
    }
    private static func subrole(_ e: AXUIElement) -> String { attr(e, kAXSubroleAttribute) as? String ?? "" }
    private static func desc(_ e: AXUIElement) -> String { attr(e, kAXDescriptionAttribute) as? String ?? "" }

    private static func windows(_ root: AXUIElement) -> [AXUIElement] {
        (attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter { (attr($0, kAXTitleAttribute) as? String) == "Notification Center" }
    }
    /// 알림 항목(단일·스택)만 모은다. 항목 안쪽(제목·본문 텍스트)으로는 내려가지 않는다.
    private static func alerts(_ root: AXUIElement) -> [AXUIElement] {
        var out: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ d: Int) {
            if subrole(e).hasPrefix("AXNotificationCenterAlert") { out.append(e); return }
            if d > 8 { return }
            for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(c, d + 1) }
        }
        for w in windows(root) { walk(w, 0) }
        return out
    }
    private static func find(_ root: AXUIElement, id: String) -> AXUIElement? {
        alerts(root).first { (attr($0, kAXIdentifierAttribute) as? String) == id }
    }
}
