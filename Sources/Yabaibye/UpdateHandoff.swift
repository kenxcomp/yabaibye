import Foundation

/// The parent owns the private update directory until it commits the handoff.
/// An early exit, cancellation or timeout must never authorize replacement.
struct UpdateHandoff {
    let root: URL
    private var ready: URL { root.appendingPathComponent("ready") }
    private var commit: URL { root.appendingPathComponent("install") }
    private var failure: URL { root.appendingPathComponent("failure") }

    func reportFailure(_ message: String) throws {
        try Data(message.utf8).write(to: failure, options: .atomic)
    }

    func awaitPermission(timeout: TimeInterval = 30) throws {
        try Data().write(to: ready, options: .atomic)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !FileManager.default.fileExists(atPath: commit.path) {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw AppFailure("未收到安装确认，原版本保持不变。")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    @MainActor func authorize(whileRunning: () -> Bool, canInstall: () -> Bool,
                              timeout: TimeInterval = 200) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            try Task.checkCancellation()
            guard whileRunning() else {
                let message = try? String(contentsOf: failure, encoding: .utf8)
                throw AppFailure(message ?? "更新助手提前退出，原版本仍在运行。请重试或手动安装。")
            }
            if FileManager.default.fileExists(atPath: ready.path) {
                guard canInstall() else { throw AppFailure("请先结束窗口练习或自检，再安装更新。") }
                try Data().write(to: commit, options: .atomic)
                return
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw AppFailure("更新助手准备超时，原版本仍在运行，请重试。")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
