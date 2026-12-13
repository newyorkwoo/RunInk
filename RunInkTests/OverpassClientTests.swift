import XCTest
import CoreLocation
@testable import RunInk

/// 用假的伺服器回應測試重試、換伺服器、錯誤頁處理（不需要網路）。
final class OverpassClientTests: XCTestCase {
    private let primary = URL(string: "https://primary.test/api/interpreter")!
    private let backup = URL(string: "https://backup.test/api/interpreter")!
    private let box = OverpassClient.BoundingBox(south: 23.85, west: 121.49, north: 23.87, east: 121.51)

    /// 一條 200 m 的路（兩段）
    private let validJSON = """
    {"elements":[
      {"type":"way","id":1,"nodes":[1,2,3],"tags":{"highway":"residential"}},
      {"type":"node","id":1,"lat":23.86,"lon":121.50},
      {"type":"node","id":2,"lat":23.86,"lon":121.501},
      {"type":"node","id":3,"lat":23.86,"lon":121.502}
    ]}
    """

    private let htmlErrorPage = """
    <?xml version="1.0" encoding="UTF-8"?>
    <html><body><p><strong>Error</strong>: runtime error: open64: 2 No such file or directory</p></body></html>
    """

    private enum Reply {
        case status(Int, String)
        case failure(URLError.Code)
    }

    /// 依序回傳預先寫好的回應，並記下每次請求送到哪台伺服器。
    private final class FakeServer: @unchecked Sendable {
        var replies: [Reply]
        var requested: [URL] = []
        init(_ replies: [Reply]) { self.replies = replies }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            requested.append(request.url!)
            guard !replies.isEmpty else { throw URLError(.badServerResponse) }
            switch replies.removeFirst() {
            case .status(let code, let body):
                let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), response)
            case .failure(let code):
                throw URLError(code)
            }
        }
    }

    private func client(_ server: FakeServer) -> OverpassClient {
        var c = OverpassClient()
        c.endpoints = [primary, backup]
        c.retryDelays = [0]
        c.send = { try await server.send($0) }
        return c
    }

    func testSuccessNeedsOneRequest() async throws {
        let server = FakeServer([.status(200, validJSON)])
        let graph = try await client(server).fetchRoads(in: box)
        XCTAssertEqual(graph.nodeCount, 3)
        XCTAssertEqual(server.requested, [primary])
    }

    func testRetriesSameServerAfterBusyError() async throws {
        let server = FakeServer([.status(502, "Bad Gateway"), .status(200, validJSON)])
        let graph = try await client(server).fetchRoads(in: box)
        XCTAssertEqual(graph.nodeCount, 3)
        XCTAssertEqual(server.requested, [primary, primary])
    }

    func testFallsBackToSecondServer() async throws {
        let server = FakeServer([.status(503, ""), .status(429, ""), .status(200, validJSON)])
        let graph = try await client(server).fetchRoads(in: box)
        XCTAssertEqual(graph.nodeCount, 3)
        XCTAssertEqual(server.requested, [primary, primary, backup])
    }

    func testHTMLErrorPageWithStatus200IsTreatedAsBusy() async throws {
        // 壞掉的公用伺服器會用 HTTP 200 回 HTML 錯誤頁
        let server = FakeServer([.status(200, htmlErrorPage), .status(200, htmlErrorPage), .status(200, validJSON)])
        let graph = try await client(server).fetchRoads(in: box)
        XCTAssertEqual(graph.nodeCount, 3)
        XCTAssertEqual(server.requested.last, backup)
    }

    func testPartialResultWithRuntimeErrorIsRetried() async throws {
        let partial = #"{"elements":[],"remark":"runtime error: Query timed out in \"query\" at line 2 after 61 seconds."}"#
        let server = FakeServer([.status(200, partial), .status(200, validJSON)])
        let graph = try await client(server).fetchRoads(in: box)
        XCTAssertEqual(graph.nodeCount, 3)
        XCTAssertEqual(server.requested, [primary, primary])
    }

    func testTimeoutSwitchesServerWithoutRetry() async throws {
        let server = FakeServer([.failure(.timedOut), .status(200, validJSON)])
        let graph = try await client(server).fetchRoads(in: box)
        XCTAssertEqual(graph.nodeCount, 3)
        XCTAssertEqual(server.requested, [primary, backup])
    }

    func testAllServersBusyShowsBusyMessage() async {
        let server = FakeServer([.status(502, ""), .status(502, ""), .status(504, ""), .status(504, "")])
        do {
            _ = try await client(server).fetchRoads(in: box)
            XCTFail("應該失敗")
        } catch {
            XCTAssertEqual(error.localizedDescription, "地圖資料伺服器忙碌中，請稍後再試。")
            XCTAssertEqual(server.requested, [primary, primary, backup, backup])
        }
    }

    func testAllServersTimingOutShowsSlowMessage() async {
        let server = FakeServer([.failure(.timedOut), .failure(.timedOut)])
        do {
            _ = try await client(server).fetchRoads(in: box)
            XCTFail("應該失敗")
        } catch {
            XCTAssertEqual(error as? OverpassClient.ClientError, .timedOut)
            XCTAssertEqual(server.requested, [primary, backup])
        }
    }

    func testBadRequestIsNotRetried() async {
        // 查詢本身有問題時，重試或換伺服器都沒用
        let server = FakeServer([.status(400, "")])
        do {
            _ = try await client(server).fetchRoads(in: box)
            XCTFail("應該失敗")
        } catch {
            XCTAssertEqual(error as? OverpassClient.ClientError, .http(400))
            XCTAssertEqual(server.requested, [primary])
        }
    }

    func testOfflineIsNotRetried() async {
        let server = FakeServer([.failure(.notConnectedToInternet)])
        do {
            _ = try await client(server).fetchRoads(in: box)
            XCTFail("應該失敗")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
            XCTAssertEqual(server.requested, [primary])
        }
    }
}
