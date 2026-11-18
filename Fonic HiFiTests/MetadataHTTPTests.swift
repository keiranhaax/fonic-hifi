@testable import Fonic_HiFi
import Foundation
import Synchronization
import XCTest

final class MetadataHTTPTests: XCTestCase {
    func testBodyArrivingInChunksIsReturnedWhole() async throws {
        let chunks = (0 ..< 5).map { Data(repeating: UInt8($0), count: 1_000) }
        let request = StubURLProtocol.register(status: 200, chunks: chunks)

        let data = try await MetadataHTTP.data(for: request, limit: 8_000, throttleStatuses: [429], session: stubSession())

        XCTAssertEqual(data, chunks.reduce(Data(), +))
    }

    func testBodyWithoutLengthStopsOnceItPassesTheLimit() async throws {
        let chunks = (0 ..< 6).map { _ in Data(repeating: 1, count: 1_000) }
        let request = StubURLProtocol.register(status: 200, chunks: chunks)

        do {
            _ = try await MetadataHTTP.data(for: request, limit: 2_500, throttleStatuses: [429], session: stubSession())
            XCTFail("An oversized body must be rejected")
        } catch AudioDBClient.Failure.responseTooLarge {
            // Expected.
        }
    }

    func testDeclaredLengthOverTheLimitIsRejectedBeforeTheBody() async throws {
        let request = StubURLProtocol.register(
            status: 200,
            headers: ["Content-Length": "5000"],
            chunks: [Data(repeating: 1, count: 5_000)]
        )

        do {
            _ = try await MetadataHTTP.data(for: request, limit: 1_000, throttleStatuses: [429], session: stubSession())
            XCTFail("A declared oversized body must be rejected")
        } catch AudioDBClient.Failure.responseTooLarge {
            // Expected.
        }
    }

    func testThrottleAndErrorStatusesKeepTheirMeaning() async throws {
        let throttled = StubURLProtocol.register(status: 503, headers: ["Retry-After": "120"], chunks: [Data("busy".utf8)])
        do {
            _ = try await MetadataHTTP.data(for: throttled, limit: 1_000, throttleStatuses: [429, 503], session: stubSession())
            XCTFail("Expected a throttled response")
        } catch let AudioDBClient.Failure.throttled(delay) {
            XCTAssertEqual(delay, 120)
        }

        let missing = StubURLProtocol.register(status: 404, chunks: [Data("not found".utf8)])
        do {
            _ = try await MetadataHTTP.data(for: missing, limit: 1_000, throttleStatuses: [429], session: stubSession())
            XCTFail("Expected an HTTP failure")
        } catch let AudioDBClient.Failure.http(status) {
            XCTAssertEqual(status, 404)
        }
    }

    func testSharedSessionSkipsLowDataModeConnections() {
        XCTAssertFalse(MetadataHTTP.session.configuration.allowsConstrainedNetworkAccess)
    }

    private func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        return session
    }
}

/// Serves registered responses, delivering each body chunk separately.
private final class StubURLProtocol: URLProtocol {
    private struct Stub: Sendable {
        let status: Int
        let headers: [String: String]
        let chunks: [Data]
    }

    private static let stubs = Mutex<[String: Stub]>([:])

    static func register(status: Int, headers: [String: String] = [:], chunks: [Data]) -> URLRequest {
        let path = "/" + UUID().uuidString
        stubs.withLock { $0[path] = Stub(status: status, headers: headers, chunks: chunks) }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "metadata.test"
        components.path = path
        return URLRequest(url: components.url ?? URL(fileURLWithPath: path))
    }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "metadata.test"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let stub = Self.stubs.withLock({ $0[url.path] }),
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
