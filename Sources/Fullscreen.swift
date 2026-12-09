import AppKit

// MARK: - 전체화면에서 바 숨기기
// 바 패널은 모든 스페이스에 붙어(canJoinAllSpaces) 상태 막대 높이에 떠 있어서, 앱을 전체화면으로 바꿔도 그 위에 남는다.
// 그래서 화면마다 '화면을 통째로 덮은 창'이 있는지 보고, 있으면 그 화면의 바를 감춘다.
// 감춘 동안 커서를 화면 맨 아래 끝에 대면 바가 잠깐 올라오고(Dock과 같다), 바에서 위로 벗어나면 다시 내려간다.
// 예: Safari 동영상을 전체화면으로 보면 바가 사라지고, 커서를 맨 아래로 내리면 바가 떠서 다른 앱을 고를 수 있다.

enum FullscreenPrefs {
    static let hide = "barHideInFullscreen"
}

final class FullscreenWatcher {
    static let shared = FullscreenWatcher()
    /// 전체화면 창이 있어 바를 감춘 화면(NSScreen 번호)
    private(set) var covered: Set<CGDirectDisplayID> = []
    /// 커서를 아래 끝에 대서 잠깐 꺼낸 화면
    private var revealed: Set<CGDirectDisplayID> = []
    private var timer: Timer?
    private var monitors: [Any] = []

    var enabled: Bool { UserDefaults.standard.object(forKey: FullscreenPrefs.hide) as? Bool ?? true }

    func start() {
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                // 전체화면 전환 애니메이션이 끝난 뒤 다시 본다
                self?.update()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self?.update() }
            }
        }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.update() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let move: (NSEvent?) -> Void = { [weak self] _ in self?.mouseMoved() }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { move($0) }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { move($0); return $0 }) { monitors.append(l) }
        update()
    }

    static func displayID(_ s: NSScreen) -> CGDirectDisplayID {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// 화면을 통째로(메뉴 막대 자리까지) 덮은 보통 창이 있나. 최대화한 창은 메뉴 막대만큼 짧아서 해당하지 않는다.
    static func hasFullscreenWindow(on screen: NSScreen) -> Bool {
        guard let main = NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let f = screen.frame
        // CG 좌표(왼쪽 위 원점)로 바꾼 화면 틀
        let cg = CGRect(x: f.minX, y: main.frame.maxY - f.maxY, width: f.width, height: f.height)
        let me = ProcessInfo.processInfo.processIdentifier
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            if abs(r.minX - cg.minX) < 1, abs(r.minY - cg.minY) < 1, r.width >= cg.width - 1, r.height >= cg.height - 1 { return true }
        }
        return false
    }

    func update() {
        var now: Set<CGDirectDisplayID> = []
        if enabled {
            for s in NSScreen.screens where Self.hasFullscreenWindow(on: s) { now.insert(Self.displayID(s)) }
        }
        revealed.formIntersection(now)
        covered = now
        apply()
    }

    private func apply() {
        for p in AppDelegate.shared.panels {
            guard let s = p.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(p.frame) }) else { continue }
            let id = Self.displayID(s)
            let hide = covered.contains(id) && !revealed.contains(id)
            if hide, p.isVisible {
                NSAnimationContext.runAnimationGroup({ c in c.duration = 0.15; p.animator().alphaValue = 0 }) {
                    if self.covered.contains(id) && !self.revealed.contains(id) { p.orderOut(nil) }
                }
            } else if !hide, !p.isVisible || p.alphaValue < 1 {
                if !p.isVisible { p.alphaValue = 0; p.orderFrontRegardless() }
                NSAnimationContext.runAnimationGroup { c in c.duration = 0.15; p.animator().alphaValue = 1 }
            }
        }
    }

    private func mouseMoved() {
        guard !covered.isEmpty else { return }
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { $0.frame.insetBy(dx: 0, dy: -1).contains(m) }) else { return }
        let id = Self.displayID(s)
        guard covered.contains(id) else { return }
        if !revealed.contains(id), m.y <= s.frame.minY + 2 {
            revealed.insert(id); apply()
        } else if revealed.contains(id), m.y > s.frame.minY + AppDelegate.barHeight + 30, !overlayOpen {
            revealed.remove(id); apply()
        }
    }

    /// 바에서 띄운 패널(시작 메뉴·미리보기 등)이 떠 있으면 바를 내리지 않는다
    private var overlayOpen: Bool {
        PreviewController.shared.isVisible || NSApp.windows.contains { $0 is GlassPanel && $0.isVisible }
    }
}
