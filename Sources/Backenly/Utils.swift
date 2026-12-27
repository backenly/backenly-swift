import Foundation

enum BackenlyLimits {
    static let listAllPageSize = 1000
    static let listAllMaxRows = 10_000
}

let fatalStreamCodes: Set<String> = [
    "PLAN_LIMIT_EXCEEDED",
    "INVALID_PROJECT",
    "PROJECT_PAUSED",
    "PROJECT_DELETED",
    "PROJECT_LOCKED",
    "REALTIME_NOT_AVAILABLE",
]

private let operatorMethods: [String: String] = [
    "in": "inValues()",
    "gt": "gt()",
    "gte": "gte()",
    "lt": "lt()",
    "lte": "lte()",
    "not": "neq() or isNotNull()",
    "contains": "like() or ilike()",
]

/// Filter entry accumulated by `QueryBuilder`.
struct QueryFilter: Sendable {
    let column: String
    let op: String
    let value: JSONValue
}

/// Include specification accepted by `TableClient` and `QueryBuilder`.
public enum IncludeSpec: Sendable {
    case relation(String)
    case relations([String])
    case nested([String: JSONValue])

    func toJSON() -> [String: JSONValue]? {
        switch self {
        case .relation(let name):
            return name.isEmpty ? nil : [name: .bool(true)]
        case .relations(let names):
            var dict: [String: JSONValue] = [:]
            for name in names where !name.isEmpty {
                dict[name] = .bool(true)
            }
            return dict.isEmpty ? nil : dict
        case .nested(let dict):
            return dict.isEmpty ? nil : dict
        }
    }
}

private func ensureJSONSendable(column: String, value: JSONValue) throws {
    switch value {
    case .double(let d) where d.isNaN || d.isInfinite:
        throw BackenlyError(
            "The filter on \"\(column)\" has a value JSON cannot send as it is (\(d)).",
            code: "VALIDATION_ERROR"
        )
    case .array(let arr):
        for item in arr {
            try ensureJSONSendable(column: column, value: item)
        }
    case .object(let obj):
        for v in obj.values {
            try ensureJSONSendable(column: column, value: v)
        }
    default:
        break
    }
}

/// Compile `QueryFilter` entries into Backenly's `where` dictionary with conflict guards.
func buildWhereClause(_ filters: [QueryFilter]) throws -> [String: JSONValue]? {
    if filters.isEmpty { return nil }

    var whereMap: [String: JSONValue] = [:]
    var comparedWhole: Set<String> = []

    func conflict(_ column: String, _ what: String, _ hint: String) -> BackenlyError {
        BackenlyError(
            "Two filters on \"\(column)\" cannot be sent together: \(what). \(hint)",
            code: "VALIDATION_ERROR"
        )
    }

    func compare(_ column: String, _ value: JSONValue) throws {
        try ensureJSONSendable(column: column, value: value)
        if whereMap[column] != nil {
            throw conflict(
                column,
                "eq() or isNull() with another filter",
                "For several values, use inValues()."
            )
        }
        comparedWhole.insert(column)
        whereMap[column] = value
    }

    func applyOp(
        _ column: String,
        _ key: String,
        _ operand: JSONValue,
        extra: [String: JSONValue] = [:]
    ) throws {
        try ensureJSONSendable(column: column, value: operand)
        if comparedWhole.contains(column) {
            throw conflict(
                column,
                "eq() or isNull() with another filter",
                "For several values, use inValues()."
            )
        }
        var operators = whereMap[column]?.objectValue ?? [:]
        if operators[key] != nil {
            throw conflict(
                column,
                "\(operatorMethods[key] ?? key) twice",
                "Keep one of them."
            )
        }
        operators[key] = operand
        for (k, v) in extra {
            operators[k] = v
        }
        whereMap[column] = .object(operators)
    }

    for flt in filters {
        switch flt.op {
        case "eq":
            try compare(flt.column, flt.value)
        case "isNull":
            try compare(flt.column, .null)
        case "in":
            try applyOp(flt.column, "in", flt.value)
        case "gt":
            try applyOp(flt.column, "gt", flt.value)
        case "gte":
            try applyOp(flt.column, "gte", flt.value)
        case "lt":
            try applyOp(flt.column, "lt", flt.value)
        case "lte":
            try applyOp(flt.column, "lte", flt.value)
        case "neq":
            try applyOp(flt.column, "not", flt.value)
        case "isNotNull":
            try applyOp(flt.column, "not", .null)
        case "like":
            try applyOp(flt.column, "contains", flt.value)
        case "ilike":
            try applyOp(flt.column, "contains", flt.value, extra: ["mode": .string("insensitive")])
        default:
            break
        }
    }

    return whereMap
}

