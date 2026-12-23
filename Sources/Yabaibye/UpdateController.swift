import AppKit
import OSLog
import YabaibyeCore

@MainActor final class UpdateController: NSObject {
    private let logger = Logger(subsystem: "com.kenxcomp.yabaibye", category: "updater")
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var progress: NSPanel?
    private var progressLabel: NSTextField?
    private var progressBar: NSProgressIndicator?
    private var isDownloading = false
    private var startup: Task<Void, Never>?
    private var prepared: (root: URL, version: UpdateVersion)?
    var canCancelDownload: Bool { background && isBusy }
    func cancelDownload() { if canCancelDownload { cancelByUser() } }
    /// Quitting also cancels the task but must stay due, so only an explicit choice waits for the next daily check.
    private func cancelByUser() { checked(); task?.cancel() }
    private var background = false
    var menuTitle: String {
        if let version = prepared?.version { return "立即更新到 \(version.version) 并重启" }
        return "检查更新…"
    }
    private var handedOff = false
    var canInstall: () -> Bool = { true }
    var changed: (() -> Void)?
    private(set) var isBusy = false
    private(set) var lastResult = UserDefaults.standard.string(forKey: "updater.lastResult") ?? "尚未检查更新"
    private func record(_ message: String) {
        lastResult = message; UserDefaults.standard.set(message, forKey: "updater.lastResult"); changed?()
    }
    var automaticallyChecks: Bool {
        get { UserDefaults.standard.object(forKey: "updater.automatic") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "updater.automatic")
            if !newValue, background { task?.cancel() }
            if newValue { checkIfDue() }
            changed?()
        }
    }
    func start() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        startup = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            self?.checkIfDue()
        }
        let defaults = UserDefaults.standard
        let expected = defaults.string(forKey: "updater.expected")
        defaults.removeObject(forKey: "updater.expected")
        if let message = defaults.string(forKey: "updater.installError") {
            defaults.removeObject(forKey: "updater.installError")
            record(message)
            Task { [weak self] in self?.showMessage("更新未完成", message) }
        } else if let expected, let version = currentVersion {
            let success = expected == "\(version.version) (\(version.build))"
            let message = success ? "已更新至 Yabaibye \(expected)" : "更新未完成，当前版本为 \(version.version)（\(version.build)）。请重新检查更新。"
            record(message)
            Task { [weak self] in self?.showMessage(success ? "更新成功" : "更新未完成", message) }
        }
    }
    private func discard(_ root: URL) {
        do { try FileManager.default.removeItem(at: root) }
        catch { logger.error("Could not remove temporary update files") }
    }
    func stop() {
        timer?.invalidate(); timer = nil
        startup?.cancel()
        if !handedOff { task?.cancel() }
        if let prepared {
            discard(prepared.root)
            self.prepared = nil
            // The temporary package belongs to this process. Recheck on the next launch.
            UserDefaults.standard.removeObject(forKey: "updater.lastCheck")
            record("发现新版本 \(prepared.version.version)")
        }
        progress?.orderOut(nil)
    }
    private func checkIfDue() {
        let last = UserDefaults.standard.double(forKey: "updater.lastCheck")
        guard automaticallyChecks, Date().timeIntervalSince1970 - last >= 24 * 3600 else { return }
        check(manual: false)
    }
    func check(manual: Bool = true) {
        guard !isBusy else { return }
        background = !manual
        isBusy = true; changed?()
        task = Task { [weak self] in
            guard let self else { return }
            var workingDirectory: URL?
            defer {
                self.progress?.orderOut(nil); self.progress = nil; self.progressLabel = nil; self.progressBar = nil
                if !self.handedOff, let root = workingDirectory { self.discard(root) }
                self.background = false; self.isBusy = false; self.changed?()
            }
            do {
                if manual, let ready = self.prepared {
                    guard self.canInstall() else { throw AppFailure("请先结束窗口练习或自检，再安装更新。") }
                    self.prepared = nil
                    workingDirectory = ready.root
                    try await self.install(ready.root, version: ready.version)
                    return
                }
                let root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
                    .appendingPathComponent("yabaibye-update-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                workingDirectory = root
                if manual { self.showProgress("正在检查新版本…") }
                let release: UpdateRelease = try await self.readJSON(
                    URL(string: "https://api.github.com/repos/kenxcomp/yabaibye/releases/latest")!, root: root)
                guard let metadataURL = release.asset("release.json"), let sumsURL = release.asset("SHA256SUMS") else {
                    throw AppFailure("最新发布缺少可信的更新信息，请稍后重试。")
                }
                let manifest: UpdateManifest = try await self.readJSON(metadataURL, root: root)
                try Task.checkCancellation()
                guard let current = self.currentVersion else { throw AppFailure("当前版本信息不可用，请安装正式应用包。") }
                guard let latest = UpdateVersion(version: manifest.version, build: manifest.build) else {
                    throw AppFailure("更新版本信息无效。")
                }
                if self.prepared?.version != latest { self.clearPrepared() }
                guard latest > current else {
                    self.checked()
                    self.record("已是最新版本（\(current.version)）")
                    if manual { self.showMessage("已是最新版本", "当前版本 \(current.version)（\(current.build)）。") }; return
                }
                #if arch(arm64)
                let architecture = "arm64"
                #else
                let architecture = "x86_64"
                #endif
                guard let update = manifest.archive(release: release, current: current, architecture: architecture,
                                                   os: ProcessInfo.processInfo.operatingSystemVersion) else {
                    self.clearPrepared()
                    self.checked()
                    self.record("有新版本，暂不支持自动安装")
                    if manual { self.showMessage("有新版本，暂不支持自动安装", "此发布未满足签名、公证、架构或系统版本要求。请在 GitHub Releases 查看详情。") }
                    return
                }
                if self.prepared != nil { self.checked(); return }
                self.record("发现新版本 \(update.version.version)")
                self.progressLabel?.stringValue = "正在检查安装条件…"
                // Only release builds signed by the same Developer ID may replace this app.
                let installed = Bundle.main.bundleURL
                guard Bundle.main.object(forInfoDictionaryKey: "YBReleaseBuild") as? Bool == true else {
                    throw AppFailure("当前运行的是开发构建。请先从 GitHub Releases 手动安装已公证的正式版。")
                }
                let team = try await UpdateInstaller.offMain { try UpdateInstaller.currentTeam() }
                try Task.checkCancellation()
                guard UpdateInstaller.validDestination(installed) else {
                    throw AppFailure("发现新版本 \(update.version.version)，请先将应用安装到 Applications 后使用自动更新。")
                }
                try await UpdateInstaller.offMain { try UpdateInstaller.verifyInstalled(installed, team: team) }
                try Task.checkCancellation()
                let decision = try await UpdateOffer.decide(automatic: self.automaticallyChecks, manual: manual) {
                    try await self.download(update, sumsURL: sumsURL, root: root, installed: installed, team: team, manual: manual)
                } confirm: { downloaded in
                    self.background = false
                    if !self.canInstall() {
                        if manual { self.showMessage("暂时无法安装", "请先结束窗口练习或自检，再安装更新。") }
                        return false
                    }
                    return self.confirm(update.version, downloaded: downloaded)
                } packageFailed: { self.checked() }
                self.checked()
                switch decision {
                case .declined: return
                case .later:
                    self.prepared = (root, update.version)
                    workingDirectory = nil
                    self.record("已下载并验证 \(update.version.version)，可直接安装")
                    return
                case .install:
                    try await self.install(root, version: update.version)
                }
            } catch is CancellationError { self.record("更新已取消") }
            catch {
                guard !Task.isCancelled else { self.record("更新已取消"); return }
                self.record("更新未完成：\(error.localizedDescription)")
                self.logger.error("Update failed: \(error.localizedDescription, privacy: .private)")
                if manual || self.progress != nil { self.showMessage("无法完成更新", error.localizedDescription) }
            }
        }
    }
    private func download(_ update: (version: UpdateVersion, name: String, url: URL),
                          sumsURL: URL, root: URL, installed: URL, team: String, manual: Bool) async throws {
        self.record("正在下载并验证 \(update.version.version)…")
        if manual { self.showProgress("正在下载并验证更新…") }
        let sumsFile = root.appendingPathComponent("SHA256SUMS")
        try await UpdateNetwork().fetch(sumsURL, to: sumsFile, limit: 64 * 1024)
        let sums = try String(contentsOf: sumsFile, encoding: .utf8)
        guard let checksum = UpdateManifest.checksum(for: update.name, in: sums) else { throw AppFailure("更新包的 SHA-256 校验信息无效。") }
        let archive = root.appendingPathComponent("update.zip")
        isDownloading = true
        defer { isDownloading = false }
        try await UpdateNetwork().fetch(update.url, to: archive, limit: 128 * 1024 * 1024) { [weak self] received, expected in
            Task { @MainActor in self?.showDownloaded(received, of: expected) }
        }
        isDownloading = false
        try Task.checkCancellation()
        progressBar?.isIndeterminate = true; progressBar?.startAnimation(nil)
        self.progressLabel?.stringValue = "正在验证签名并准备安装…"
        let plan = UpdateInstallPlan(destination: installed.path, version: update.version.version,
                                     build: update.version.build, parentPID: getpid())
        try await UpdateInstaller.offMain {
            try UpdateInstaller.prepare(archive: archive, root: root, digest: checksum, plan: plan, team: team)
        }
    }
    private func clearPrepared() {
        if let prepared { discard(prepared.root); self.prepared = nil }
    }
    private func checked() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "updater.lastCheck")
    }
    private func confirm(_ version: UpdateVersion, downloaded: Bool) -> Bool {
        progress?.orderOut(nil)
        let alert = NSAlert()
        alert.messageText = "Yabaibye \(version.version)（\(version.build)）"
        alert.informativeText = downloaded
            ? "更新包已下载并通过验证。现在安装并重新打开 Yabaibye？"
            : "确认后将下载、验证并安装更新，然后重新打开 Yabaibye。"
        alert.addButton(withTitle: downloaded ? "立即更新并重启" : "下载并更新")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
    private func install(_ root: URL, version: UpdateVersion) async throws {
        try Task.checkCancellation()
        guard canInstall() else { throw AppFailure("请先结束窗口练习或自检，再安装更新。") }
        showProgress("正在准备安装，完成后将自动重新打开…")
        try await UpdateInstaller.launchHelper(in: root, canInstall: canInstall)
        handedOff = true
        UserDefaults.standard.set("\(version.version) (\(version.build))", forKey: "updater.expected")
        // terminateLater waits in a nested AppKit loop. Leave the main queue
        // first so AppDelegate's asynchronous termination reply can execute.
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }
    private var currentVersion: UpdateVersion? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let number = Int(build) else { return nil }
        return UpdateVersion(version: version, build: number)
    }
    private func readJSON<T: Decodable>(_ url: URL, root: URL) async throws -> T {
        let file = root.appendingPathComponent(UUID().uuidString)
        try await UpdateNetwork().fetch(url, to: file, limit: 1024 * 1024)
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: file))
    }
    private func showMessage(_ title: String, _ message: String) {
        progress?.orderOut(nil)
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = message
        alert.addButton(withTitle: "好"); NSApp.activate(ignoringOtherApps: true); alert.runModal()
    }
    private func showDownloaded(_ received: Int, of expected: Int) {
        // A late callback must not replace the verification or installation status.
        guard isDownloading, task?.isCancelled != true, let progressBar else { return }
        progressBar.stopAnimation(nil); progressBar.isIndeterminate = false
        progressBar.maxValue = Double(expected); progressBar.doubleValue = Double(received)
        progressLabel?.stringValue = "正在下载更新… \(min(100, received * 100 / expected))%"
    }
    private func showProgress(_ message: String) {
        if let progress { progressLabel?.stringValue = message; progress.orderFrontRegardless(); return }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 125),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Yabaibye 更新"; panel.isReleasedWhenClosed = false
        let label = NSTextField(labelWithString: message); label.frame = NSRect(x: 22, y: 78, width: 340, height: 20)
        let indicator = NSProgressIndicator(frame: NSRect(x: 22, y: 50, width: 336, height: 18))
        indicator.style = .bar; indicator.isIndeterminate = true; indicator.startAnimation(nil)
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelUpdate(_:))); cancel.frame = NSRect(x: 280, y: 10, width: 80, height: 30)
        panel.contentView?.addSubview(label); panel.contentView?.addSubview(indicator); panel.contentView?.addSubview(cancel)
        progress = panel; progressLabel = label; progressBar = indicator; panel.center(); panel.orderFrontRegardless()
    }
    @objc private func cancelUpdate(_ sender: NSButton) {
        sender.isEnabled = false
        progressLabel?.stringValue = "正在取消…"
        cancelByUser()
    }
}

/// Automatic checks may prepare a package, but only an explicit choice can install it.
enum UpdateOffer {
    enum Decision { case declined, later, install }

    @MainActor static func decide(automatic: Bool, manual: Bool, download: () async throws -> Void,
                                  confirm: (_ downloaded: Bool) -> Bool,
                                  packageFailed: () -> Void = {}) async throws -> Decision {
        try Task.checkCancellation()
        if !automatic {
            guard manual, confirm(false) else { return .declined }
        }
        do { try await download() }
        catch {
            // A bad package fails the same way every time. Without this the hourly timer downloads it again.
            if !Task.isCancelled { packageFailed() }
            throw error
        }
        try Task.checkCancellation()
        if automatic && !confirm(true) { return .later }
        return .install
    }
}
