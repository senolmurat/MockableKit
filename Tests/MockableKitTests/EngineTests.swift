import XCTest
@testable import MockableKit

/// Answers every request to the LLM hosts from a queue instead of the network.
private final class StubProtocol: URLProtocol {
    static var replies: [(status: Int, body: String)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard !Self.replies.isEmpty else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let reply = Self.replies.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: ["Retry-After": "0"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class EngineTests: XCTestCase {

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let product = #"{"content":[{"type":"text","text":"{\"id\":\"7\"}"}],"stop_reason":"end_turn"}"#

    override func setUp() { URLProtocol.registerClass(StubProtocol.self) }
    override func tearDown() {
        URLProtocol.unregisterClass(StubProtocol.self)
        StubProtocol.replies = []
        try? FileManager.default.removeItem(at: folder)
    }

    func testRecordingIsReusedWithoutKeyOrNetwork() async throws {
        StubProtocol.replies = [(529, "busy"), (200, product)]   // also covers the retry
        let recorder = MockableConfiguration(provider: .claude, apiKey: "k", recordingsDirectory: folder)
        let recorded = try await Product.mock(configuration: recorder)
        XCTAssertEqual(recorded.id, "7")
        XCTAssertTrue(StubProtocol.replies.isEmpty)

        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(files[0].hasPrefix("Product_1_"), files[0])

        // Another provider, no key, nothing left to answer a request.
        let replayed = try await Product.mock(configuration: MockableConfiguration(recordingsDirectory: folder))
        XCTAssertEqual(replayed.id, "7")
    }

    func testUnwritableRecordingFolderIsReported() async throws {
        try Data().write(to: folder)   // a file where the folder should be
        StubProtocol.replies = [(200, product)]
        let configuration = MockableConfiguration(provider: .claude, apiKey: "k", recordingsDirectory: folder)
        do {
            _ = try await Product.mock(configuration: configuration)
            XCTFail("Should throw")
        } catch {}
    }

    func testCompletionReceivesTheError() {
        let done = expectation(description: "completion")
        Product.mock(configuration: MockableConfiguration(), cacheEnabled: false) { result in
            XCTAssertTrue(Thread.isMainThread)
            guard case .failure(MockableError.missingAPIKey) = result else { return XCTFail("\(result)") }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testRetryDelay() {
        XCTAssertEqual(MockEngine.retryDelay(status: 429, retryAfter: nil, attempt: 1), 2)
        XCTAssertEqual(MockEngine.retryDelay(status: 503, retryAfter: "3", attempt: 0), 3)
        XCTAssertNil(MockEngine.retryDelay(status: 429, retryAfter: "60", attempt: 0), "too long to wait")
        XCTAssertNil(MockEngine.retryDelay(status: 401, retryAfter: nil, attempt: 0))
    }
}
