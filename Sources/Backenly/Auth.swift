import Foundation

/// End-user authentication module (sign-up, sign-in, OTP, magic links, sessions).
public struct AuthModule: Sendable {
    public enum LogoutScope: String, Sendable {
        case local
        case others
        case global
    }

    private let transport: BackenlyTransport
    public let admin: AdminAuthModule

    public init(transport: BackenlyTransport) {
        self.transport = transport
        self.admin = AdminAuthModule(transport: transport)
    }

    private var baseURL: String {
        "/api/v1/\(transport.projectId)/auth"
    }

    private func keyHeaders() async -> [String: String] {
        if let key = await transport.currentAPIKey(), !key.isEmpty {
            return ["x-api-key": key]
        }
        return [:]
    }

    private func storeTokenIfPresent(_ json: JSONValue?) async -> JSONValue {
        let unwrapped = unwrapResult(json) ?? .null
        if let tok = unwrapped["token"]?.stringValue, !tok.isEmpty {
            await transport.setUserToken(tok)
        }
        return unwrapped
    }

    public func signUp(
        email: String,
        password: String,
        name: String? = nil
    ) async throws -> SignUpResponse {
        var body: [String: JSONValue] = [
            "email": .string(email),
            "password": .string(password),
        ]
        if let name { body["name"] = .string(name) }

        let resp = try await transport.requestJSON(
            "\(baseURL)/signup",
            method: "POST",
            jsonBody: .object(body),
            headers: await keyHeaders(),
            skipAuth: true
        )
        let data = await storeTokenIfPresent(resp)
        return try data.decode(as: SignUpResponse.self)
    }

    public func signIn(email: String, password: String) async throws -> AuthResponse {
        let resp = try await transport.requestJSON(
            "\(baseURL)/signin",
            method: "POST",
            jsonBody: .object(["email": .string(email), "password": .string(password)]),
            headers: await keyHeaders(),
            skipAuth: true
        )
        let data = await storeTokenIfPresent(resp)
        return try data.decode(as: AuthResponse.self)
    }

    public func refreshToken(token: String? = nil) async throws -> AuthResponse {
        let current = if let token { token } else { await transport.currentUserToken() }
        let body: JSONValue = current.map { ["token": .string($0)] } ?? [:]
        let resp = try await transport.requestJSON(
            "\(baseURL)/refresh-token",
            method: "POST",
            jsonBody: body
        )
        let data = await storeTokenIfPresent(resp)
        return try data.decode(as: AuthResponse.self)
    }

    public func logout(token: String? = nil, scope: LogoutScope? = nil) async throws {
        let keepsThis = scope == .others
        let endsOthers = scope == .others || scope == .global
        let current = if let token { token } else { await transport.currentUserToken() }

        var body: [String: JSONValue] = [:]
        if let current { body["token"] = .string(current) }
        if let scope { body["scope"] = .string(scope.rawValue) }

        do {
            _ = try await transport.requestJSON(
                "\(baseURL)/logout",
                method: "POST",
                jsonBody: .object(body)
            )
            if !keepsThis {
                await transport.setUserToken(nil)
            }
        } catch {
            if !keepsThis {
                await transport.setUserToken(nil)
            }
            if endsOthers {
                throw error
            }
        }
    }

    public func listSessions() async throws -> [EndUserSession] {
        struct Wrapper: Decodable { let sessions: [EndUserSession] }
        let resp = try await transport.requestJSON("\(baseURL)/sessions", method: "GET")
        let data = unwrapResult(resp) ?? .object(["sessions": .array([])])
        return try data.decode(as: Wrapper.self).sessions
    }

    public func revokeSession(_ sessionId: String) async throws {
        let seg = try pathSegment(sessionId, what: "A session id")
        _ = try await transport.requestJSON("\(baseURL)/sessions/\(seg)", method: "DELETE")
        let token = await transport.currentUserToken()
        if let claims = decodeJWTClaims(token), claims["session_id"]?.stringValue == sessionId {
            await transport.setUserToken(nil)
        }
    }

