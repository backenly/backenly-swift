import Foundation

/// Structured error thrown for all Backenly API and SDK validation failures.
public struct BackenlyError: LocalizedError, Sendable, Equatable {
    public let message: String
    public let code: String?
    public let status: Int?
    public let details: [String: JSONValue]?
    public let hint: String?
    public let fixURL: String?

    public init(
        _ message: String,
        code: String? = nil,
        status: Int? = nil,
        details: [String: JSONValue]? = nil
    ) {
        self.message = message
        self.code = code
        self.status = status
        self.details = details
        self.hint = details?["hint"]?.stringValue
        self.fixURL = details?["fixUrl"]?.stringValue
    }

    public var errorDescription: String? {
        var parts: [String] = []
        if let code {
            parts.append("[\(code)]")
        }
        parts.append(message)
        if let status {
            parts.append("(HTTP \(status))")
        }
        if let hint {
            parts.append("— \(hint)")
        }
        return parts.joined(separator: " ")
    }
}

/// Validate and percent-encode an identifier for use as a single URL path segment.
public func pathSegment(_ value: String, what: String) throws -> String {
    if value.isEmpty || value == "." || value == ".." {
        throw BackenlyError(
            "\(what) must be the id Backenly returned.",
            code: "INVALID_ID",
            status: 400
        )
    }
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/?;#@&+=")
    guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
        throw BackenlyError(
            "\(what) could not be URL-encoded.",
            code: "INVALID_ID",
            status: 400
        )
    }
    return encoded
}

/// Normalize any caught `Error` into a `BackenlyError`.
public func normalizeError(_ error: Error) -> BackenlyError {
    if let backenly = error as? BackenlyError {
        return backenly
    }
    return BackenlyError(error.localizedDescription)
}

/// Build a `BackenlyError` from an HTTP status code and raw response body.
public func errorFromResponse(
    status: Int,
    data: Data,
    what: String = "Request"
) -> BackenlyError {
    if !data.isEmpty, let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
       case .object(let dict) = decoded {
        if case .object(let errObj)? = dict["error"] {
            let msg = errObj["message"]?.stringValue ?? "\(what) failed with status \(status)"
            let code = errObj["code"]?.stringValue
            let details = errObj["details"]?.objectValue
            return BackenlyError(msg, code: code, status: status, details: details)
        }
        if case .string(let errStr)? = dict["error"] {
            return BackenlyError(errStr, code: dict["code"]?.stringValue, status: status)
        }
        if let msg = dict["message"]?.stringValue, !msg.isEmpty {
            return BackenlyError(msg, code: dict["code"]?.stringValue, status: status)
        }
    }
    return BackenlyError("\(what) failed with status \(status)", status: status)
}
