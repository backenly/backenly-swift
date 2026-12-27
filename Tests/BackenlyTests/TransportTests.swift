import XCTest
@testable import Backenly

private final class TransportTestBox: @unchecked Sendable {
    private let lock = NSLock()
    var bootstrapCount = 0
    var refreshCount = 0
    var seenHeaders: [[String: String]] = []

    func recordBootstrap() {
        lock.lock()
        bootstrapCount += 1
        lock.unlock()
    }

    func recordRefresh() {
        lock.lock()
        refreshCount += 1
        lock.unlock()
    }

    func recordHeaders(_ headers: [String: String]) {
        lock.lock()
        seenHeaders.append(headers)
        lock.unlock()
    }
}

final class TransportTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.setHandler(nil)
        super.tearDown()
    }

    func testSingleFlightBootstrapAndTwoHeaderScheme() async throws {
        let box = TransportTestBox()

        MockURLProtocol.setHandler { req, _ in
            let url = req.url!
            if url.path == "/api/v1/proj_1/bootstrap" {
                box.recordBootstrap()
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"data":{"anonKey":"anon_key_1"}}"#.utf8))
            }
            box.recordHeaders(req.allHTTPHeaderFields ?? [:])
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"data":{"data":[]}}"#.utf8))
        }

        let transport = BackenlyTransport(
            projectId: "proj_1",
            apiURL: "https://backenly.test",
            tokenStorage: MemoryTokenStorage("user_jwt_1"),
            urlSession: MockURLProtocol.makeSession()
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    _ = try await transport.requestJSON(
                        "/api/v1/proj_1/database/query",
                        method: "POST",
                        jsonBody: ["table": "posts"]
                    )
                }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(box.bootstrapCount, 1)
        XCTAssertEqual(box.seenHeaders.count, 4)
        for hdrs in box.seenHeaders {
            XCTAssertEqual(hdrs["x-api-key"], "anon_key_1")
            XCTAssertEqual(hdrs["X-User-Token"], "user_jwt_1")
            XCTAssertNil(hdrs["Authorization"])
        }
    }

    func testRefreshOnExpiredTokenAndClearOnInvalidToken() async throws {
        let box = TransportTestBox()

        MockURLProtocol.setHandler { req, _ in
            let url = req.url!
            if url.path == "/api/v1/proj_1/auth/refresh-token" {
                box.recordRefresh()
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"data":{"token":"fresh_jwt"}}"#.utf8))
            }

            let tok = req.value(forHTTPHeaderField: "X-User-Token")
            if tok == "expired_jwt" {
                let resp = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"error":{"code":"USER_TOKEN_EXPIRED","message":"expired"}}"#.utf8))
            }
            if tok == "invalid_jwt" {
                let resp = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"error":{"code":"INVALID_USER_TOKEN","message":"bad"}}"#.utf8))
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = tok.map { #"{"token":"\#($0)"}"# } ?? #"{"token":null}"#
            return (resp, Data(payload.utf8))
        }

        let transport = BackenlyTransport(
            projectId: "proj_1",
            apiURL: "https://backenly.test",
            apiKey: "proj_key",
            urlSession: MockURLProtocol.makeSession()
        )

        await transport.setUserToken("expired_jwt")
        let res1 = try await transport.requestJSON("/api/v1/proj_1/database/query", method: "POST", jsonBody: [:])
        XCTAssertEqual(box.refreshCount, 1)
        let curTok1 = await transport.currentUserToken()
        XCTAssertEqual(curTok1, "fresh_jwt")
        XCTAssertEqual(res1?["token"]?.stringValue, "fresh_jwt")

        await transport.setUserToken("invalid_jwt")
        let res2 = try await transport.requestJSON("/api/v1/proj_1/database/query", method: "POST", jsonBody: [:])
        let curTok2 = await transport.currentUserToken()
        XCTAssertNil(curTok2)
        XCTAssertEqual(res2?["token"], JSONValue.null)
    }
}
