import Foundation

/// Official Backenly Swift client with `@dynamicMemberLookup` table access (`backend.posts`).
@dynamicMemberLookup
public final class BackenlyClient: Sendable {
    public let transport: BackenlyTransport
    public let auth: AuthModule
    public let storage: StorageModule
    public let realtime: RealtimeModule
    public let presence: PresenceModule

    public init(
        projectId: String,
        apiKey: String? = nil,
        apiURL: String = "https://backenly.com",
        tokenStorage: (any TokenStorage)? = nil,
        urlSession: URLSession = .shared,
        timeout: TimeInterval = 30,
        observeAppLifecycle: Bool = true
    ) {
        precondition(!projectId.isEmpty, "projectId is required")

        let resolvedStorage: any TokenStorage
        if let tokenStorage {
            resolvedStorage = tokenStorage
        } else {
            #if canImport(Security)
            resolvedStorage = KeychainTokenStorage()
            #else
            resolvedStorage = MemoryTokenStorage()
            #endif
        }

        let transport = BackenlyTransport(
            projectId: projectId,
            apiURL: apiURL,
            apiKey: apiKey,
            tokenStorage: resolvedStorage,
            urlSession: urlSession,
            timeout: timeout
        )
        let realtime = RealtimeModule(transport: transport)

        self.transport = transport
        self.auth = AuthModule(transport: transport)
        self.storage = StorageModule(transport: transport)
        self.realtime = realtime
        self.presence = PresenceModule(
            transport: transport,
            realtime: realtime,
            observeAppLifecycle: observeAppLifecycle
        )
    }

    public var projectId: String { transport.projectId }
    public var apiURL: String { transport.apiURL }

    public func currentAPIKey() async -> String? {
        await transport.currentAPIKey()
    }

    public func ensureAPIKey() async throws -> String {
        try await transport.ensureAPIKey()
    }

    public func currentUserToken() async -> String? {
        await transport.currentUserToken()
    }

    public func setUserToken(_ token: String?) async {
        await transport.setUserToken(token)
    }

    /// Dynamic table accessor (`backend.posts.list()`).
    public subscript(dynamicMember tableName: String) -> TableClient {
        table(tableName)
    }

    /// Explicit table accessor (`backend.table("posts").list()`).
    public func table(_ name: String) -> TableClient {
        TableClient(
            transport: transport,
            tableName: name,
            subscribeHandler: { [realtime] tbl, callback in
                await realtime.subscribe(tbl, callback: callback)
            }
        )
    }

    /// Fluent `QueryBuilder` entry point (`backend.from("posts").select()...`).
    public func from(_ table: String) -> QueryBuilder {
        QueryBuilder(transport: transport, table: table)
    }

    /// Fire an ephemeral broadcast event to all connected clients.
    public func broadcast(
        _ channel: String,
        payload: [String: JSONValue] = [:]
    ) async throws {
        _ = try await transport.requestJSON(
            "/api/v1/\(projectId)/broadcast",
            method: "POST",
            jsonBody: [
                "channel": .string(channel),
                "payload": .object(payload),
            ]
        )
    }

    /// Subscribe to ephemeral broadcast events on `channel`.
    public func onBroadcast(
        _ channel: String,
        callback: @escaping @Sendable ([String: JSONValue], BroadcastEvent) -> Void
    ) async -> (@Sendable () async -> Void) {
        await realtime.onBroadcast(channel, callback: callback)
    }

    /// Idiomatic `AsyncStream` of ephemeral broadcast events on `channel`.
    public func broadcastStream(_ channel: String) -> AsyncStream<BroadcastEvent> {
        realtime.broadcastStream(channel)
    }

    /// Call a project PostgreSQL function by name.
    public func rpc(
        _ fn: String,
        args: [String: JSONValue] = [:],
        get: Bool = false
    ) async throws -> JSONValue? {
        let encodedFn = fn.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fn
        let base = "/api/v1/\(projectId)/rpc/\(encodedFn)"

        let resp: (data: Data, statusCode: Int, headers: [AnyHashable: Any])
        do {
            if get {
                var components = URLComponents()
                var items: [URLQueryItem] = []
                for (k, v) in args.sorted(by: { $0.key < $1.key }) {
                    let strVal: String
                    if case .string(let s) = v {
                        strVal = s
                    } else {
                        let encoded = try JSONEncoder().encode(v)
                        strVal = String(data: encoded, encoding: .utf8) ?? ""
                    }
                    items.append(URLQueryItem(name: k, value: strVal))
                }
                components.queryItems = items.isEmpty ? nil : items
                let suffix = components.percentEncodedQuery.map { "?\($0)" } ?? ""
                resp = try await transport.rawRequest("\(base)\(suffix)", method: "GET")
            } else {
                let bodyData = try JSONEncoder().encode(JSONValue.object(args))
                resp = try await transport.rawRequest(base, method: "POST", body: bodyData)
            }
        } catch let err as BackenlyError {
            throw err
        } catch {
            throw normalizeError(error)
        }

        let body = resp.data.isEmpty ? nil : (try? JSONDecoder().decode(JSONValue.self, from: resp.data))
        if !(200..<300).contains(resp.statusCode) {
            let errField = body?["error"]
            let message = body?["message"]?.stringValue
                ?? errField?.stringValue
                ?? errField?["message"]?.stringValue
                ?? "rpc(\"\(fn)\") failed with status \(resp.statusCode)"
            let code = body?["code"]?.stringValue ?? errField?["code"]?.stringValue
            var details: [String: JSONValue] = [:]
            if let d = body?["details"] { details["details"] = d }
            if let h = body?["hint"] { details["hint"] = h }
            throw BackenlyError(
                message,
                code: code,
                status: resp.statusCode,
                details: details.isEmpty ? nil : details
            )
        }
        return body
    }

    /// Leave presence and close active SSE streams.
    public func close() async {
        await presence.leave()
        await realtime.close()
    }
}

/// Convenience factory matching `@backenly/sdk`.
public func createClient(
    projectId: String,
    apiKey: String? = nil,
    apiURL: String = "https://backenly.com",
    tokenStorage: (any TokenStorage)? = nil,
    urlSession: URLSession = .shared,
    timeout: TimeInterval = 30,
    observeAppLifecycle: Bool = true
) -> BackenlyClient {
    BackenlyClient(
        projectId: projectId,
        apiKey: apiKey,
        apiURL: apiURL,
        tokenStorage: tokenStorage,
        urlSession: urlSession,
        timeout: timeout,
        observeAppLifecycle: observeAppLifecycle
    )
}
