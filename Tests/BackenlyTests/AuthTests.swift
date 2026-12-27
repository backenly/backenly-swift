import XCTest
@testable import Backenly

private func makeJWT(_ claims: [String: JSONValue]) throws -> String {
    let h = Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8)
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let p = try JSONEncoder().encode(claims)
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "\(h).\(p).sig"
}

final class AuthTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.setHandler(nil)
        super.tearDown()
    }

    func testAuthAndAdminFlows() async throws {
        MockURLProtocol.setHandler { req, rawBody in
            let url = req.url!
            let body = rawBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }

            if url.path == "/api/v1/p1/auth/signup" {
                let email = body?["email"]?.stringValue ?? ""
                let tok = try makeJWT(["userId": "u1", "email": .string(email), "session_id": "s1"])
                let json = #"{"data":{"token":"\#(tok)","user":{"id":"u1","email":"\#(email)"}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/auth/otp" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":{"message":"sent"}}"#.utf8))
            }
            if url.path == "/api/v1/p1/auth/otp/verify" {
                let email = body?["email"]?.stringValue ?? ""
                let tok = try makeJWT(["userId": "u1", "email": .string(email), "session_id": "s2"])
                let json = #"{"data":{"token":"\#(tok)","user":{"id":"u1","email":"\#(email)"}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/auth/sessions", req.httpMethod == "GET" {
                let json = #"{"data":{"sessions":[{"id":"s1","createdAt":"2026-12-27","authTime":"2026-12-27","amr":[],"notAfter":"2027-01-27","current":true}]}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/auth/sessions/s1", req.httpMethod == "DELETE" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":{"revoked":true}}"#.utf8))
            }
            if url.path == "/api/v1/p1/auth/logout" {
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data(#"{"error":{"code":"LOGOUT_FAILED","message":"boom"}}"#.utf8))
            }
            if url.path == "/api/v1/p1/auth/admin/users", req.httpMethod == "POST" {
                let email = body?["email"]?.stringValue ?? ""
                let json = #"{"data":{"user":{"id":"u_new","email":"\#(email)","blocked":false,"provider":"email","metadata":{}}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/auth/admin/users/u_new/sessions", req.httpMethod == "DELETE" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":{"revoked":2}}"#.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let store = MemoryTokenStorage()
        let transport = BackenlyTransport(
            projectId: "p1",
            apiURL: "https://backenly.test",
            apiKey: "k1",
            tokenStorage: store,
            urlSession: MockURLProtocol.makeSession()
        )
        let auth = AuthModule(transport: transport)

        let signUp = try await auth.signUp(email: "ada@example.com", password: "secret")
        let tok1 = await store.get()
        XCTAssertEqual(tok1, signUp.token)
        let user = await auth.getUser()
        XCTAssertEqual(user?.id, "u1")

        let sessions = try await auth.listSessions()
        XCTAssertEqual(sessions.first?.id, "s1")
        try await auth.revokeSession("s1")
        let tokAfterRevoke = await store.get()
        XCTAssertNil(tokAfterRevoke)

        _ = try await auth.requestEmailCode(email: "ada@example.com", createUser: false)
        let otpRes = try await auth.verifyEmailCode(email: "ada@example.com", code: "123456")
        let tokAfterOtp = await store.get()
        XCTAssertEqual(tokAfterOtp, otpRes.token)

        // Local logout swallows error and clears token
        try await auth.logout()
        let tokAfterLocalLogout = await store.get()
        XCTAssertNil(tokAfterLocalLogout)

        // Global logout throws and clears token
        await transport.setUserToken("tok_2")
        do {
            try await auth.logout(scope: .global)
            XCTFail("Expected LOGOUT_FAILED")
        } catch let err as BackenlyError {
            XCTAssertEqual(err.code, "LOGOUT_FAILED")
        }
        let tokAfterGlobalLogout = await store.get()
        XCTAssertNil(tokAfterGlobalLogout)

        XCTAssertEqual(
            auth.oauthAuthorizeURL(provider: "github", redirectTo: "myapp://cb")?.absoluteString,
            "https://backenly.test/api/v1/p1/auth/github?redirect_to=myapp://cb"
        )

        let adminUser = try await auth.admin.createUser(email: "staff@example.com", role: "staff")
        XCTAssertEqual(adminUser.id, "u_new")
        let revokedCount = try await auth.admin.revokeSessions("u_new")
        XCTAssertEqual(revokedCount, 2)
    }
}
