import AppKit

/// 카카오톡 알림을 누르면 그 대화방을 직접 연다.
/// 카톡 알림에는 딥링크가 없고, 알림 센터의 원래 알림은 목록 창이 비어 있을 때가 많아 대신 누를 수 없다.
/// 그래서 카톡 앱의 접근성 트리를 쓴다(2026-12 확인):
///  - 이미 열린 대화방은 창 제목이 방 이름이다 → 그 창을 앞으로.
///  - 아니면 메인 창 '채팅' 탭 표의 줄마다 방 이름 글자가 있다 → 그 줄을 고르고 카톡에만 Return을 보내 연다.
/// 예: 알림 제목 "박정기" → 창 "박정기"가 있으면 올리고, 없으면 채팅 목록에서 "박정기" 줄을 골라 연다.
enum KakaoOpen {
    static func isKakao(_ bundle: String) -> Bool { bundle.lowercased() == "com.kakao.kakaotalkmac" }

    /// 뒤 스레드에서 부른다. 대화방 창이 앞에 뜨면 true.
    static func open(room: String) -> Bool {
        let room = room.trimmingCharacters(in: .whitespaces)
        guard !room.isEmpty, AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.kakao.KakaoTalkMac").first
                ?? NSWorkspace.shared.runningApplications.first(where: { isKakao($0.bundleIdentifier ?? "") }) else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1.0)

        if let w = roomWindow(root, room) { front(app, w); return true }

        // 메인 창: '채팅' 탭 버튼(chatrooms)이 있는 창
        guard let main = windows(root).first(where: { find($0, depth: 4) { role($0) == "AXButton" && title($0) == "chatrooms" } != nil }) else { return false }
        if let tab = find(main, depth: 4, { role($0) == "AXButton" && title($0) == "chatrooms" }) {
            AXUIElementPerformAction(tab, kAXPressAction as CFString)
            Thread.sleep(forTimeInterval: 0.25)
        }
        guard let table = find(main, depth: 6, { role($0) == "AXTable" }) else { return false }
        let rows = children(table).filter { role($0) == "AXRow" }
        guard let row = rows.first(where: { r in find(r, depth: 3) { role($0) == "AXStaticText" && value($0) == room } != nil }) else { return false }
        AXUIElementSetAttributeValue(table, kAXSelectedRowsAttribute as CFString, [row] as CFArray)
        AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        DispatchQueue.main.sync { NotifCenter.bringFront(app) }
        Thread.sleep(forTimeInterval: 0.15)
        // Return은 카톡 프로세스에만 보낸다(다른 앱으로 새지 않게)
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)?.postToPid(app.processIdentifier)
        }
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.15)
            if let w = roomWindow(root, room) { front(app, w); return true }
        }
        return false
    }

    private static func front(_ app: NSRunningApplication, _ w: AXUIElement) {
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        DispatchQueue.main.sync { NotifCenter.bringFront(app) }
    }

    private static func roomWindow(_ root: AXUIElement, _ room: String) -> AXUIElement? {
        windows(root).first { title($0) == room }
    }

    private static func attr(_ e: AXUIElement, _ k: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
    }
    private static func role(_ e: AXUIElement) -> String { attr(e, kAXRoleAttribute) as? String ?? "" }
    private static func title(_ e: AXUIElement) -> String { attr(e, kAXTitleAttribute) as? String ?? "" }
    private static func value(_ e: AXUIElement) -> String { attr(e, kAXValueAttribute) as? String ?? "" }
    private static func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    private static func windows(_ root: AXUIElement) -> [AXUIElement] { attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? [] }

    private static func find(_ e: AXUIElement, depth: Int, _ ok: (AXUIElement) -> Bool) -> AXUIElement? {
        if ok(e) { return e }
        guard depth > 0 else { return nil }
        for c in children(e) { if let f = find(c, depth: depth - 1, ok) { return f } }
        return nil
    }
}
