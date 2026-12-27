import XCTest
@testable import Backenly

final class ClientTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.setHandler(nil)
        super.tearDown()
    }

    func testDynamicMemberTableFromRPCAndBroadcast() async throws {
        let lock = NSLock()
        nonisolated(unsafe) var seenPaths: [String] = []

        MockURLProtocol.setHandler { req, _ in
            let url = req.url!
            lock.lock()
            seenPaths.append("\(req.httpMethod ?? "GET") \(url.path)\(url.query.map { "?\($0)" } ?? "")")
            lock.unlock()

            if url.path == "/api/v1/p1/database/query" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":{"data":[{"id":"r1","title":"Swift"}],"count":1}}"#.utf8))
            }
            if url.path == "/api/v1/p1/rpc/reserve_slot" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"reserved":true}"#.utf8))
            }
            if url.path == "/api/v1/p1/rpc/open_slots" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"[{"id":"s1"}]"#.utf8))
            }
            if url.path == "/api/v1/p1/rpc/fail_fn" {
                return (HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data(#"{"message":"taken","code":"P0001","hint":"pick another"}"#.utf8))
            }
            if url.path == "/api/v1/p1/broadcast" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"ok":true}"#.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = createClient(
            projectId: "p1",
            apiKey: "k1",
            apiURL: "https://backenly.test",
            tokenStorage: MemoryTokenStorage(),
            urlSession: MockURLProtocol.makeSession(),
            observeAppLifecycle: false
        )

        // @dynamicMemberLookup
        let rows = try await client.posts.list()
        XCTAssertEqual(rows.first?["title"]?.stringValue, "Swift")

        // Fluent query builder
        let qb = try await client.from("posts").select("id").eq("published", true).execute()
        XCTAssertEqual(qb["count"]?.intValue, 1)

        // RPC POST & GET + PostgreSQL error
        let postRPC = try await client.rpc("reserve_slot", args: ["p_slot_id": "s1"])
        XCTAssertEqual(postRPC?["reserved"]?.boolValue, true)

        let getRPC = try await client.rpc("open_slots", args: ["day": "2026-12-28"], get: true)
        XCTAssertEqual(getRPC?.arrayValue?.first?["id"]?.stringValue, "s1")

        do {
            _ = try await client.rpc("fail_fn")
            XCTFail("Expected P0001")
        } catch let err as BackenlyError {
            XCTAssertEqual(err.code, "P0001")
            XCTAssertEqual(err.hint, "pick another")
        }

        try await client.broadcast("typing", payload: ["userId": "u1"])
        XCTAssertTrue(seenPaths.contains("POST /api/v1/p1/broadcast"))

        await client.close()
    }
}
