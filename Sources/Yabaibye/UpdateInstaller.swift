import AppKit
import CryptoKit
import Security
import YabaibyeCore

struct UpdateInstallPlan: Codable {
    let destination: String
    let version: String
    let build: Int
    let parentPID: Int32
}

enum UpdateInstaller {
    static let bundleID = "com.kenxcomp.yabaibye"
    static func validDestination(_ url: URL) -> Bool {
        let normalized = url.standardizedFileURL
        let parents = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        return normalized.lastPathComponent == "Yabaibye.app" &&
            parents.contains(normalized.deletingLastPathComponent()) &&
            normalized.resolvingSymlinksInPath() == normalized
    }
    static func currentTeam() throws -> String {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { throw AppFailure("无法读取当前签名。") }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { throw AppFailure("无法读取当前签名。") }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw AppFailure("当前为开发或临时签名版本；请先手动安装已公证的正式版本。")
        }
        return team
    }
    static func verify(_ app: URL, team: String, version: UpdateVersion? = nil) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let text = "anchor apple generic and identifier \"\(bundleID)\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), requirement) == errSecSuccess,
              let bundle = Bundle(url: app), bundle.bundleIdentifier == bundleID,
              bundle.object(forInfoDictionaryKey: "YBReleaseBuild") as? Bool == true else {
            throw AppFailure("更新包签名、开发者身份或应用标识验证失败。")
        }
        if let version {
            guard bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version.version,
                  bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String == String(version.build) else {
                throw AppFailure("更新包版本与发布信息不一致。")
            }
        }
        try run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path], timeout: 90)
    }
    static func verifyInstalled(_ destination: URL, team: String) throws {
        guard validDestination(destination), FileManager.default.isWritableFile(atPath: destination.deletingLastPathComponent().path),
              FileManager.default.isWritableFile(atPath: destination.path) else {
            throw AppFailure("请先将 Yabaibye 安装到可写的 Applications 文件夹；此位置需要手动更新。")
        }
        do { try verify(destination, team: team) }
        catch is CancellationError { throw CancellationError() }
        catch { throw AppFailure("当前安装的应用未通过正式版验证，请从 GitHub Releases 手动安装。") }
    }
    static func prepare(archive: URL, root: URL, digest: String, plan: UpdateInstallPlan, team: String) throws {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
              UpdateArchive.isSafe(data) else { throw AppFailure("更新包校验失败或压缩包结构不安全。") }
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, root.path], timeout: 90)
        let candidate = root.appendingPathComponent("Yabaibye.app")
        guard let version = UpdateVersion(version: plan.version, build: plan.build) else { throw AppFailure("更新版本无效。") }
        try verify(candidate, team: team, version: version)
        try JSONEncoder().encode(plan).write(to: root.appendingPathComponent("install.json"), options: .atomic)
    }

    static func stageHelper(from installed: URL, in root: URL) throws -> URL {
        // A detached Mach-O loses the bundle resources covered by its signature.
        // Preserve the signed bundle, independent of the destination being replaced.
        let copy = root.appendingPathComponent("YabaibyeUpdater.app", isDirectory: true)
        try FileManager.default.copyItem(at: installed, to: copy)
        try verify(copy, team: currentTeam())
        return copy.appendingPathComponent("Contents/MacOS/Yabaibye")
    }

    @MainActor static func launchHelper(in root: URL, canInstall: () -> Bool) async throws {
        let installed = Bundle.main.bundleURL
        let helper = try await offMain { try stageHelper(from: installed, in: root) }
        try Task.checkCancellation()
        let process = Process(); process.executableURL = helper; process.arguments = ["--install-update"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            try await UpdateHandoff(root: root).authorize(whileRunning: { process.isRunning }, canInstall: canInstall)
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    // Run the standalone helper before AppKit registers a second application instance.
    static func runHelper() -> Never {
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        guard bundle.lastPathComponent == "YabaibyeUpdater.app" else { exit(1) }
        let root = bundle.deletingLastPathComponent()
        do { try performHelper(in: root); exit(0) }
        catch { exit(1) }
    }

    static func performHelper(in root: URL) throws {
        let files = FileManager.default
        let attributes = try files.attributesOfItem(atPath: root.path)
        guard root.lastPathComponent.hasPrefix("yabaibye-update-"), root.resolvingSymlinksInPath() == root,
              root.deletingLastPathComponent() == URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.resolvingSymlinksInPath(),
              attributes[.ownerAccountID] as? UInt32 == getuid(),
              (attributes[.posixPermissions] as? Int ?? 0) & 0o077 == 0 else { throw AppFailure("更新助手目录不安全。") }
        let handoff = UpdateHandoff(root: root)
        let plan: UpdateInstallPlan, destination: URL, team: String, version: UpdateVersion
        let candidate = root.appendingPathComponent("Yabaibye.app")
        do {
            plan = try JSONDecoder().decode(UpdateInstallPlan.self, from: Data(contentsOf: root.appendingPathComponent("install.json")))
            destination = URL(fileURLWithPath: plan.destination)
            guard validDestination(destination), plan.parentPID > 1, plan.parentPID != getpid(),
                  let target = UpdateVersion(version: plan.version, build: plan.build) else { throw AppFailure("更新安装目标无效。") }
            version = target
            team = try currentTeam()
            try verify(candidate, team: team, version: version)
            try verifyInstalled(destination, team: team)
            guard let installed = Bundle(url: destination),
                  let oldVersion = installed.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let oldBuild = installed.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                  let oldNumber = Int(oldBuild), let old = UpdateVersion(version: oldVersion, build: oldNumber), version > old else {
                throw AppFailure("更新版本必须高于当前已安装版本。")
            }
            try handoff.awaitPermission()
        } catch {
            try handoff.reportFailure(error.localizedDescription)
            throw error
        }
        defer { try? files.removeItem(at: root) }
        var rollbackHandled = false
        do {
            // The app must quit normally (and save its preferences) before replacement.
            let deadline = Date().addingTimeInterval(30)
            while kill(plan.parentPID, 0) == 0 {
                guard Date() < deadline else { throw AppFailure("原应用仍在运行，请退出后重试更新。") }
                Thread.sleep(forTimeInterval: 0.1)
            }
            guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).allSatisfy({ $0.processIdentifier == getpid() }) else {
                throw AppFailure("另一实例正在运行，请退出后重试更新。")
            }
            try replace(destination: destination, candidate: candidate,
                        verify: { try verify($0, team: team, version: version) },
                        launch: { try run("/usr/bin/open", ["-n", $0.path], timeout: 20) },
                        failed: { rollbackHandled = true; recordFailure($0) })
        } catch {
            if !rollbackHandled {
                recordFailure(error)
                if kill(plan.parentPID, 0) != 0, (try? verify(destination, team: team)) != nil {
                    try run("/usr/bin/open", ["-n", destination.path], timeout: 20)
                }
            }
            throw error
        }
    }
    private static func recordFailure(_ error: Error) {
        UserDefaults(suiteName: bundleID)?.set("自动更新未完成。\(error.localizedDescription)", forKey: "updater.installError")
    }
    /// Stage on the destination volume, then use renames so a failed install can restore the old bundle.
    static func replace(destination: URL, candidate: URL, verify: (URL) throws -> Void,
                        launch: (URL) throws -> Void, failed: (Error) -> Void = { _ in }) throws {
        let files = FileManager.default
        let transaction = destination.deletingLastPathComponent().appendingPathComponent(".yabaibye-update-\(UUID().uuidString)")
        try files.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let staged = transaction.appendingPathComponent("new.app"), backup = transaction.appendingPathComponent("previous.app")
        var movedOld = false, movedNew = false, completed = false
        defer { if completed || !movedOld { try? files.removeItem(at: transaction) } }
        do {
            try files.copyItem(at: candidate, to: staged)
            try verify(staged)
            try files.moveItem(at: destination, to: backup); movedOld = true
            try files.moveItem(at: staged, to: destination); movedNew = true
            try launch(destination)
            completed = true
        } catch {
            if movedNew { try files.removeItem(at: destination) }
            if movedOld { try files.moveItem(at: backup, to: destination); movedOld = false }
            failed(error)
            try? launch(destination)
            throw error
        }
    }
    /// Runs blocking work off the main actor and forwards cancellation, which a bare detached task ignores.
    static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached { try work() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    /// Wait for the exit so a killed tool cannot write into a directory that is being removed.
    private static func stop(_ process: Process) {
        process.terminate()
        for attempt in 0..<40 where process.isRunning {
            if attempt == 4 { kill(process.processIdentifier, SIGKILL) }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Task.isCancelled { stop(process); throw CancellationError() }
            if Date() >= deadline {
                stop(process)
                throw AppFailure("更新校验或安装步骤超时，请重试。")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard process.terminationStatus == 0 else { throw AppFailure("更新校验或安装失败（\(URL(fileURLWithPath: executable).lastPathComponent)）。") }
    }
}
