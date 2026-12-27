import Darwin
import Foundation
import XCTest
@testable import Backenly

private final class LocalTestSSEServer: @unchecked Sendable {
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "backenly.test.sse", attributes: .concurrent)
    private let lock = NSLock()
    private var stopped = false

    private(set) var ssePaths: [String] = []
    private(set) var presencePosts: [[String: JSONValue]] = []
    private(set) var presenceDeletes: [String] = []
    private var ticketCount = 0
    var sendFatalOnConnect = false
    var refusePresence403 = false

    let port: UInt16

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw BackenlyError("Failed to create socket")
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw BackenlyError("Failed to bind/listen on 127.0.0.1")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        Darwin.close(listenFD)
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop() {
        while !isStopped() {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &addrLen)
                }
            }
            if clientFD < 0 { break }
            queue.async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if n <= 0 { break }
                offset += n
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8](repeating: 0, count: 16384)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        guard n > 0, let raw = String(bytes: buf[0..<n], encoding: .utf8) else {
            return
        }

        let sections = raw.components(separatedBy: "\r\n\r\n")
        let head = sections.first ?? ""
        var bodyStr = sections.count > 1 ? sections[1] : ""

        // Read remaining body bytes if Content-Length wasn't fully captured in the first recv.
        for line in head.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:"),
               let expected = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
               bodyStr.utf8.count < expected {
                while bodyStr.utf8.count < expected {
                    let more = Darwin.recv(fd, &buf, buf.count, 0)
                    if more <= 0 { break }
                    bodyStr += String(bytes: buf[0..<more], encoding: .utf8) ?? ""
                }
            }
        }

        let firstLine = head.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : "GET"
        let fullPath = parts.count > 1 ? String(parts[1]) : "/"
        let pathOnly = fullPath.components(separatedBy: "?").first ?? fullPath

        func sendHTTP(_ status: Int, contentType: String = "application/json", body: String) {
            let bodyData = Data(body.utf8)
            let header = "HTTP/1.1 \(status) OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            writeAll(fd, Data(header.utf8))
            writeAll(fd, bodyData)
        }

        if pathOnly == "/api/v1/p1/realtime/ticket" && method == "POST" {
            lock.lock()
            ticketCount += 1
            let tkt = "tkt_\(ticketCount)"
            lock.unlock()
            sendHTTP(200, body: #"{"ticket":"\#(tkt)"}"#)
            return
        }

        if pathOnly == "/api/v1/p1/realtime" && method == "GET" {
            lock.lock()
            ssePaths.append(fullPath)
            let fatalNow = sendFatalOnConnect
            lock.unlock()

            let headResp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
            writeAll(fd, Data(headResp.utf8))

            if fatalNow {
                let frame = #"data: {"type":"error","code":"PLAN_LIMIT_EXCEEDED","message":"Plan limit reached"}"# + "\n\n"
                writeAll(fd, Data(frame.utf8))
                return
            }

            let frames = [
                #"data: {"type":"connected","projectId":"p1","channel":"c1"}"# + "\n\n",
                #"data: {"type":"insert","table":"messages","data":{"id":"m1","text":"hi"}}"# + "\n\n",
                #"data: {"type":"broadcast","channel":"typing","payload":{"userId":"u1"}}"# + "\n\n",
                #"data: {"type":"presence","event":"join","userId":"u1","metadata":{"name":"Ada"}}"# + "\n\n",
            ]
            writeAll(fd, Data(frames.joined().utf8))
            Thread.sleep(forTimeInterval: 0.15)
            return
        }

        if pathOnly == "/api/v1/p1/presence" && method == "GET" {
            sendHTTP(200, body: #"{"users":[{"userId":"u1","metadata":{"name":"Ada"},"joinedAt":"2026-12-27","lastSeen":"2026-12-27"}]}"#)
            return
        }

        if pathOnly == "/api/v1/p1/presence" && method == "POST" {
            lock.lock()
            let refuse = refusePresence403
            lock.unlock()
            if refuse {
                sendHTTP(403, body: #"{"error":{"code":"PRESENCE_IDENTITY_MISMATCH","message":"denied"}}"#)
                return
            }
            if let parsed = try? JSONDecoder().decode([String: JSONValue].self, from: Data(bodyStr.utf8)) {
                lock.lock()
                presencePosts.append(parsed)
                lock.unlock()
            }
            sendHTTP(200, body: #"{"ok":true}"#)
            return
        }

        if pathOnly == "/api/v1/p1/presence" && method == "DELETE" {
            lock.lock()
            presenceDeletes.append(fullPath)
            lock.unlock()
            sendHTTP(200, body: #"{"ok":true}"#)
            return
        }

        sendHTTP(404, body: "{}")
    }

    func snapshotPaths() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return ssePaths
    }

    func snapshotPresencePosts() -> [[String: JSONValue]] {
        lock.lock()
        defer { lock.unlock() }
        return presencePosts
    }

    func snapshotPresenceDeletes() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return presenceDeletes
    }
}

final class RealtimeAndPresenceTests: XCTestCase {
    func testSSETicketFilterUpgradeAndBroadcast() async throws {
        let server = try LocalTestSSEServer()
        defer { server.stop() }

        let transport = BackenlyTransport(
            projectId: "p1",
            apiURL: "http://127.0.0.1:\(server.port)",
            apiKey: "k1"
        )
        let realtime = RealtimeModule(transport: transport)

        let insertExp = expectation(description: "received DB insert")
        let bcExp = expectation(description: "received broadcast")
        let lock = NSLock()
        nonisolated(unsafe) var fulfilledInsert = false
        nonisolated(unsafe) var fulfilledBc = false

        let unsubDB = await realtime.subscribe("messages") { event in
            if case .dbChange(let ch) = event, ch.data?["id"]?.stringValue == "m1" {
                lock.lock()
                if !fulfilledInsert {
                    fulfilledInsert = true
                    insertExp.fulfill()
                }
                lock.unlock()
            }
        }
        await fulfillment(of: [insertExp], timeout: 3.0)

        let firstPaths = server.snapshotPaths()
        XCTAssertTrue(firstPaths.first?.contains("table=messages") ?? false)
        XCTAssertTrue(firstPaths.first?.contains("ticket=tkt_1") ?? false)

        let unsubBC = await realtime.onBroadcast("typing") { payload, _ in
            if payload["userId"]?.stringValue == "u1" {
                lock.lock()
                if !fulfilledBc {
                    fulfilledBc = true
                    bcExp.fulfill()
                }
                lock.unlock()
            }
        }
        await fulfillment(of: [bcExp], timeout: 3.0)

        let allPaths = server.snapshotPaths()
        XCTAssertTrue(allPaths.count >= 2)
        XCTAssertFalse(allPaths.last?.contains("table=messages") ?? true)

        await unsubDB()
        await unsubBC()
        await realtime.close()
    }

    func testFatalStreamErrorStopsReconnecting() async throws {
        let server = try LocalTestSSEServer()
        defer { server.stop() }
        server.sendFatalOnConnect = true

        let transport = BackenlyTransport(
            projectId: "p1",
            apiURL: "http://127.0.0.1:\(server.port)",
            apiKey: "k1"
        )
        let realtime = RealtimeModule(transport: transport)

        let errExp = expectation(description: "received fatal error")
        let lock = NSLock()
        nonisolated(unsafe) var fulfilled = false

        _ = await realtime.onStatus { evt in
            if case .error(let err) = evt, err.code == "PLAN_LIMIT_EXCEEDED" {
                lock.lock()
                if !fulfilled {
                    fulfilled = true
                    errExp.fulfill()
                }
                lock.unlock()
            }
        }
        let unsub = await realtime.subscribe("messages") { _ in }
        await fulfillment(of: [errExp], timeout: 3.0)
        try await Task.sleep(nanoseconds: 120_000_000)

        let fatal = await realtime.isFatal
        XCTAssertTrue(fatal)
        XCTAssertEqual(server.snapshotPaths().count, 1)

        await unsub()
        await realtime.close()
    }

    func testPresenceJoinHeartbeatRefusalAndLeave() async throws {
        let server = try LocalTestSSEServer()
        defer { server.stop() }

        let transport = BackenlyTransport(
            projectId: "p1",
            apiURL: "http://127.0.0.1:\(server.port)",
            apiKey: "k1"
        )
        let realtime = RealtimeModule(transport: transport)
        let presence = PresenceModule(
            transport: transport,
            realtime: realtime,
            heartbeatInterval: 0.04,
            observeAppLifecycle: false
        )

        try await presence.join("u1", metadata: ["name": "Ada"])
        try await Task.sleep(nanoseconds: 130_000_000)
        XCTAssertGreaterThanOrEqual(server.snapshotPresencePosts().count, 2)

        try await presence.update(["status": "online"])
        XCTAssertEqual(
            server.snapshotPresencePosts().last?["metadata"]?["status"]?.stringValue,
            "online"
        )

        let users = try await presence.list()
        XCTAssertEqual(users.first?.userId, "u1")

        server.refusePresence403 = true
        try await Task.sleep(nanoseconds: 110_000_000)
        let uidAfter403 = await presence.currentUserId
        XCTAssertNil(uidAfter403)

        do {
            try await presence.join("u2")
            XCTFail("Expected 403")
        } catch let err as BackenlyError {
            XCTAssertEqual(err.status, 403)
        }

        server.refusePresence403 = false
        try await presence.join("u1")
        await presence.leave()
        XCTAssertTrue(server.snapshotPresenceDeletes().contains { $0.contains("userId=u1") })

        await realtime.close()
    }
}
