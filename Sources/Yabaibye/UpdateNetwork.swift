import Foundation

/// Bounds both metadata and payload transfers, including every redirect hop.
/// Each instance performs one transfer.
final class UpdateNetwork: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let protocolClasses: [AnyClass]?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var outcome: Result<Void, Error>?
    private var output: FileHandle?
    private var limit = 0
    private var count = 0
    private var expected: Int?
    private var percent = -1
    private var progress: (@Sendable (_ received: Int, _ expected: Int) -> Void)?
    /// Why this class cancelled the transfer. URLSession itself only reports "cancelled".
    private var rejection: AppFailure?
    init(protocolClasses: [AnyClass]? = nil) { self.protocolClasses = protocolClasses }
    static func allows(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port == nil &&
        ["api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host ?? "")
    }
    func fetch(_ url: URL, to destination: URL, limit: Int,
               progress: (@Sendable (_ received: Int, _ expected: Int) -> Void)? = nil) async throws {
        guard Self.allows(url) else { throw AppFailure("更新下载地址不受信任。") }
        precondition(output == nil && outcome == nil, "UpdateNetwork performs one transfer per instance")
        self.limit = limit; self.progress = progress
        _ = FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
        output = try FileHandle(forWritingTo: destination)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 600
        configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel(); try? output?.close(); output = nil }
        var request = URLRequest(url: url); request.setValue("Yabaibye-Updater", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Creating a task on an invalidated session raises, so create it before cancellation can run.
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                let finished = outcome
                if finished == nil { self.continuation = continuation }
                lock.unlock()
                if let finished { continuation.resume(with: finished) } else { task.resume() }
            }
        }, onCancel: { session.invalidateAndCancel() })
    }
    /// The first outcome wins, including one that arrives before the caller starts waiting.
    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let waiting = continuation; continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
    private static func failure(for response: HTTPURLResponse) -> AppFailure {
        // GitHub also answers 403 for its primary and secondary (Retry-After) limits.
        let throttled = response.statusCode == 403 && (response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
                                                       response.value(forHTTPHeaderField: "Retry-After") != nil)
        if response.statusCode == 429 || throttled {
            return AppFailure("GitHub 对当前网络的访问次数已达上限，请稍后重试。")
        }
        return AppFailure("更新服务器返回错误（HTTP \(response.statusCode)），请稍后重试。")
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url.map(Self.allows) == true else {
            rejection = AppFailure("更新下载被重定向到不受信任的地址。")
            completionHandler(nil); return
        }
        completionHandler(request)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard rejection == nil, let response = response as? HTTPURLResponse, response.url.map(Self.allows) == true else {
            rejection = rejection ?? AppFailure("更新服务器的响应不受信任。")
            completionHandler(.cancel); return
        }
        guard response.statusCode == 200 else {
            rejection = Self.failure(for: response)
            completionHandler(.cancel); return
        }
        guard response.expectedContentLength <= Int64(limit) else {
            rejection = AppFailure("更新文件超过允许的大小。")
            completionHandler(.cancel); return
        }
        if response.expectedContentLength > 0 { expected = Int(response.expectedContentLength) }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard rejection == nil else { return }
        count += data.count
        guard count <= limit else {
            rejection = AppFailure("更新文件超过允许的大小。")
            dataTask.cancel(); return
        }
        do { try output?.write(contentsOf: data) }
        catch {
            rejection = AppFailure("无法写入更新文件：\(error.localizedDescription)")
            dataTask.cancel(); return
        }
        guard let progress, let expected else { return }
        let current = min(100, count * 100 / expected)
        if current != percent { percent = current; progress(count, expected) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let rejection { finish(.failure(rejection)) }
        else if (error as? URLError)?.code == .cancelled { finish(.failure(CancellationError())) }
        else if let error { finish(.failure(error)) }
        else { finish(.success(())) }
    }
    /// Last callback of a session. Covers a cancelled transfer that never started.
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        finish(.failure(error ?? CancellationError()))
    }
}
