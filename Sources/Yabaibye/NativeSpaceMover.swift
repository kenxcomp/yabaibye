import AppKit
import SpaceBridge
import YabaibyeCore
import OSLog

/// A native window drag is the SIP-compatible fallback when WindowManager rejects
/// the private bridge. Every mouse-down is paired with mouse-up, including errors.
@MainActor final class NativeWindowDrag {
    private let send: (CGEventType, CGPoint) throws -> Void
    private(set) var point: CGPoint?
    private(set) var isDown = false
    init(send: ((CGEventType, CGPoint) throws -> Void)? = nil) {
        self.send = send ?? { type, point in
            guard let event = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState),
                                      mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
                throw AppFailure("无法创建原生拖拽事件。")
            }
            event.flags = []
            event.post(tap: .cghidEventTap)
        }
    }
    func begin(at point: CGPoint) throws {
        guard !isDown else { throw AppFailure("已有拖拽操作正在进行。") }
        try send(.mouseMoved, point)
        try send(.leftMouseDown, point)
        self.point = point; isDown = true
    }
    func move(to point: CGPoint) throws {
        guard isDown else { throw AppFailure("拖拽尚未开始。") }
        try send(.leftMouseDragged, point)
        self.point = point
    }
    func end() {
        guard isDown, let point else { return }
        try? send(.leftMouseUp, point)
        isDown = false
    }
}

