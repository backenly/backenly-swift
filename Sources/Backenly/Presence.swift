import Foundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

private func refusesIdentity(_ error: Error) -> Bool {
    guard let err = error as? BackenlyError, let status = err.status else {
        return false
    }
    return status == 401 || status == 403
}

/// Actor-isolated presence tracker with 25-second background heartbeats and Apple lifecycle hooks.
public actor PresenceModule {
    private let transport: BackenlyTransport
    private let realtime: RealtimeModule
    public let heartbeatInterval: TimeInterval

    private var userId: String?
    private var metadata: [String: JSONValue] = [:]
    private var calls: Int = 0
    private var sending: Int = 0
    private var heartbeatTask: Task<Void, Never>?

    #if canImport(UIKit) || canImport(AppKit)
    private var lifecycleObservers: [NSObjectProtocol] = []
    #endif

    public init(
        transport: BackenlyTransport,
        realtime: RealtimeModule,
        heartbeatInterval: TimeInterval = 25.0,
        observeAppLifecycle: Bool = true
    ) {
        self.transport = transport
        self.realtime = realtime
        self.heartbeatInterval = heartbeatInterval
        if observeAppLifecycle {
            Task { [weak self] in
                await self?.installLifecycleObservers()
            }
        }
    }

    public var currentUserId: String? { userId }

    private func installLifecycleObservers() {
        #if canImport(UIKit) && !os(watchOS)
        let names: [Notification.Name] = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { await self?.leave() }
            }
            lifecycleObservers.append(token)
        }
        #elseif canImport(AppKit)
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.leave() }
        }
        lifecycleObservers.append(token)
        #endif
    }

    deinit {
        heartbeatTask?.cancel()
        #if canImport(UIKit) || canImport(AppKit)
        for token in lifecycleObservers {
            NotificationCenter.default.removeObserver(token)
        }
        #endif
    }

    /// Announce `userId` as online and start the periodic heartbeat loop.
    public func join(
        _ userId: String,
        metadata: [String: JSONValue] = [:]
    ) async throws {
        if let current = self.userId, current != userId {
            await leave()
        }

        calls += 1
        let call = calls
        let running: [String: JSONValue]? = (self.userId == userId && heartbeatTask != nil) ? self.metadata : nil
        self.userId = userId
        self.metadata = metadata

        try await sendForCall(call: call, before: running)
        guard self.userId == userId else { return }

        if heartbeatTask == nil {
            let intervalNs = UInt64(max(0.01, heartbeatInterval) * 1_000_000_000)
            heartbeatTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: intervalNs)
                    if Task.isCancelled { break }
                    await self?.beat()
                }
            }
        }
    }

    /// Merge `metadata` into the active presence state and announce it.
    public func update(_ metadata: [String: JSONValue]) async throws {
        guard userId != nil else { return }
        calls += 1
        let call = calls
        let before = self.metadata
        var merged = before
        for (k, v) in metadata { merged[k] = v }
        self.metadata = merged
        try await sendForCall(call: call, before: before)
    }

    /// Mark the active user offline and stop heartbeats.
    public func leave() async {
        guard let activeUser = userId else { return }
        calls += 1
        endSession()

        var headers: [String: String] = [:]
        if let key = await transport.currentAPIKey(), !key.isEmpty {
            headers["x-api-key"] = key
        }
        if let tok = await transport.currentUserToken(), !tok.isEmpty {
            headers["X-User-Token"] = tok
        }

        let encodedUser = activeUser.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? activeUser
        _ = try? await transport.sendRawURL(
            "\(transport.apiURL)/api/v1/\(transport.projectId)/presence?userId=\(encodedUser)",
            method: "DELETE",
            headers: headers
        )
    }

    /// Return currently online users within the server TTL.
    public func list() async throws -> [PresenceUser] {
        struct Wrapper: Decodable { let users: [PresenceUser] }
        let resp = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/presence",
            method: "GET"
        )
        let data = resp ?? .object(["users": .array([])])
        return try data.decode(as: Wrapper.self).users
    }

    /// Subscribe to live presence join / leave / update events.
    public func subscribe(
        _ callback: @escaping @Sendable (PresenceEvent) -> Void
    ) async -> (@Sendable () async -> Void) {
        await realtime.onPresence(callback)
    }

    /// Idiomatic `AsyncStream` of live presence events.
    public nonisolated func stream() -> AsyncStream<PresenceEvent> {
        realtime.presenceStream()
    }

    private func endSession() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        userId = nil
        metadata = [:]
    }

    private func sendForCall(call: Int, before: [String: JSONValue]?) async throws {
        let sent = metadata
        sending += 1
        defer { sending -= 1 }

        do {
            try await send()
        } catch {
            if call == calls {
                if refusesIdentity(error) || before == nil {
                    endSession()
                } else if metadata == sent, let before {
                    metadata = before
                }
            }
            throw error
        }
    }

    private func beat() async {
        let call = calls
        do {
            try await send()
        } catch {
            guard refusesIdentity(error), call == calls, sending == 0, userId != nil else {
                return
            }
            endSession()
        }
    }

    private func send() async throws {
        guard let activeUser = userId else { return }
        let currentMeta = metadata

        let apiKey: String?
        if let existing = await transport.currentAPIKey(), !existing.isEmpty {
            apiKey = existing
        } else {
            apiKey = try? await transport.ensureAPIKey()
        }
        let userTok = await transport.currentUserToken()

        var headers = ["Content-Type": "application/json"]
        if let apiKey, !apiKey.isEmpty { headers["x-api-key"] = apiKey }
        if let userTok, !userTok.isEmpty { headers["X-User-Token"] = userTok }

        let body = try JSONEncoder().encode([
            "userId": JSONValue.string(activeUser),
            "metadata": JSONValue.object(currentMeta),
        ])
        let resp = try await transport.sendRawURL(
            "\(transport.apiURL)/api/v1/\(transport.projectId)/presence",
            method: "POST",
            headers: headers,
            body: body
        )
        guard (200..<300).contains(resp.statusCode) else {
            throw errorFromResponse(status: resp.statusCode, data: resp.data, what: "Presence")
        }
    }
}
