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

    private func attach(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard observers[pid] == nil, pid != ProcessInfo.processInfo.processIdentifier else { return }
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
            AXObserverAddNotification(obs, ax, n as CFString, me)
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
              let primary = NSScreen.screens.first else { return }

        // AX 좌표는 주 화면 좌상단 기준(아래로 +). 화면 프레임을 같은 좌표로 바꾼다.
        let ph = primary.frame.height
        let center = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
        guard let screen = NSScreen.screens.first(where: { s in
            let top = ph - s.frame.maxY
            return center.x >= s.frame.minX && center.x < s.frame.maxX && center.y >= top && center.y < top + s.frame.height
        }) else { return }
        let screenTop = ph - screen.frame.maxY
        let barTop = screenTop + screen.frame.height - barHeight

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
