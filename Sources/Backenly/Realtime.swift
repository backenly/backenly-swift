import Foundation

/// Actor-isolated SSE stream manager routing DB changes, presence, and broadcast events.
public actor RealtimeModule {
    private struct DBSub {
        let id: UUID
        let table: String
        let callback: @Sendable (RealtimeEvent) -> Void
    }

    private struct PresenceSub {
        let id: UUID
        let callback: @Sendable (PresenceEvent) -> Void
    }

    private struct BroadcastSub {
        let id: UUID
        let channel: String
        let callback: @Sendable ([String: JSONValue], BroadcastEvent) -> Void
    }

    private struct StatusSub {
        let id: UUID
        let callback: @Sendable (RealtimeEvent) -> Void
    }

    private let transport: BackenlyTransport

    private var dbSubs: [DBSub] = []
    private var presenceSubs: [PresenceSub] = []
    private var broadcastSubs: [BroadcastSub] = []
    private var statusSubs: [StatusSub] = []

    private var connectedFrame: ConnectedEvent?
    private var currentFilter: String?
    private var generation: Int = 0
    private var reconnectAttempt: Int = 0
    private var fatal: Bool = false
    private var closed: Bool = false

    private var loopTask: Task<Void, Never>?
    private var activeStreamTask: Task<Void, Never>?
    private var wakeupContinuation: CheckedContinuation<Void, Never>?

    public init(transport: BackenlyTransport) {
        self.transport = transport
    }

    public var isFatal: Bool { fatal }

    private var hasSubscribers: Bool {
        !dbSubs.isEmpty || !presenceSubs.isEmpty || !broadcastSubs.isEmpty
    }

    /// Subscribe to DB change (and stream status) events on `table` (or `"*"` for all tables).
    public func subscribe(
        _ table: String,
        callback: @escaping @Sendable (RealtimeEvent) -> Void
    ) -> (@Sendable () async -> Void) {
        let id = UUID()
        closed = false
        dbSubs.append(DBSub(id: id, table: table, callback: callback))
        ensureConnection()
        return { [weak self] in
            await self?.removeDBSub(id)
        }
    }

    /// Idiomatic `AsyncStream` of DB change events for `table` (or `"*"`).
    public nonisolated func tableStream(_ table: String) -> AsyncStream<RealtimeEvent> {
        AsyncStream { continuation in
            let setupTask = Task {
                let unsub = await self.subscribe(table) { event in
                    continuation.yield(event)
                }
                continuation.onTermination = { _ in
                    Task { await unsub() }
                }
            }
            continuation.onTermination = { _ in
                setupTask.cancel()
            }
        }
    }

    /// Subscribe to live presence join / leave / update events.
    public func onPresence(
        _ callback: @escaping @Sendable (PresenceEvent) -> Void
    ) -> (@Sendable () async -> Void) {
        let id = UUID()
        closed = false
        presenceSubs.append(PresenceSub(id: id, callback: callback))
        ensureConnection()
        return { [weak self] in
            await self?.removePresenceSub(id)
        }
    }

    /// Idiomatic `AsyncStream` of live presence events.
    public nonisolated func presenceStream() -> AsyncStream<PresenceEvent> {
        AsyncStream { continuation in
            let setupTask = Task {
                let unsub = await self.onPresence { event in
                    continuation.yield(event)
                }
                continuation.onTermination = { _ in
                    Task { await unsub() }
                }
            }
            continuation.onTermination = { _ in
                setupTask.cancel()
            }
        }
    }

    /// Subscribe to ephemeral broadcast events on `channel`.
    public func onBroadcast(
        _ channel: String,
        callback: @escaping @Sendable ([String: JSONValue], BroadcastEvent) -> Void
    ) -> (@Sendable () async -> Void) {
        let id = UUID()
        closed = false
        broadcastSubs.append(BroadcastSub(id: id, channel: channel, callback: callback))
        ensureConnection()
        return { [weak self] in
            await self?.removeBroadcastSub(id)
        }
    }

    /// Idiomatic `AsyncStream` of broadcast events on `channel`.
    public nonisolated func broadcastStream(_ channel: String) -> AsyncStream<BroadcastEvent> {
        AsyncStream { continuation in
            let setupTask = Task {
                let unsub = await self.onBroadcast(channel) { _, event in
                    continuation.yield(event)
                }
                continuation.onTermination = { _ in
                    Task { await unsub() }
                }
            }
            continuation.onTermination = { _ in
                setupTask.cancel()
            }
        }
    }

    /// Listen to stream-level `connected` and `error` frames.
    public func onStatus(
        _ callback: @escaping @Sendable (RealtimeEvent) -> Void
    ) -> (@Sendable () async -> Void) {
        let id = UUID()
        statusSubs.append(StatusSub(id: id, callback: callback))
        if let frame = connectedFrame {
            callback(.connected(frame))
        }
        return { [weak self] in
            await self?.removeStatusSub(id)
        }
    }

    /// Close active SSE streams and remove all subscribers.
    public func close() {
        closed = true
        dbSubs.removeAll()
        presenceSubs.removeAll()
        broadcastSubs.removeAll()
        generation += 1
        connectedFrame = nil
        currentFilter = nil
        activeStreamTask?.cancel()
        activeStreamTask = nil
        loopTask?.cancel()
        loopTask = nil
        wake()
    }

    private func removeDBSub(_ id: UUID) {
        dbSubs.removeAll { $0.id == id }
        maybeDisconnect()
    }

    private func removePresenceSub(_ id: UUID) {
        presenceSubs.removeAll { $0.id == id }
        maybeDisconnect()
    }

    private func removeBroadcastSub(_ id: UUID) {
        broadcastSubs.removeAll { $0.id == id }
        maybeDisconnect()
    }

    private func removeStatusSub(_ id: UUID) {
        statusSubs.removeAll { $0.id == id }
    }

    private func computeFilter() -> String? {
        computeRealtimeFilter(
            dbTables: dbSubs.map(\.table),
            hasPresenceSubs: !presenceSubs.isEmpty,
            hasBroadcastSubs: !broadcastSubs.isEmpty
        )
    }

    private func wake() {
        if let cont = wakeupContinuation {
            wakeupContinuation = nil
            cont.resume()
        }
    }

    private func ensureConnection() {
        guard !fatal, !closed, hasSubscribers else { return }

        let needed = computeFilter()
        if loopTask != nil {
            if needed != currentFilter {
                currentFilter = needed
                generation += 1
                connectedFrame = nil
                activeStreamTask?.cancel()
                activeStreamTask = nil
                wake()
            }
            return
        }

        currentFilter = needed
        generation += 1
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    private func maybeDisconnect() {
        if !hasSubscribers {
            generation += 1
            connectedFrame = nil
            currentFilter = nil
            activeStreamTask?.cancel()
            activeStreamTask = nil
            wake()
            return
        }
        let needed = computeFilter()
        if needed != currentFilter {
            currentFilter = needed
            generation += 1
            connectedFrame = nil
            activeStreamTask?.cancel()
            activeStreamTask = nil
            wake()
        }
    }

    private func mintTicket() async -> String? {
        guard let apiKey = await transport.currentAPIKey(), !apiKey.isEmpty else {
            return nil
        }
        var headers = [
            "x-api-key": apiKey,
            "Content-Type": "application/json",
        ]
        if let userTok = await transport.currentUserToken(), !userTok.isEmpty {
            headers["X-User-Token"] = userTok
        }

        guard let resp = try? await transport.sendRawURL(
            "\(transport.apiURL)/api/v1/\(transport.projectId)/realtime/ticket",
            method: "POST",
            headers: headers
        ),
              (200..<300).contains(resp.statusCode),
              let parsed = try? JSONDecoder().decode(JSONValue.self, from: resp.data),
              let ticket = parsed["ticket"]?.stringValue,
              !ticket.isEmpty else {
            return nil
        }
        return ticket
    }

    private func buildSSERequest(tableFilter: String?, ticket: String?) async -> URLRequest? {
        var queryItems: [URLQueryItem] = []
        if let tableFilter, !tableFilter.isEmpty {
            queryItems.append(URLQueryItem(name: "table", value: tableFilter))
        }
        if let ticket, !ticket.isEmpty {
            queryItems.append(URLQueryItem(name: "ticket", value: ticket))
        }

        var components = URLComponents(string: "\(transport.apiURL)/api/v1/\(transport.projectId)/realtime")
        components?.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components?.url else { return nil }

        var req = URLRequest(url: url, timeoutInterval: .infinity)
        req.httpMethod = "GET"
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        if ticket == nil {
            if let apiKey = await transport.currentAPIKey(), !apiKey.isEmpty {
                req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            }
            if let userTok = await transport.currentUserToken(), !userTok.isEmpty {
                req.setValue(userTok, forHTTPHeaderField: "X-User-Token")
            }
        }
        return req
    }

    private func waitBackoff() async {
        let ns = sseBackoffNanoseconds(attempt: reconnectAttempt)
        reconnectAttempt += 1
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            wakeupContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: ns)
                await self?.wake()
            }
        }
    }

    private func runLoop() async {
        defer { loopTask = nil }

        while !Task.isCancelled && !fatal && !closed && hasSubscribers {
            let gen = generation
            let tableFilter = currentFilter

            do {
                if (await transport.currentAPIKey())?.isEmpty ?? true {
                    _ = try await transport.ensureAPIKey()
                }
            } catch {
                await waitBackoff()
                continue
            }

            let ticket = await mintTicket()
            if Task.isCancelled || fatal || closed || !hasSubscribers { break }
            if gen != generation { continue }

            guard let req = await buildSSERequest(tableFilter: tableFilter, ticket: ticket) else {
                await waitBackoff()
                continue
            }

            let streamTask = Task<Void, Never> {
                do {
                    let (bytes, httpResp) = try await self.transport.openByteStream(for: req)
                    guard (200..<300).contains(httpResp.statusCode) else {
                        return
                    }
                    var parser = SSEEventParser()
                    var lineBuffer = Data()

                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A { // '\n' — preserves blank lines for SSE event boundaries
                            let line = String(data: lineBuffer, encoding: .utf8) ?? ""
                            lineBuffer.removeAll(keepingCapacity: true)
                            if let event = parser.feedLine(line) {
                                self.dispatch(event)
                            }
                        } else {
                            lineBuffer.append(byte)
                        }
                    }
                } catch {
                    // Stream ended or failed; outer loop handles reconnect backoff.
                }
            }

            activeStreamTask = streamTask
            await streamTask.value
            activeStreamTask = nil

            if Task.isCancelled || fatal || closed || !hasSubscribers { break }
            if gen != generation { continue }
            await waitBackoff()
        }
    }

    private func dispatch(_ event: RealtimeEvent) {
        switch event {
        case .connected(let frame):
            reconnectAttempt = 0
            connectedFrame = frame
        case .error(let err):
            connectedFrame = nil
            if isFatalStreamError(err) {
                fatal = true
                generation += 1
                activeStreamTask?.cancel()
                activeStreamTask = nil
                wake()
            }
        default:
            break
        }

        if case .connected = event {
            for sub in statusSubs { sub.callback(event) }
        } else if case .error = event {
            for sub in statusSubs { sub.callback(event) }
        }

        if case .presence(let pres) = event {
            for sub in presenceSubs { sub.callback(pres) }
            return
        }

        if case .broadcast(let bc) = event {
            for sub in broadcastSubs where sub.channel == bc.channel {
                sub.callback(bc.payload, bc)
            }
            return
        }

        let isSystem: Bool
        let table: String?
        switch event {
        case .connected, .error:
            isSystem = true
            table = nil
        case .dbChange(let change):
            isSystem = false
            table = change.table
        default:
            isSystem = false
            table = nil
        }

        for sub in dbSubs {
            if isSystem || (table != nil && (sub.table == "*" || sub.table == table)) {
                sub.callback(event)
            }
        }
    }
}
