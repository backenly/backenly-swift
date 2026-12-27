import XCTest
@testable import Backenly

private struct PostModel: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let published: Bool?
}

private struct NewPost: Codable, Sendable {
    let title: String
    let published: Bool
}

private final class DBTestBox: @unchecked Sendable {
    private let lock = NSLock()
    var lastBody: JSONValue?

    func record(_ body: JSONValue?) {
        lock.lock()
        lastBody = body
        lock.unlock()
    }
}

final class DatabaseTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.setHandler(nil)
        super.tearDown()
    }

    func testTableClientCRUDTypedCodableAndListAll() async throws {
        let box = DBTestBox()

        MockURLProtocol.setHandler { req, rawBody in
            let url = req.url!
            let parsed = rawBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
            box.record(parsed)

            if url.path == "/api/v1/p1/database/query" {
                if parsed?["cursorColumn"]?.stringValue == "id" {
                    if parsed?["cursor"] == nil {
                        let json = #"{"data":{"data":[{"id":"1","title":"A"},{"id":"2","title":"B"}],"count":3},"meta":{"total":3,"hasMore":true,"limit":2,"page":1,"nextCursor":"c_1"}}"#
                        return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
                    } else {
                        let json = #"{"data":{"data":[{"id":"3","title":"C"}],"count":3},"meta":{"total":3,"hasMore":false,"limit":2,"page":2,"nextCursor":null}}"#
                        return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
                    }
                }
                let json = #"{"data":{"data":[{"id":"n1","title":"Hello","published":true}],"count":1}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/database/insert" {
                let json = #"{"data":{"data":{"id":"n2","title":"Typed","published":true}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/database/update" {
                let json = #"{"data":{"data":{"id":"n2","title":"Updated"},"updated":1}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/database/delete" {
                let json = #"{"data":{"success":true,"deleted":1}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let transport = BackenlyTransport(
            projectId: "p1",
            apiURL: "https://backenly.test",
            apiKey: "k1",
            urlSession: MockURLProtocol.makeSession()
        )
        let posts = TableClient(transport: transport, tableName: "posts")

        let typedRows = try await posts.list(as: PostModel.self, where: ["published": true], include: .relations(["author"]))
        XCTAssertEqual(typedRows, [PostModel(id: "n1", title: "Hello", published: true)])
        XCTAssertEqual(box.lastBody?["include"], ["author": true])

        let created = try await posts.create(NewPost(title: "Typed", published: true), returning: PostModel.self)
        XCTAssertEqual(created.id, "n2")

        let fetched = try await posts.get("n1", as: PostModel.self, include: .relation("comments"))
        XCTAssertEqual(fetched?.title, "Hello")

        let updated = try await posts.update("n2", data: ["title": "Updated"])
        XCTAssertEqual(updated["title"]?.stringValue, "Updated")

        let deleted = try await posts.delete("n2")
        XCTAssertEqual(deleted["success"]?.boolValue, true)
        let cnt = try await posts.count()
        XCTAssertEqual(cnt, 1)

        let all = try await posts.listAll()
        XCTAssertEqual(all.compactMap { $0["id"]?.stringValue }, ["1", "2", "3"])

        do {
            _ = try await posts.listAll(max: 2)
            XCTFail("Expected RESULT_TOO_LARGE")
        } catch let err as BackenlyError {
            XCTAssertEqual(err.code, "RESULT_TOO_LARGE")
        }

        let qRes = try await posts.query()
            .select("id, title")
            .gte("age", 18)
            .lt("age", 65)
            .inValues("role", ["admin", "staff"])
            .order("createdAt", ascending: false)
            .limit(10)
            .execute()
        XCTAssertEqual(qRes["count"]?.intValue, 1)
        XCTAssertEqual(box.lastBody?["where"], [
            "age": ["gte": 18, "lt": 65],
            "role": ["in": ["admin", "staff"]],
        ])
    }
}
