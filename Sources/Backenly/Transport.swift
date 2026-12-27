import Foundation

/// Actor-isolated HTTP transport managing `/bootstrap`, two-header auth, and 401 JWT refresh.
public actor BackenlyTransport {
    public let projectId: String
    public let apiURL: String
    private let tokenStorage: any TokenStorage
    private let session: URLSession
    public let timeout: TimeInterval

    private var apiKey: String?
    private var cachedUserToken: String?
    private var loadedInitialToken = false
    private var bootstrapTask: Task<String, Error>?
    private var refreshTask: Task<Bool, Never>?

    public init(
        projectId: String,
        apiURL: String = "https://backenly.com",
        apiKey: String? = nil,
        tokenStorage: (any TokenStorage)? = nil,
        urlSession: URLSession = .shared,
        timeout: TimeInterval = 30
    ) {
        self.projectId = projectId
        self.apiURL = apiURL.hasSuffix("/") ? String(apiURL.dropLast()) : apiURL
        self.apiKey = apiKey
        self.tokenStorage = tokenStorage ?? MemoryTokenStorage()
        self.session = urlSession
        self.timeout = timeout
    }

    public func currentAPIKey() -> String? {
        apiKey
    }

    public func currentUserToken() async -> String? {
        if !loadedInitialToken {
            loadedInitialToken = true
            cachedUserToken = await tokenStorage.get()
        }
        return cachedUserToken
    }

    public func setUserToken(_ token: String?) async {
        loadedInitialToken = true
        cachedUserToken = token
        await tokenStorage.set(token)
    }

    /// Resolve the project API key, fetching the public anon key once via `/bootstrap` if omitted.
    public func ensureAPIKey() async throws -> String {
        if let apiKey, !apiKey.isEmpty {
            return apiKey
        }
        if let inflight = bootstrapTask {
            return try await inflight.value
        }

        let task = Task<String, Error> {
            let key = try await self.fetchAnonKey()
            self.setAPIKey(key)
            return key
        }
        bootstrapTask = task
        defer { bootstrapTask = nil }

        return try await task.value
    }

    private func setAPIKey(_ key: String) {
        self.apiKey = key
    }

    private func fetchAnonKey() async throws -> String {
        guard let url = URL(string: "\(apiURL)/api/v1/\(projectId)/bootstrap") else {
            throw BackenlyError("Invalid bootstrap URL", code: "BOOTSTRAP_FAILED")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw BackenlyError(
                "Could not reach \(apiURL) to auto-fetch the project's anon key. " +
                    "Check your network, or pass apiKey to BackenlyClient explicitly.",
                code: "BOOTSTRAP_UNREACHABLE"
            )
        }

        let httpResp = response as? HTTPURLResponse
        let status = httpResp?.statusCode ?? 0
        let parsed = try? JSONDecoder().decode(JSONValue.self, from: data)

        guard (200..<300).contains(status) else {
            let errObj = parsed?["error"]?.objectValue
            throw BackenlyError(
                errObj?["message"]?.stringValue ?? "Bootstrap handshake failed with HTTP \(status)",
                code: errObj?["code"]?.stringValue ?? "BOOTSTRAP_FAILED",
                status: status
            )
        }

        let anonKey = parsed?["data"]?["anonKey"]?.stringValue ?? parsed?["anonKey"]?.stringValue
        guard let anonKey, !anonKey.isEmpty else {
            throw BackenlyError(
                "Bootstrap handshake returned no anon key. Generate one from the " +
                    "Connect Frontend page, or pass apiKey to BackenlyClient explicitly.",
                code: "BOOTSTRAP_FAILED"
            )
        }
        return anonKey
    }

    /// Execute a raw HTTP request to an absolute URL.
    public func sendRawURL(
        _ urlString: String,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> (data: Data, statusCode: Int, headers: [AnyHashable: Any]) {
        guard let url = URL(string: urlString) else {
            throw BackenlyError("Invalid URL: \(urlString)", code: "VALIDATION_ERROR")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method.uppercased()
        req.httpBody = body
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let respHeaders = (resp as? HTTPURLResponse)?.allHeaderFields ?? [:]
            return (data, status, respHeaders)
        } catch let err as BackenlyError {
            throw err
        } catch {
            throw BackenlyError("Network error: \(error.localizedDescription)", code: "NETWORK_ERROR")
        }
    }

    /// Open a streaming byte sequence via `URLSession.bytes(for:)` (used by SSE realtime).
    public func openByteStream(for request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw BackenlyError("Invalid streaming response", code: "NETWORK_ERROR")
        }
        return (bytes, httpResp)
    }

    private func send(
        endpoint: String,
        method: String,
        headers: [String: String]?,
        body: Data?,
        skipAuth: Bool,
        defaultContentType: String?
    ) async throws -> (data: Data, statusCode: Int, headers: [AnyHashable: Any]) {
        var reqHeaders: [String: String] = [:]
        if let defaultContentType {
            reqHeaders["Content-Type"] = defaultContentType
        }

        if !skipAuth {
            if let apiKey, !apiKey.isEmpty {
                reqHeaders["x-api-key"] = apiKey
            }
            if let userToken = await currentUserToken(), !userToken.isEmpty {
                reqHeaders["X-User-Token"] = userToken
            }
        }

        if let headers {
            for (k, v) in headers {
                reqHeaders[k] = v
            }
        }

        return try await sendRawURL(
            "\(apiURL)\(endpoint)",
            method: method,
            headers: reqHeaders,
            body: body
        )
    }

    private func refreshUserToken(_ expiredToken: String) async -> Bool {
        let current = await currentUserToken()
        if current != expiredToken {
            return current != nil
        }
        if let inflight = refreshTask {
            return await inflight.value
        }

        let task = Task<Bool, Never> {
            var headers = ["Content-Type": "application/json"]
            if let apiKey, !apiKey.isEmpty {
                headers["x-api-key"] = apiKey
            }
            let payload = try? JSONEncoder().encode(["token": expiredToken])
            guard let resp = try? await self.sendRawURL(
                "\(self.apiURL)/api/v1/\(self.projectId)/auth/refresh-token",
                method: "POST",
                headers: headers,
                body: payload
            ),
                  (200..<300).contains(resp.statusCode),
                  let parsed = try? JSONDecoder().decode(JSONValue.self, from: resp.data) else {
                return false
            }

            let nextToken = parsed["data"]?["token"]?.stringValue ?? parsed["token"]?.stringValue
            guard let nextToken, !nextToken.isEmpty else {
                return false
            }
            if await self.currentUserToken() == expiredToken {
                await self.setUserToken(nextToken)
            }
            return true
        }
        refreshTask = task
        defer { refreshTask = nil }
        return await task.value
    }

    /// Send an authenticated request, refreshing an expired JWT once on 401.
    public func rawRequest(
        _ endpoint: String,
        method: String = "GET",
        headers: [String: String]? = nil,
        body: Data? = nil,
        skipAuth: Bool = false,
        defaultContentType: String? = "application/json"
    ) async throws -> (data: Data, statusCode: Int, headers: [AnyHashable: Any]) {
        if (apiKey == nil || apiKey?.isEmpty == true) && !skipAuth {
            _ = try await ensureAPIKey()
        }

        let sentToken = skipAuth ? nil : await currentUserToken()
        let first = try await send(
            endpoint: endpoint,
            method: method,
            headers: headers,
            body: body,
            skipAuth: skipAuth,
            defaultContentType: defaultContentType
        )

        guard first.statusCode == 401,
              let sentToken,
              !namesOwnUserToken(headers) else {
            return first
        }

        let code = refusalCode(from: first.data)
        guard code == "USER_TOKEN_EXPIRED" || code == "INVALID_USER_TOKEN" else {
            return first
        }

        if code == "USER_TOKEN_EXPIRED", await refreshUserToken(sentToken) {
            return try await send(
                endpoint: endpoint,
                method: method,
                headers: headers,
                body: body,
                skipAuth: skipAuth,
                defaultContentType: defaultContentType
            )
        }

        if await currentUserToken() == sentToken {
            await setUserToken(nil)
        }
        return try await send(
            endpoint: endpoint,
            method: method,
            headers: headers,
            body: body,
            skipAuth: skipAuth,
            defaultContentType: defaultContentType
        )
    }

    /// Execute a JSON request and decode into `JSONValue`, throwing `BackenlyError` on non-2xx.
    public func requestJSON(
        _ endpoint: String,
        method: String = "GET",
        jsonBody: JSONValue? = nil,
        headers: [String: String]? = nil,
        skipAuth: Bool = false,
        what: String = "Request"
    ) async throws -> JSONValue? {
        do {
            let bodyData = try jsonBody.map { try JSONEncoder().encode($0) }
            let resp = try await rawRequest(
                endpoint,
                method: method,
                headers: headers,
                body: bodyData,
                skipAuth: skipAuth
            )
            guard (200..<300).contains(resp.statusCode) else {
                throw errorFromResponse(status: resp.statusCode, data: resp.data, what: what)
            }
            if resp.data.isEmpty { return nil }
            return try JSONDecoder().decode(JSONValue.self, from: resp.data)
        } catch let err as BackenlyError {
            throw err
        } catch {
            throw normalizeError(error)
        }
    }
}
