import AppKit
import ApplicationServices

// MARK: - 창이 바를 덮지 않게 맞추기
// macOS는 일반 앱이 Dock처럼 화면 영역을 예약하게 해 주지 않는다(visibleFrame은 Dock만 반영).
// 그래서 창이 바 영역까지 내려오면(최대화, 크기 조절, 새 창) 접근성 API로 창 아래 끝을 바 윗선에 맞춘다.
// 드래그 중에는 건드리지 않고, 손을 뗀 뒤 한 번만 맞춘다.

final class WindowFitter {
    static let shared = WindowFitter()

    private var observers: [pid_t: AXObserver] = [:]
    private var pending: [CFHashCode: DispatchWorkItem] = [:]
    private var started = false
    /// 바를 덮은 채로 이미 한 번 맞춰 본 창과 그때의 틀. 줄지 않는 창을 계속 건드리지 않게 한다.
    private var swept: [CGWindowID: CGRect] = [:]

    var barHeight: CGFloat { AppDelegate.barHeight }

    func start() {
        guard !started, AXIsProcessTrusted() else { return }
        started = true
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular { attach(app) }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.attach(a) }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.detach(a.processIdentifier) }
        }
        fitAll()
    }

    func stop() {
        for pid in Array(observers.keys) { detach(pid) }
        started = false
    }

    /// 지금 떠 있는 모든 창을 한 번 맞춘다(켜질 때, 화면 구성이 바뀔 때).
    func fitAll() {
        guard BarModel.shared.fitWindows else { return }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular
            && app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.25)
            let wins: [AXUIElement] = BarModel.attr(ax, kAXWindowsAttribute) ?? []
            wins.forEach(fit)
        }
    }

    /// 알림을 놓친 창을 잡는 안전망. BarModel이 창 목록을 새로 읽을 때마다(1.5초) 부른다.
    /// 예: 로그인 때 Agua와 같은 순간에 켜진 앱은 알림 등록이 실패해, 최대화해도 창이 바를 덮은 채 남았다(2026-12-27).
    func sweep(_ windows: [WindowRef]) {
        guard started, BarModel.shared.fitWindows else { return }
        var over: [CGWindowID: CGRect] = [:]
        for w in windows where !w.minimized && w.windowID != 0 {
            guard let (_, barTop) = barLine(for: w.frame), w.frame.maxY > barTop + 0.5, w.frame.minY < barTop else { continue }
            over[w.windowID] = w.frame
            if swept[w.windowID] != w.frame { schedule(w.element) }
        }
        swept = over   // 바에서 벗어난 창은 잊어서, 다시 최대화하면 또 맞춘다
    }

    /// 이 창(AX 좌표)이 있는 화면의 위 끝과 바 윗선
    private func barLine(for f: CGRect) -> (screenTop: CGFloat, barTop: CGFloat)? {
        // AX 좌표는 주 화면 좌상단 기준(아래로 +). 화면 프레임을 같은 좌표로 바꾼다.
        guard let ph = NSScreen.screens.first?.frame.height else { return nil }
        guard let screen = NSScreen.screens.first(where: { s in
            let top = ph - s.frame.maxY
            return f.midX >= s.frame.minX && f.midX < s.frame.maxX && f.midY >= top && f.midY < top + s.frame.height
        }) else { return nil }
        let top = ph - screen.frame.maxY
        return (top, top + screen.frame.height - barHeight)
    }

    private func attach(_ app: NSRunningApplication, tries: Int = 10) {
        let pid = app.processIdentifier
        guard !app.isTerminated, observers[pid] == nil, pid != ProcessInfo.processInfo.processIdentifier else { return }
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            Unmanaged<WindowFitter>.fromOpaque(refcon).takeUnretainedValue().schedule(element)
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { return }
        let ax = AXUIElementCreateApplication(pid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
                  kAXWindowDeminiaturizedNotification] {
            let e = AXObserverAddNotification(obs, ax, n as CFString, me)
            if e == .cannotComplete || e == .failure || e == .invalidUIElement {
                // 막 켜지는 중이라 앱이 아직 답하지 못한다. 등록된 것으로 치지 말고 잠시 뒤 다시 건다.
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.attach(app, tries: tries - 1) } }
                return
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
    }

    private func detach(_ pid: pid_t) {
        guard let obs = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    }

    /// 크기·위치 변경 알림은 드래그 중 계속 오므로, 잠잠해진 뒤 한 번만 맞춘다.
    private func schedule(_ window: AXUIElement) {
        guard BarModel.shared.fitWindows else { return }
        let key = CFHash(window)
        pending[key]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending[key] = nil
            if NSEvent.pressedMouseButtons & 1 != 0 { self.schedule(window); return }   // 아직 끄는 중
            self.fit(window)
        }
        pending[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func fit(_ w: AXUIElement) {
        let sub: String? = BarModel.attr(w, kAXSubroleAttribute)
        guard sub == (kAXStandardWindowSubrole as String) else { return }
        if (BarModel.attr(w, kAXMinimizedAttribute) as Bool?) == true { return }
        if (BarModel.attr(w, "AXFullScreen") as Bool?) == true { return }
        guard let pos = point(w), let size = size(w), size.height > 0,
              let (screenTop, barTop) = barLine(for: CGRect(origin: pos, size: size)) else { return }

        let bottom = pos.y + size.height
        guard bottom > barTop + 0.5, pos.y < barTop else { return }   // 바와 안 겹치면 그대로

        let newHeight = barTop - pos.y
        var resizable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &resizable)
        if resizable.boolValue && newHeight >= 160 {
            setSize(w, CGSize(width: size.width, height: newHeight))
            // 최소 높이 때문에 덜 줄었으면 위로 올린다
            if let s2 = self.size(w), pos.y + s2.height > barTop + 0.5 {
                setPoint(w, CGPoint(x: pos.x, y: max(screenTop + 25, barTop - s2.height)))
            }
        } else {
            setPoint(w, CGPoint(x: pos.x, y: max(screenTop + 25, barTop - size.height)))
        }
    }

    // MARK: AXValue 헬퍼

    private func point(_ w: AXUIElement) -> CGPoint? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &v) == .success, let v else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    private func size(_ w: AXUIElement) -> CGSize? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &v) == .success, let v else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    private func setSize(_ w: AXUIElement, _ s: CGSize) {
        var s = s
        if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
    }

    private func setPoint(_ w: AXUIElement, _ p: CGPoint) {
        var p = p
        if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
    }
}
