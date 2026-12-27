import XCTest
@testable import Backenly

final class UtilsTests: XCTestCase {
    func testBuildWhereClauseMergesAndValidates() throws {
        let whereMap = try buildWhereClause([
            QueryFilter(column: "age", op: "gte", value: .int(18)),
            QueryFilter(column: "age", op: "lt", value: .int(65)),
            QueryFilter(column: "name", op: "ilike", value: .string("ada")),
            QueryFilter(column: "role", op: "in", value: .array([.string("admin"), .string("staff")])),
            QueryFilter(column: "deletedAt", op: "isNull", value: .null),
        ])

        XCTAssertEqual(whereMap, [
            "age": ["gte": 18, "lt": 65],
            "name": ["contains": "ada", "mode": "insensitive"],
            "role": ["in": ["admin", "staff"]],
            "deletedAt": .null,
        ])

        XCTAssertThrowsError(try buildWhereClause([
            QueryFilter(column: "x", op: "eq", value: 1),
            QueryFilter(column: "x", op: "gt", value: 0),
        ]))
        XCTAssertThrowsError(try buildWhereClause([
            QueryFilter(column: "x", op: "gt", value: 1),
            QueryFilter(column: "x", op: "gt", value: 2),
        ]))
        XCTAssertThrowsError(try buildWhereClause([
            QueryFilter(column: "x", op: "eq", value: .double(.nan)),
        ]))
    }

    func testSSEParserAndRealtimeFilter() {
        var parser = SSEEventParser()
        XCTAssertNil(parser.feedLine(": keepalive"))
        XCTAssertNil(parser.feedLine(#"data: {"type":"connected","projectId":"p1","channel":"c1"}"#))
        let evt = parser.feedLine("")
        XCTAssertEqual(evt, .connected(ConnectedEvent(projectId: "p1", channel: "c1", timestamp: nil)))

        XCTAssertEqual(
            computeRealtimeFilter(dbTables: ["messages"], hasPresenceSubs: false, hasBroadcastSubs: false),
            "messages"
        )
        XCTAssertNil(
            computeRealtimeFilter(dbTables: ["messages"], hasPresenceSubs: true, hasBroadcastSubs: false)
        )
        XCTAssertNil(
            computeRealtimeFilter(dbTables: ["*"], hasPresenceSubs: false, hasBroadcastSubs: false)
        )
    }

    func testMultipartFormDataEncoding() {
        let (body, contentType) = encodeMultipartFormData(
            fields: ["bucket": "default", "path": "notes/hi.txt"],
            fileField: "file",
            filename: "notes/hi.txt",
            fileData: Data("hello".utf8),
            contentType: "text/plain"
        )
        XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="))
        let text = String(data: body, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains(#"name="bucket""#))
        XCTAssertTrue(text.contains(#"filename="hi.txt""#))
        XCTAssertTrue(text.contains("hello"))
    }
}
