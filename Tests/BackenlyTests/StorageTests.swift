import XCTest
@testable import Backenly

private final class StorageTestBox: @unchecked Sendable {
    private let lock = NSLock()
    var lastUploadQuery: String?
    var lastChecksumHeader: String?
    var putData: Data?
    var confirmedFileId: String?

    func recordUpload(query: String?, checksum: String?) {
        lock.lock()
        lastUploadQuery = query
        lastChecksumHeader = checksum
        lock.unlock()
    }

    func recordPut(_ data: Data?) {
        lock.lock()
        putData = data
        lock.unlock()
    }

    func recordConfirm(_ id: String?) {
        lock.lock()
        confirmedFileId = id
        lock.unlock()
    }
}

final class StorageTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.setHandler(nil)
        super.tearDown()
    }

    func testUploadSignedURLsDeleteAndPresignedPut() async throws {
        let box = StorageTestBox()

        MockURLProtocol.setHandler { req, rawBody in
            let url = req.url!
            if url.path == "/api/v1/p1/storage/upload" {
                box.recordUpload(
                    query: url.query,
                    checksum: req.value(forHTTPHeaderField: "x-amz-checksum-sha256")
                )
                let json = #"{"data":{"id":"f_1","path":"docs/hi.txt","name":"hi.txt","size":5,"url":"/api/storage/files/f_1/download","contentType":"text/plain"}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/storage/files/f_1", req.httpMethod == "GET" {
                let json = #"{"data":{"id":"f_1","name":"hi.txt","url":"/signed/f_1","expiresAt":"2026-12-28T00:00:00Z"}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/storage/sign" {
                let json = #"{"data":[{"fileId":"f_1","path":"hi.txt","signedUrl":"/signed/f_1","expiresAt":null}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path == "/api/v1/p1/storage/files/f_1", req.httpMethod == "DELETE" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":{"deleted":true}}"#.utf8))
            }
            if url.path == "/api/v1/p1/storage/signed-upload" {
                let json = #"{"data":{"uploadUrl":"https://s3.test/put-obj","fileId":"f_put","expiresAt":"2026-12-28T00:00:00Z","method":"PUT","maxBytes":1024,"name":"big.bin","headers":{"x-amz-acl":"private"}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.absoluteString == "https://s3.test/put-obj", req.httpMethod == "PUT" {
                box.recordPut(rawBody)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/v1/p1/storage/confirm-upload" {
                let parsed = rawBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
                box.recordConfirm(parsed?["fileId"]?.stringValue)
                let json = #"{"data":{"id":"f_put","path":"big.bin","size":4,"url":"/dl/big.bin"}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let transport = BackenlyTransport(
            projectId: "p1",
            apiURL: "https://backenly.test",
            apiKey: "k1",
            urlSession: MockURLProtocol.makeSession()
        )
        let storage = StorageModule(transport: transport)

        let uploaded = try await storage.upload(
            data: Data("hello".utf8),
            filename: "hi.txt",
            bucket: "docs",
            isPublic: true,
            width: 400,
            format: .webp,
            exact: true,
            checksumSha256: "abc="
        )
        XCTAssertEqual(uploaded.id, "f_1")
        XCTAssertEqual(uploaded.url, "https://backenly.test/api/storage/files/f_1/download")
        XCTAssertTrue(box.lastUploadQuery?.contains("width=400") ?? false)
        XCTAssertEqual(box.lastChecksumHeader, "abc=")

        let signed = try await storage.createSignedURL("f_1", expiresIn: 60)
        XCTAssertEqual(signed.signedUrl, "https://backenly.test/signed/f_1")

        let batch = try await storage.createSignedURLs(bucket: "docs", paths: ["hi.txt"], expiresIn: 60)
        XCTAssertEqual(batch.first?.signedUrl, "https://backenly.test/signed/f_1")

        XCTAssertEqual(
            storage.getURL("f_1")?.absoluteString,
            "https://backenly.test/api/storage/files/f_1/download"
        )
        let deleted = try await storage.delete("f_1")
        XCTAssertTrue(deleted)

        let signedUpload = try await storage.createSignedUploadURL(
            filename: "big.bin",
            contentType: "application/octet-stream",
            contentLength: 4
        )
        let stored = try await storage.uploadToSignedURL(signedUpload, data: Data([1, 2, 3, 4]))
        XCTAssertEqual(box.putData, Data([1, 2, 3, 4]))
        XCTAssertEqual(box.confirmedFileId, "f_put")
        XCTAssertEqual(stored.url, "https://backenly.test/dl/big.bin")
    }
}
