import XCTest
@testable import Yabaibye

final class UpdateHandoffTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor func testHelperMustFinishPreflightBeforeAuthorization() async throws {
        let handoff = UpdateHandoff(root: try directory())
        let helper = Task.detached { try handoff.awaitPermission(timeout: 3) }
        try await handoff.authorize(whileRunning: { true }, canInstall: { true }, timeout: 3)
        try await helper.value
    }

    @MainActor func testPreflightErrorReachesParentWithoutCommitting() async throws {
        let root = try directory()
        let handoff = UpdateHandoff(root: root)
        try handoff.reportFailure("签名验证失败")
        do {
            try await handoff.authorize(whileRunning: { false }, canInstall: { true })
            XCTFail("Parent must remain running")
        } catch { XCTAssertEqual(error.localizedDescription, "签名验证失败") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("install").path))
    }

    @MainActor func testTimeoutAndCancellationKeepOriginalAppRunning() async throws {
        let root = try directory()
        let handoff = UpdateHandoff(root: root)
        do {
            try await handoff.authorize(whileRunning: { true }, canInstall: { true }, timeout: 0)
            XCTFail("Cannot authorize a stalled helper")
        } catch { XCTAssertTrue(error.localizedDescription.contains("超时")) }
        let task = Task { @MainActor in
            try await handoff.authorize(whileRunning: { true }, canInstall: { true }, timeout: 2)
        }
        task.cancel()
        do { try await task.value; XCTFail("Cancelled operation should stop") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("install").path))
    }

    @MainActor func testRecheckInstallPermissionWhenHelperIsReady() async throws {
        let root = try directory()
        let handoff = UpdateHandoff(root: root)
        try Data().write(to: root.appendingPathComponent("ready"))
        do {
            try await handoff.authorize(whileRunning: { true }, canInstall: { false })
            XCTFail("Practice or smoke test started during verification")
        } catch { XCTAssertTrue(error.localizedDescription.contains("练习")) }
        XCTAssertThrowsError(try handoff.awaitPermission(timeout: 0))
    }
}