@MainActor final class NativeSpaceMover {
    private let spaces: Spaces
    private let logger = Logger(subsystem: "com.kenxcomp.yabaibye", category: "space-move")
    init(spaces: Spaces) { self.spaces = spaces }
    private func wait(_ seconds: Double = 0.12) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Avoid tabs, text fields, and other controls. Accept only a non-interactive
    /// title-bar hit belonging to the exact window, then prove the window drags
    /// before sending any desktop-switch key.
    private func safeTitlePoint(_ point: CGPoint, window: ManagedWindow) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              var element = hit else { return false }
        let allowed = Set([kAXWindowRole, kAXGroupRole, kAXToolbarRole, kAXStaticTextRole])
        for _ in 0..<20 {
            guard let role = AX.value(element, kAXRoleAttribute) as? String, allowed.contains(role) else { return false }
            if role == kAXWindowRole { return YBWindowID(element) == window.id }
            guard let parent = AX.element(element, kAXParentAttribute) else { return false }
            element = parent
        }
        return false
    }
    private func titleCandidates(in frame: CGRect) -> [CGPoint] {
        // Custom toolbars may be draggable only left of center. Keep sampling
        // near the top edge and still require the exact-window AX hit below.
        [CGPoint(x: frame.maxX - 80, y: frame.minY + 12),
         CGPoint(x: frame.midX, y: frame.minY + 8),
         CGPoint(x: frame.maxX - 35, y: frame.minY + 8),
         CGPoint(x: frame.minX + frame.width * 0.33, y: frame.minY + 12),
         CGPoint(x: frame.minX + frame.width * 0.4, y: frame.minY + 12),
         CGPoint(x: frame.minX + frame.width * 0.28, y: frame.minY + 8)]
    }
    private func begin(_ window: ManagedWindow, drag: NativeWindowDrag) async throws {
        // AX frame/focus can update before the presentation and hit-test tree
        // after a desktop or display transition. Never click through that gap.
        for _ in 0..<12 {
            guard let frame = AX.frame(window.element) else { throw AppFailure("窗口已关闭。") }
            if titleCandidates(in: frame).contains(where: { safeTitlePoint($0, window: window) }) { break }
            try await wait(0.1)
        }
        guard let frame = AX.frame(window.element), let screen = Windows.screen(for: frame) else { throw AppFailure("窗口已关闭。") }
        let candidates = titleCandidates(in: frame)
        for point in candidates where screen.axVisibleFrame.contains(point) && safeTitlePoint(point, window: window) {
            try Task.checkCancellation()
            try drag.begin(at: point)
            try await wait(0.08)
            try drag.move(to: CGPoint(x: point.x + 12, y: point.y))
            try await wait(0.15)
            if let moved = AX.frame(window.element), abs(moved.minX - frame.minX - 12) < 5,
               abs(moved.minY - frame.minY) < 5, abs(moved.width - frame.width) < 3, abs(moved.height - frame.height) < 3 { return }
            drag.end()
            // A maximized/custom-titlebar window may decline the gesture.
            if AX.frame(window.element) != frame { _ = try await AX.applyFrames([(window.element, frame)]) }
        }
        for point in candidates {
            var hit: AXUIElement?
            let result = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
            let role = hit.flatMap { AX.value($0, kAXRoleAttribute) as? String } ?? "unknown"
            logger.info("Native drag unavailable window=\(window.id) frame=\(String(describing: frame), privacy: .public) candidate=\(String(describing: point), privacy: .public) hitRole=\(role, privacy: .public) AX=\(result.rawValue)")
        }
        throw AppFailure("未找到可安全拖拽的标题栏；请先恢复窗口普通尺寸后重试移窗。")
    }

    func move(_ window: ManagedWindow, to target: SpaceTarget) async throws {
        guard CGPreflightPostEventAccess(), AXIsProcessTrusted() else { throw AppFailure("原生移窗需要已有的辅助功能和事件投递权限。") }
        guard !CGEventSource.buttonState(.combinedSessionState, button: .left), spaces.missionControl() == nil else {
            throw AppFailure("请先结束鼠标拖拽或关闭 Mission Control，再重试移窗。")
        }
        let original = try spaces.snapshot()
        guard let sourceID = spaces.checkedMemberships(window.id), sourceID.count == 1,
              let source = original.first(where: { $0.current == sourceID[0] }),
              let destination = original.first(where: { $0.uuid == target.display.uuid }),
              destination.spaces.contains(target.desktop), let targetScreen = spaces.screen(for: destination) else {
            throw AppFailure("原生移窗只能从当前可见桌面开始；请先激活该窗口。")
        }
        let cursor = CGEvent(source: nil)?.location ?? .zero
        let originalFrame = AX.frame(window.element)
        let drag = NativeWindowDrag()
        defer { drag.end(); CGWarpMouseCursorPosition(cursor) }
        var failure: Error?
        do {
            try await Windows.restoreFocus(window)
            try await wait(0.2)
            if source.uuid != destination.uuid {
                try await begin(window, drag: drag)
                guard let from = drag.point else { throw AppFailure("无法开始跨屏拖拽。") }
                // Keep the held title bar away from display edges: macOS can
                // open its tiling/desktop drag overlay near the menu bar.
                let to = CGPoint(x: targetScreen.axVisibleFrame.midX, y: targetScreen.axVisibleFrame.midY)
                for step in 1...24 {
                    try Task.checkCancellation()
                    let fraction = CGFloat(step) / 24
                    try drag.move(to: CGPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction))
                    try await wait(0.015)
                }
                drag.end()
                for _ in 0..<20 {
                    if spaces.checkedMemberships(window.id) == [destination.current] { break }
                    try await wait(0.08)
                }
                guard spaces.checkedMemberships(window.id) == [destination.current] else { throw AppFailure("系统未确认窗口已拖到目标屏幕。") }
                try await wait(0.25)
            }
            if spaces.checkedMemberships(window.id) != [target.desktop.id] {
                try await begin(window, drag: drag)
                try await spaces.focusWhileDragging(target, screen: targetScreen)
                drag.end()
                for _ in 0..<20 {
                    if spaces.checkedMemberships(window.id) == [target.desktop.id] { break }
                    try await wait(0.08)
                }
            }
        } catch { failure = error }
        drag.end()
        if failure == nil, spaces.checkedMemberships(window.id) == [target.desktop.id],
           let actual = AX.frame(window.element) {
            // Do not accumulate the small proof-of-drag offset on every move.
            // A cross-display drop also keeps the title bar and fitting windows
            // inside the destination work area.
            let work = targetScreen.axVisibleFrame
            var origin = source.uuid == destination.uuid ? (originalFrame?.origin ?? actual.origin) : actual.origin
            origin.x = max(work.minX, min(origin.x, work.maxX - actual.width))
            origin.y = max(work.minY, min(origin.y, work.maxY - actual.height))
            if let value = AXValueCreate(.cgPoint, &origin) {
                _ = AXUIElementSetAttributeValue(window.element, kAXPositionAttribute as CFString, value)
                try? await wait(0.12)
            }
        }
        // Cancellation must release input and restore desktops too. An unstructured
        // cleanup task is not cancelled along with the interrupted command.
        let restorationFailure = await Task<Error?, Never> { @MainActor in
            for display in original {
                guard let fresh = try? self.spaces.snapshot().first(where: { $0.uuid == display.uuid }),
                      fresh.current != display.current,
                      let index = fresh.spaces.firstIndex(where: { $0.id == display.current }) else { continue }
                do { try await self.spaces.focus(SpaceTarget(display: fresh, desktop: fresh.spaces[index], missionControlIndex: index), forceMissionControl: true) }
                catch { return error }
            }
            return nil as Error?
        }.value
        if let restorationFailure { throw AppFailure("移窗后恢复原桌面失败：\(restorationFailure.localizedDescription)") }
        if let failure { throw failure }
        guard spaces.checkedMemberships(window.id) == [target.desktop.id] else { throw AppFailure("原生拖拽结束，但窗口未到达目标 Space；未报告成功。") }
    }
}