    public func forgotPassword(email: String) async throws -> [String: JSONValue] {
        let resp = try await transport.requestJSON(
            "\(baseURL)/forgot-password",
            method: "POST",
            jsonBody: ["email": .string(email)]
        )
        return unwrapResult(resp)?.objectValue ?? [:]
    }

    public func resetPassword(token: String, password: String) async throws -> AuthResponse {
        let resp = try await transport.requestJSON(
            "\(baseURL)/reset-password",
            method: "POST",
            jsonBody: ["token": .string(token), "password": .string(password)]
        )
        let data = await storeTokenIfPresent(resp)
        return try data.decode(as: AuthResponse.self)
    }

    public func verifyEmail(token: String) async throws -> [String: JSONValue] {
        let resp = try await transport.requestJSON(
            "\(baseURL)/verify-email",
            method: "POST",
            jsonBody: ["token": .string(token)]
        )
        return unwrapResult(resp)?.objectValue ?? [:]
    }

    public func resendVerification(email: String) async throws -> [String: JSONValue] {
        let resp = try await transport.requestJSON(
            "\(baseURL)/resend-verification",
            method: "POST",
            jsonBody: ["email": .string(email)]
        )
        return unwrapResult(resp)?.objectValue ?? [:]
    }

    public func signInWithMagicLink(email: String, redirectTo: String? = nil) async throws -> [String: JSONValue] {
        var body: [String: JSONValue] = ["email": .string(email)]
        if let redirectTo { body["redirectTo"] = .string(redirectTo) }
        let resp = try await transport.requestJSON(
            "\(baseURL)/magic-link",
            method: "POST",
            jsonBody: .object(body)
        )
        return unwrapResult(resp)?.objectValue ?? [:]
    }

    public func verifyMagicLink(token: String) async throws -> AuthResponse {
        let resp = try await transport.requestJSON(
            "\(baseURL)/magic-link/verify",
            method: "POST",
            jsonBody: ["token": .string(token)]
        )
        let data = await storeTokenIfPresent(resp)
        return try data.decode(as: AuthResponse.self)
    }

    public func requestEmailCode(email: String, createUser: Bool? = nil) async throws -> [String: JSONValue] {
        var body: [String: JSONValue] = ["email": .string(email)]
        if let createUser { body["createUser"] = .bool(createUser) }
        let resp = try await transport.requestJSON(
            "\(baseURL)/otp",
            method: "POST",
            jsonBody: .object(body)
        )
        return unwrapResult(resp)?.objectValue ?? [:]
    }

    public func verifyEmailCode(email: String, code: String) async throws -> AuthResponse {
        let resp = try await transport.requestJSON(
            "\(baseURL)/otp/verify",
            method: "POST",
            jsonBody: ["email": .string(email), "code": .string(code)]
        )
        let data = await storeTokenIfPresent(resp)
        return try data.decode(as: AuthResponse.self)
    }

    /// Build the OAuth authorization URL (e.g., for `ASWebAuthenticationSession` on iOS/macOS).
    public func oauthAuthorizeURL(provider: String, redirectTo: String) -> URL? {
        var components = URLComponents(string: "\(transport.apiURL)/api/v1/\(transport.projectId)/auth/\(provider)")
        components?.queryItems = [URLQueryItem(name: "redirect_to", value: redirectTo)]
        return components?.url
    }

    /// Decode the current user from the stored JWT without a network call.
    public func getUser() async -> BackenlyUser? {
        let tok = await transport.currentUserToken()
        guard let claims = decodeJWTClaims(tok),
              let userId = claims["userId"]?.stringValue else {
            return nil
        }
        return BackenlyUser(
            id: userId,
            email: claims["email"]?.stringValue ?? "",
            name: claims["name"]?.stringValue
        )
    }
}
