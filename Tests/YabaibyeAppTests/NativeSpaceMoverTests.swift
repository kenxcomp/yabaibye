import XCTest
import AppKit
import YabaibyeCore
@testable import Yabaibye

final class NativeSpaceMoverTests: XCTestCase {
    @MainActor func testDragReleasesLastPointExactlyOnceAfterAnError() throws {
        var events: [(CGEventType, CGPoint)] = []
        let drag = NativeWindowDrag { events.append(($0, $1)) }
        let start = CGPoint(x: 40, y: 30), end = CGPoint(x: 70, y: 30)
        try drag.begin(at: start)
        XCTAssertThrowsError(try drag.begin(at: start))
        try drag.move(to: end)
        drag.end(); drag.end()
        XCTAssertEqual(events.map(\.0), [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(events.last?.1, end)
        XCTAssertFalse(drag.isDown)
        XCTAssertThrowsError(try drag.move(to: end))
    }
    @MainActor func testFailedDragEventStillReleasesAtLastAcceptedPoint() throws {
        var types: [CGEventType] = []
        let drag = NativeWindowDrag { type, _ in
            if type == .leftMouseDragged { throw AppFailure("injected input failure") }
            types.append(type)
        }
        try drag.begin(at: .zero)
        XCTAssertThrowsError(try drag.move(to: CGPoint(x: 5, y: 6)))
        drag.end()
        XCTAssertEqual(types, [.mouseMoved, .leftMouseDown, .leftMouseUp])
        XCTAssertEqual(drag.point, .zero)
    }

    /// Opt-in: only this test's window is moved. Original desktops are restored.
    @MainActor func testLiveMoveToSpaceTwoAndOtherDisplay() async throws {
        guard ProcessInfo.processInfo.environment["YABAIBYE_RUN_SPACE_INTEGRATION"] == "1",
              let fixtureApp = ProcessInfo.processInfo.environment["YABAIBYE_MOVE_FIXTURE_APP"] else {
            throw XCTSkip("Requires an authorized GUI session; set YABAIBYE_RUN_SPACE_INTEGRATION=1")
        }
        XCTAssertTrue(AXIsProcessTrusted()); XCTAssertTrue(CGPreflightPostEventAccess())
        _ = NSApplication.shared
        let previous = NSWorkspace.shared.frontmostApplication
        let spaces = Spaces(), before = try Spaces().snapshot()
        guard let target = SpaceRouter.numbered(2, displays: before) else { throw XCTSkip("Needs Space 2") }
        guard Bundle(path: fixtureApp)?.bundleIdentifier == "com.kenxcomp.yabaibye.nativefixture" else { throw AppFailure("Unexpected fixture application") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("YabaibyeSpaceTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let metadata = directory.appendingPathComponent("window.json")
        let stopFile = directory.appendingPathComponent("stop")
        let launch = Process(); launch.executableURL = URL(fileURLWithPath: "/usr/bin/open"); launch.arguments = ["-n", fixtureApp, "--args", directory.path]
        try launch.run(); launch.waitUntilExit()
        defer { try? Data().write(to: stopFile) }
        for _ in 0..<40 {
            if FileManager.default.fileExists(atPath: metadata.path) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let data = try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as! [String: NSNumber]
        let pid = data["pid"]!.int32Value, wid = data["window"]!.uint32Value
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.kenxcomp.yabaibye.nativefixture" else { throw AppFailure("Fixture process is no longer running") }
        let root = AXUIElementCreateApplication(pid)
        guard let element = (AX.value(root, kAXWindowsAttribute) as? [AXUIElement])?.first(where: { Windows.make($0, pid: pid)?.id == wid }),
              let managed = Windows.make(element, pid: pid) else { XCTFail("Cannot identify external fixture window"); return }
        let original = spaces.memberships(managed.id)
        let initialFrame = AX.frame(managed.element)
        let manager = WindowManager(visibleWindows: { [] }, focusedWindow: { Windows.make(element, pid: pid) },
                                    persistLayouts: false, allowedWindows: [managed.identity], registerHotkeys: false)
        var caught: Error?
        do {
            try manager.start()
            manager.execute(.moveToSpace(2))
            try await waitForIdle(manager)
            XCTAssertEqual(spaces.memberships(managed.id), [target.desktop.id], manager.status)
            if let initialFrame, let movedFrame = AX.frame(managed.element) {
                XCTAssertLessThan(abs(movedFrame.minX - initialFrame.minX), 3)
                XCTAssertLessThan(abs(movedFrame.minY - initialFrame.minY), 3)
            }
            XCTAssertEqual(try spaces.snapshot().map(\.current), before.map(\.current), "Move must restore active desktops")
            print("PASS live: production moveToSpace(2), membership confirmed and desktops restored")
            if before.count > 1, let other = before.first(where: { $0.uuid != target.display.uuid }),
               let index = other.spaces.firstIndex(where: { $0.type == 0 && $0.id != other.current }) {
                print("LIVE stage: activate same-display destination before cross-display move")
                try await spaces.focus(target, forceMissionControl: true)
                guard let fresh = Windows.make(element, pid: pid) else { throw AppFailure("Test window disappeared") }
                let cross = SpaceTarget(display: other, desktop: other.spaces[index], missionControlIndex: index)
                let priorCross = try spaces.snapshot().map(\.current)
                print("LIVE stage: move fixture across displays")
                try await spaces.move(fresh, to: cross)
                XCTAssertEqual(spaces.memberships(managed.id), [cross.desktop.id])
                XCTAssertEqual(try spaces.snapshot().map(\.current), priorCross)
                print("PASS live: cross-display move to inactive Space, membership confirmed and desktops restored")
                try await spaces.focus(cross, forceMissionControl: true)
            } else { try await spaces.focus(target, forceMissionControl: true) }
            if let home = before.first(where: { $0.spaces.contains(where: { original.contains($0.id) }) }),
               let index = home.spaces.firstIndex(where: { original.contains($0.id) }),
               let fresh = Windows.make(element, pid: pid) {
                try await spaces.move(fresh, to: SpaceTarget(display: home, desktop: home.spaces[index], missionControlIndex: index))
                XCTAssertEqual(spaces.memberships(managed.id), original)
                print("PASS live: test window returned to original Space")
            }
        } catch { print("LIVE caught \(type(of: error)): \(error.localizedDescription)"); caught = error }
        manager.stop(); try Data().write(to: stopFile)
        for display in before {
            if let fresh = try spaces.snapshot().first(where: { $0.uuid == display.uuid }),
               let index = fresh.spaces.firstIndex(where: { $0.id == display.current }) {
                try await spaces.focus(SpaceTarget(display: fresh, desktop: fresh.spaces[index], missionControlIndex: index), forceMissionControl: true)
            }
        }
        previous?.activate(options: [])
        if let caught { throw caught }
    }
    @MainActor private func waitForIdle(_ manager: WindowManager) async throws {
        for _ in 0..<400 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if manager.isIdle { return }
        }
        throw AppFailure("Live move command timed out")
    }
}
