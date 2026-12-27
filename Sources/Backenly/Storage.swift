import Foundation

/// File upload, signed URLs, and deletion module for Backenly storage buckets.
public struct StorageModule: Sendable {
    public enum ImageFormat: String, Sendable {
        case webp
        case jpeg
        case png
    }

    private let transport: BackenlyTransport

    public init(transport: BackenlyTransport) {
        self.transport = transport
    }

    private func absolute(_ url: String?) -> String {
        buildAbsoluteURL(apiURL: transport.apiURL, url: url)
    }

    /// Upload raw `Data` into a storage bucket.
    public func upload(
        data: Data,
        filename: String,
        path: String? = nil,
        bucket: String = "default",
        isPublic: Bool? = nil,
        width: Int? = nil,
        height: Int? = nil,
        format: ImageFormat? = nil,
        quality: Int? = nil,
        exact: Bool = false,
        checksumSha256: String? = nil,
        contentType: String = "application/octet-stream"
    ) async throws -> StorageUploadResponse {
        var fields: [String: String] = [
            "bucket": bucket.isEmpty ? "default" : bucket,
            "path": path ?? filename,
        ]
        if let isPublic { fields["isPublic"] = isPublic ? "true" : "false" }
        if exact { fields["exact"] = "true" }

        let (body, multipartHeader) = encodeMultipartFormData(
            fields: fields,
            fileField: "file",
            filename: filename,
            fileData: data,
            contentType: contentType
        )

        var headers: [String: String] = ["Content-Type": multipartHeader]
        if let checksumSha256 {
            headers["x-amz-checksum-sha256"] = checksumSha256
        }

        var queryItems: [URLQueryItem] = []
        if let width { queryItems.append(URLQueryItem(name: "width", value: String(width))) }
        if let height { queryItems.append(URLQueryItem(name: "height", value: String(height))) }
        if let format { queryItems.append(URLQueryItem(name: "format", value: format.rawValue)) }
        if let quality { queryItems.append(URLQueryItem(name: "quality", value: String(quality))) }

        var components = URLComponents()
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        let suffix = components.percentEncodedQuery.map { "?\($0)" } ?? ""

        let resp = try await transport.rawRequest(
            "/api/v1/\(transport.projectId)/storage/upload\(suffix)",
            method: "POST",
            headers: headers,
            body: body,
            defaultContentType: nil
        )
        guard (200..<300).contains(resp.statusCode) else {
            throw errorFromResponse(status: resp.statusCode, data: resp.data, what: "Upload")
        }

        let parsed = try? JSONDecoder().decode(JSONValue.self, from: resp.data)
        let unwrapped = unwrapResult(parsed) ?? .null
        let obj = unwrapped.objectValue ?? [:]
        return StorageUploadResponse(
            url: absolute(obj["url"]?.stringValue),
            path: obj["path"]?.stringValue ?? "",
            size: obj["size"]?.intValue ?? data.count,
            id: obj["id"]?.stringValue ?? "",
            name: obj["name"]?.stringValue,
            contentType: obj["contentType"]?.stringValue
        )
    }

