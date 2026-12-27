import Foundation

/// Server-side admin users API (requires a service-role API key).
public struct AdminAuthModule: Sendable {
    private let transport: BackenlyTransport

    public init(transport: BackenlyTransport) {
        self.transport = transport
    }

    private func path(_ rest: String = "") -> String {
        "/api/v1/\(transport.projectId)/auth/admin/users\(rest)"
    }

    private func call<T: Decodable>(
        _ path: String,
        method: String = "GET",
        jsonBody: JSONValue? = nil
    ) async throws -> T {
        let resp = try await transport.requestJSON(path, method: method, jsonBody: jsonBody)
        let result = unwrapResult(resp) ?? .null
        return try result.decode(as: T.self)
    }

    public func createUser(
        email: String,
        password: String? = nil,
        name: String? = nil,
        role: String? = nil,
        emailVerified: Bool? = nil,
        blocked: Bool? = nil,
        metadata: [String: JSONValue]? = nil
    ) async throws -> AdminUser {
        struct Wrapper: Decodable { let user: AdminUser }
        var payload: [String: JSONValue] = ["email": .string(email)]
        if let password { payload["password"] = .string(password) }
        if let name { payload["name"] = .string(name) }
        if let role { payload["role"] = .string(role) }
        if let emailVerified { payload["emailVerified"] = .bool(emailVerified) }
        if let blocked { payload["blocked"] = .bool(blocked) }
        if let metadata { payload["metadata"] = .object(metadata) }

        let wrapper: Wrapper = try await call(path(), method: "POST", jsonBody: .object(payload))
        return wrapper.user
    }

    public func listUsers(
        page: Int? = nil,
        perPage: Int? = nil,
        email: String? = nil
    ) async throws -> AdminUserList {
        var components = URLComponents()
        var items: [URLQueryItem] = []
        if let page { items.append(URLQueryItem(name: "page", value: String(page))) }
        if let perPage { items.append(URLQueryItem(name: "perPage", value: String(perPage))) }
        if let email, !email.isEmpty { items.append(URLQueryItem(name: "email", value: email)) }
        components.queryItems = items.isEmpty ? nil : items
        let suffix = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return try await call(path(suffix))
    }

    public func getUser(_ userId: String) async throws -> AdminUser {
        struct Wrapper: Decodable { let user: AdminUser }
        let seg = try pathSegment(userId, what: "A user id")
        let wrapper: Wrapper = try await call(path("/\(seg)"))
        return wrapper.user
    }

    public func updateUser(
        _ userId: String,
        email: String? = nil,
        password: String? = nil,
        name: String? = nil,
        role: String? = nil,
        emailVerified: Bool? = nil,
        blocked: Bool? = nil,
        metadata: [String: JSONValue]? = nil
    ) async throws -> AdminUser {
        struct Wrapper: Decodable { let user: AdminUser }
        var payload: [String: JSONValue] = [:]
        if let email { payload["email"] = .string(email) }
        if let password { payload["password"] = .string(password) }
        if let name { payload["name"] = .string(name) }
        if let role { payload["role"] = .string(role) }
        if let emailVerified { payload["emailVerified"] = .bool(emailVerified) }
        if let blocked { payload["blocked"] = .bool(blocked) }
        if let metadata { payload["metadata"] = .object(metadata) }

        let seg = try pathSegment(userId, what: "A user id")
        let wrapper: Wrapper = try await call(path("/\(seg)"), method: "PATCH", jsonBody: .object(payload))
        return wrapper.user
    }

    public func deleteUser(_ userId: String) async throws -> [String: JSONValue] {
        let seg = try pathSegment(userId, what: "A user id")
        let resp = try await transport.requestJSON(path("/\(seg)"), method: "DELETE")
        return unwrapResult(resp)?.objectValue ?? [:]
    }

    public func listSessions(_ userId: String) async throws -> [EndUserSession] {
        struct Wrapper: Decodable { let sessions: [EndUserSession] }
        let seg = try pathSegment(userId, what: "A user id")
        let wrapper: Wrapper = try await call(path("/\(seg)/sessions"))
        return wrapper.sessions
    }

    public func revokeSessions(_ userId: String) async throws -> Int {
        struct Wrapper: Decodable { let revoked: Int }
        let seg = try pathSegment(userId, what: "A user id")
        let wrapper: Wrapper = try await call(path("/\(seg)/sessions"), method: "DELETE")
        return wrapper.revoked
    }
}