/// Extract inner result from `{ "data": <result> }`.
func unwrapResult(_ response: JSONValue?) -> JSONValue? {
    guard let response else { return nil }
    if case .object(let dict) = response, let inner = dict["data"] {
        return inner
    }
    return response
}

/// Extract row array from `{ "data": { "data": [...] } }` or `{ "data": [...] }`.
func unwrapRows(_ response: JSONValue?) -> [[String: JSONValue]] {
    let result = unwrapResult(response)
    let raw: JSONValue?
    if case .object(let dict)? = result, let inner = dict["data"] {
        raw = inner
    } else {
        raw = result
    }
    guard case .array(let list)? = raw else { return [] }
    return list.compactMap { $0.objectValue }
}

/// Extract single row or row list from insert/update result.
func unwrapRowOrRows(_ response: JSONValue?) -> JSONValue? {
    let result = unwrapResult(response)
    if case .object(let dict)? = result, let inner = dict["data"] {
        return inner
    }
    return result
}

/// Decode JWT payload claims without verifying the signature.
func decodeJWTClaims(_ token: String?) -> [String: JSONValue]? {
    guard let token, !token.isEmpty else { return nil }
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var b64 = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let remainder = b64.count % 4
    if remainder > 0 {
        b64 += String(repeating: "=", count: 4 - remainder)
    }
    guard let data = Data(base64Encoded: b64),
          let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
        return nil
    }
    return decoded.objectValue
}

func buildAbsoluteURL(apiURL: String, url: String?) -> String {
    guard let url else { return "" }
    if url.hasPrefix("/"), !url.hasPrefix("//") {
        return "\(apiURL)\(url)"
    }
    return url
}

func namesOwnUserToken(_ headers: [String: String]?) -> Bool {
    guard let headers else { return false }
    return headers.keys.contains {
        let lower = $0.lowercased()
        return lower == "x-user-token" || lower == "authorization"
    }
}

func refusalCode(from data: Data) -> String? {
    guard !data.isEmpty,
          let parsed = try? JSONDecoder().decode(JSONValue.self, from: data) else {
        return nil
    }
    if let top = parsed["code"]?.stringValue {
        return top
    }
    return parsed["error"]?["code"]?.stringValue
}

func isFatalStreamError(_ event: StreamErrorEvent) -> Bool {
    if let code = event.code, fatalStreamCodes.contains(code) {
        return true
    }
    let lower = event.message.lowercased()
    return lower.contains("reached its limit")
        || lower.contains("api key")
        || lower.contains("unauthor")
}

func sseBackoffNanoseconds(attempt: Int) -> UInt64 {
    let baseSec = min(30.0, pow(2.0, Double(attempt)))
    let jittered = baseSec * (0.75 + Double.random(in: 0.0...0.5))
    return UInt64(jittered * 1_000_000_000)
}

func computeRealtimeFilter(
    dbTables: [String],
    hasPresenceSubs: Bool,
    hasBroadcastSubs: Bool
) -> String? {
    if hasPresenceSubs || hasBroadcastSubs { return nil }
    let unique = Set(dbTables)
    if unique.count == 1, let only = unique.first, only != "*" {
        return only
    }
    return nil
}

/// Encode multipart/form-data request bodies with zero external dependencies.
func encodeMultipartFormData(
    fields: [String: String],
    fileField: String,
    filename: String,
    fileData: Data,
    contentType: String
) -> (body: Data, contentTypeHeader: String) {
    let boundary = "----BackenlyBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    var body = Data()

    func append(_ string: String) {
        if let d = string.data(using: .utf8) {
            body.append(d)
        }
    }

    for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        append("\(value)\r\n")
    }

    let safeName = (filename as NSString).lastPathComponent
        .replacingOccurrences(of: "\"", with: "_")
    let finalName = safeName.isEmpty ? "file" : safeName

    append("--\(boundary)\r\n")
    append("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(finalName)\"\r\n")
    append("Content-Type: \(contentType)\r\n\r\n")
    body.append(fileData)
    append("\r\n")
    append("--\(boundary)--\r\n")

    return (body, "multipart/form-data; boundary=\(boundary)")
}

/// Incremental Server-Sent Events line parser.
struct SSEEventParser: Sendable {
    private var dataLines: [String] = []

    mutating func feedLine(_ rawLine: String) -> RealtimeEvent? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine

        if line.isEmpty {
            guard !dataLines.isEmpty else { return nil }
            let payload = dataLines.joined(separator: "\n")
            dataLines.removeAll(keepingCapacity: true)
            guard let data = payload.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let obj = parsed.objectValue else {
                return nil
            }
            return RealtimeEvent.from(json: obj)
        }

        if line.hasPrefix(":") {
            return nil
        }

        if line.hasPrefix("data:") {
            var value = String(line.dropFirst(5))
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
            dataLines.append(value)
        }

        return nil
    }
}
