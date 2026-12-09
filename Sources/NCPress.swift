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
