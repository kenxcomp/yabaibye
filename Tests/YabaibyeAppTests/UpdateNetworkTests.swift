import XCTest
@testable import Yabaibye

private final class StubProtocol: URLProtocol {
    struct Reply { var status = 200; var headers: [String: String] = [:]; var chunks: [Data] = []; var redirect: URL?; var hangs = false }
    static var reply = Reply()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let reply = Self.reply
        guard !reply.hangs, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers) else { return }
        if let target = reply.redirect {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        reply.chunks.forEach { client?.urlProtocol(self, didLoad: $0) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[Int]] = []
    func add(_ received: Int, _ expected: Int) { lock.withLock { values.append([received, expected]) } }
    var all: [[Int]] { lock.withLock { values } }
}

final class UpdateNetworkTests: XCTestCase {
    private let source = URL(string: "https://github.com/kenxcomp/yabaibye/test")!
    private func file() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func failure(_ reply: StubProtocol.Reply, limit: Int = 100) async -> String {
        StubProtocol.reply = reply
        do {
            try await UpdateNetwork(protocolClasses: [StubProtocol.self]).fetch(source, to: file(), limit: limit)
            XCTFail("Transfer should fail"); return ""
        } catch {
            XCTAssertTrue(error is AppFailure, "Unexplained failure: \(error)")
            return error.localizedDescription
        }
    }

    func testDownloadReportsProgressAndWritesFile() async throws {
        StubProtocol.reply = .init(headers: ["Content-Length": "4"], chunks: [Data("ab".utf8), Data("cd".utf8)])
        let destination = file(), log = ProgressLog()
        try await UpdateNetwork(protocolClasses: [StubProtocol.self]).fetch(source, to: destination, limit: 4) { log.add($0, $1) }
        XCTAssertEqual(try Data(contentsOf: destination), Data("abcd".utf8))
        XCTAssertEqual(log.all.last, [4, 4])
    }

    func testRejectionsExplainTheirCause() async {
        let missing = await failure(.init(status: 404, headers: ["X-RateLimit-Remaining": "0"]))
        XCTAssertTrue(missing.contains("404"), missing)
        let limited = await failure(.init(status: 403, headers: ["X-RateLimit-Remaining": "0"]))
        XCTAssertTrue(limited.contains("上限"), limited)
        let throttled = await failure(.init(status: 403, headers: ["Retry-After": "60", "X-RateLimit-Remaining": "9"]))
        XCTAssertTrue(throttled.contains("上限"), throttled)
        let forbidden = await failure(.init(status: 403))
        XCTAssertTrue(forbidden.contains("403"), forbidden)
        let declared = await failure(.init(headers: ["Content-Length": "5"], chunks: [Data("abcde".utf8)]), limit: 4)
        XCTAssertTrue(declared.contains("大小"), declared)
        let undeclared = await failure(.init(chunks: [Data("abcde".utf8)]), limit: 4)
        XCTAssertTrue(undeclared.contains("大小"), undeclared)
        let redirected = await failure(.init(status: 302, redirect: URL(string: "https://example.com/update.zip")!))
        XCTAssertTrue(redirected.contains("重定向"), redirected)
    }

    func testCancellationNeverHangs() async {
        StubProtocol.reply = .init(hangs: true)
        for delay: UInt64 in [0, 0, 0, 1_000, 100_000, 20_000_000] {
            let destination = file(), source = source
            let task = Task { try await UpdateNetwork(protocolClasses: [StubProtocol.self]).fetch(source, to: destination, limit: 4) }
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            task.cancel()
            do { try await task.value; XCTFail("Cancelled transfer should stop") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        }
    }
}