    /// Delete a stored file by its `fileId`.
    @discardableResult
    public func delete(_ fileId: String) async throws -> Bool {
        let seg = try pathSegment(fileId, what: "A file id")
        let resp = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/storage/files/\(seg)",
            method: "DELETE"
        )
        return unwrapResult(resp)?["deleted"]?.boolValue ?? true
    }

    /// Return the serving URL for `fileId`.
    public func getURL(_ fileId: String) -> URL? {
        let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        return URL(string: "\(transport.apiURL)/api/storage/files/\(encoded)/download")
    }

    /// Create a time-limited signed download URL for `fileId`.
    public func createSignedURL(_ fileId: String, expiresIn: Int? = nil) async throws -> SignedURL {
        let seg = try pathSegment(fileId, what: "A file id")
        let query = expiresIn.map { "?expiresIn=\($0)" } ?? ""
        let resp = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/storage/files/\(seg)\(query)",
            method: "GET"
        )
        let data = unwrapResult(resp)?.objectValue ?? [:]
        return SignedURL(
            fileId: data["id"]?.stringValue ?? "",
            path: data["name"]?.stringValue ?? data["path"]?.stringValue ?? "",
            signedUrl: absolute(data["url"]?.stringValue),
            expiresAt: data["expiresAt"]?.stringValue
        )
    }

    /// Batch-sign up to 100 files by `fileIds` (service-role key).
    public func createSignedURLs(
        fileIds: [String],
        expiresIn: Int? = nil
    ) async throws -> [BatchSignedURLEntry] {
        var payload: [String: JSONValue] = [
            "fileIds": .array(fileIds.map { .string($0) }),
        ]
        if let expiresIn { payload["expiresIn"] = .int(expiresIn) }
        return try await signBatch(payload)
    }

    /// Batch-sign up to 100 files by `bucket` and `paths` (service-role key).
    public func createSignedURLs(
        bucket: String,
        paths: [String],
        expiresIn: Int? = nil
    ) async throws -> [BatchSignedURLEntry] {
        var payload: [String: JSONValue] = [
            "bucket": .string(bucket),
            "paths": .array(paths.map { .string($0) }),
        ]
        if let expiresIn { payload["expiresIn"] = .int(expiresIn) }
        return try await signBatch(payload)
    }

    private func signBatch(_ payload: [String: JSONValue]) async throws -> [BatchSignedURLEntry] {
        let resp = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/storage/sign",
            method: "POST",
            jsonBody: .object(payload)
        )
        let list = unwrapResult(resp)?.arrayValue ?? []
        return list.compactMap { entry -> BatchSignedURLEntry? in
            guard let obj = entry.objectValue else { return nil }
            let rawSigned = obj["signedUrl"]?.stringValue
            return BatchSignedURLEntry(
                fileId: obj["fileId"]?.stringValue,
                path: obj["path"]?.stringValue,
                signedUrl: rawSigned.map { absolute($0) },
                expiresAt: obj["expiresAt"]?.stringValue,
                error: obj["error"]?.stringValue
            )
        }
    }

    /// Create a presigned upload descriptor for uploading large files directly.
    public func createSignedUploadURL(
        filename: String,
        contentType: String,
        contentLength: Int,
        bucket: String = "default",
        path: String? = nil,
        isPublic: Bool? = nil,
        exact: Bool? = nil,
        checksumSha256: String? = nil
    ) async throws -> SignedUpload {
        var payload: [String: JSONValue] = [
            "bucket": .string(bucket.isEmpty ? "default" : bucket),
            "filename": .string(filename),
            "contentType": .string(contentType),
            "contentLength": .int(contentLength),
        ]
        if let path { payload["path"] = .string(path) }
        if let isPublic { payload["isPublic"] = .bool(isPublic) }
        if let exact { payload["exact"] = .bool(exact) }
        if let checksumSha256 { payload["checksumSha256"] = .string(checksumSha256) }

        let resp = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/storage/signed-upload",
            method: "POST",
            jsonBody: .object(payload)
        )
        let data = unwrapResult(resp) ?? .null
        return try data.decode(as: SignedUpload.self)
    }

    /// Upload `data` to a `SignedUpload` descriptor and confirm the stored file.
    public func uploadToSignedURL(
        _ signed: SignedUpload,
        data: Data,
        contentType: String? = nil
    ) async throws -> StorageUploadResponse {
        if signed.method == "POST" {
            let fields = signed.fields ?? [:]
            return try await upload(
                data: data,
                filename: signed.name,
                path: fields["path"] ?? signed.name,
                bucket: fields["bucket"] ?? "default",
                isPublic: fields["isPublic"].map { $0 == "true" },
                exact: fields["exact"] == "true",
                checksumSha256: fields["checksumSha256"],
                contentType: contentType ?? "application/octet-stream"
            )
        }

        let putResp = try await transport.sendRawURL(
            signed.uploadUrl,
            method: "PUT",
            headers: signed.headers ?? [:],
            body: data
        )
        guard (200..<300).contains(putResp.statusCode) else {
            throw BackenlyError(
                "Upload to the signed link failed with status \(putResp.statusCode)",
                code: "UPLOAD_FAILED",
                status: putResp.statusCode
            )
        }

        let confirmResp = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/storage/confirm-upload",
            method: "POST",
            jsonBody: ["fileId": .string(signed.fileId)]
        )
        let obj = unwrapResult(confirmResp)?.objectValue ?? [:]
        return StorageUploadResponse(
            url: absolute(obj["url"]?.stringValue),
            path: obj["path"]?.stringValue ?? "",
            size: obj["size"]?.intValue ?? data.count,
            id: obj["id"]?.stringValue ?? signed.fileId,
            name: obj["name"]?.stringValue,
            contentType: contentType
        )
    }
}
