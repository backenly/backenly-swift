import XCTest
@testable import Backenly

final class ErrorsAndJSONValueTests: XCTestCase {
    func testPathSegmentValidationAndEncoding() throws {
        XCTAssertEqual(try pathSegment("a/b", what: "id"), "a%2Fb")
        for bad in ["", ".", ".."] {
            XCTAssertThrowsError(try pathSegment(bad, what: "id")) { error in
                XCTAssertEqual((error as? BackenlyError)?.code, "INVALID_ID")
            }
        }
    }

    func testErrorFromResponseParsesStructuredAndLegacyShapes() throws {
        let structured = errorFromResponse(
            status: 401,
            data: Data(#"{"error":{"code":"USER_TOKEN_EXPIRED","message":"expired","details":{"hint":"Sign in again"}}}"#.utf8)
        )
        XCTAssertEqual(structured.code, "USER_TOKEN_EXPIRED")
        XCTAssertEqual(structured.status, 401)
        XCTAssertEqual(structured.hint, "Sign in again")

        let legacy = errorFromResponse(status: 500, data: Data(#"{"error":"boom"}"#.utf8))
        XCTAssertEqual(legacy.message, "boom")
        XCTAssertEqual(legacy.status, 500)
    }

    func testJSONValueLiteralsAndCodableRoundTrip() throws {
        let val: JSONValue = [
            "published": true,
            "count": 42,
            "tags": ["swift", "sdk"],
        ]
        XCTAssertEqual(val["published"]?.boolValue, true)
        XCTAssertEqual(val["count"]?.intValue, 42)
        XCTAssertEqual(val["tags"]?.arrayValue?.first?.stringValue, "swift")

        let data = try JSONEncoder().encode(val)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(decoded, val)

        XCTAssertThrowsError(try JSONEncoder().encode(JSONValue.double(.nan)))
    }

    func testMemoryTokenStorage() async {
        let store = MemoryTokenStorage()
        let initial = await store.get()
        XCTAssertNil(initial)
        await store.set("tok_1")
        let saved = await store.get()
        XCTAssertEqual(saved, "tok_1")
        await store.set(nil)
        let cleared = await store.get()
        XCTAssertNil(cleared)
    }
}
