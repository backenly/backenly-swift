import Foundation

/// End-user account returned by authentication endpoints.
public struct BackenlyUser: Codable, Sendable, Equatable {
    public let id: String
    public let email: String
    public let name: String?
    public let createdAt: String?

    public init(id: String, email: String, name: String? = nil, createdAt: String? = nil) {
        self.id = id
        self.email = email
        self.name = name
        self.createdAt = createdAt
    }
}

/// Response returned by sign-in, OTP verify, magic-link verify, and password reset.
public struct AuthResponse: Codable, Sendable, Equatable {
    public let token: String
    public let user: BackenlyUser
}

/// Response returned by `signUp`.
public struct SignUpResponse: Codable, Sendable, Equatable {
    public let token: String?
    public let user: BackenlyUser
    public let emailVerificationRequired: Bool?
    public let message: String?
}

/// Account returned by server-side `AdminAuthModule`.
public struct AdminUser: Codable, Sendable, Equatable {
    public let id: String
    public let email: String
    public let name: String?
    public let role: String?
    public let emailVerified: Bool?
    public let blocked: Bool
    public let provider: String
    public let metadata: [String: JSONValue]
    public let createdAt: String?
    public let updatedAt: String?
    public let lastSignInAt: String?
}

/// Paginated list of accounts returned by `AdminAuthModule.listUsers`.
public struct AdminUserList: Codable, Sendable, Equatable {
    public let users: [AdminUser]
    public let page: Int
    public let perPage: Int
    public let total: Int
}

/// Active end-user session metadata.
public struct EndUserSession: Codable, Sendable, Equatable {
    public let id: String
    public let createdAt: String
    public let authTime: String
    public let amr: [[String: JSONValue]]
    public let refreshedAt: String?
    public let notAfter: String
    public let userAgent: String?
    public let ip: String?
    public let current: Bool?
}

/// Paginated page of rows returned by `TableClient.page`.
public struct TablePage<Row: Sendable>: Sendable {
    public let data: [Row]
    public let total: Int
    public let hasMore: Bool
    public let limit: Int
    public let page: Int?
    public let nextCursor: String?

    public init(
        data: [Row],
        total: Int,
        hasMore: Bool,
        limit: Int,
        page: Int? = nil,
        nextCursor: String? = nil
    ) {
        self.data = data
        self.total = total
        self.hasMore = hasMore
        self.limit = limit
        self.page = page
        self.nextCursor = nextCursor
    }
}

/// Result returned after uploading a file to storage.
public struct StorageUploadResponse: Codable, Sendable, Equatable {
    public let url: String
    public let path: String
    public let size: Int
    public let id: String
    public let name: String?
    public let contentType: String?
}

/// Signed download URL metadata.
public struct SignedURL: Codable, Sendable, Equatable {
    public let fileId: String
    public let path: String
    public let signedUrl: String
    public let expiresAt: String?
}

/// Batch signed URL entry (either a valid URL or an error message).
public struct BatchSignedURLEntry: Sendable, Equatable {
    public let fileId: String?
    public let path: String?
    public let signedUrl: String?
    public let expiresAt: String?
    public let error: String?
}

/// Presigned upload descriptor returned by `StorageModule.createSignedUploadURL`.
public struct SignedUpload: Codable, Sendable, Equatable {
    public let uploadUrl: String
    public let fileId: String
    public let expiresAt: String
    public let method: String
    public let maxBytes: Int
    public let name: String
    public let headers: [String: String]?
    public let fields: [String: String]?
}

/// Online user entry returned by `PresenceModule.list`.
public struct PresenceUser: Codable, Sendable, Equatable {
    public let userId: String
    public let metadata: [String: JSONValue]
    public let joinedAt: String
    public let lastSeen: String
}

/// Database change payload emitted on realtime streams.
public struct DBChangeEvent: Sendable, Equatable {
    public let type: String
    public let table: String
    public let data: [String: JSONValue]?
    public let old: [String: JSONValue]?
    public let truncated: Bool
    public let oldTruncated: Bool
    public let timestamp: Int?

    public init(
        type: String,
        table: String,
        data: [String: JSONValue]? = nil,
        old: [String: JSONValue]? = nil,
        truncated: Bool = false,
        oldTruncated: Bool = false,
        timestamp: Int? = nil
    ) {
        self.type = type
        self.table = table
        self.data = data
        self.old = old
        self.truncated = truncated
        self.oldTruncated = oldTruncated
        self.timestamp = timestamp
    }
}

/// Stream handshake frame emitted when an SSE connection opens.
public struct ConnectedEvent: Sendable, Equatable {
    public let projectId: String
    public let channel: String
    public let timestamp: Int?
}

/// Stream error frame emitted when the server reports an SSE error.
public struct StreamErrorEvent: Sendable, Equatable {
    public let message: String
    public let code: String?
    public let timestamp: Int?
}

/// Presence event emitted on `join`, `leave`, or `update`.
public struct PresenceEvent: Sendable, Equatable {
    public let event: String
    public let userId: String
    public let metadata: [String: JSONValue]?
    public let timestamp: Int?
}

/// Ephemeral broadcast event received on a channel.
public struct BroadcastEvent: Sendable, Equatable {
    public let channel: String
    public let payload: [String: JSONValue]
    public let timestamp: Int
}

/// Union of all events delivered over the Backenly realtime SSE stream.
public enum RealtimeEvent: Sendable, Equatable {
    case dbChange(DBChangeEvent)
    case connected(ConnectedEvent)
    case error(StreamErrorEvent)
    case presence(PresenceEvent)
    case broadcast(BroadcastEvent)

    public var type: String {
        switch self {
        case .dbChange(let evt): return evt.type
        case .connected: return "connected"
        case .error: return "error"
        case .presence: return "presence"
        case .broadcast: return "broadcast"
        }
    }

    public static func from(json: [String: JSONValue]) -> RealtimeEvent {
        let type = json["type"]?.stringValue ?? ""
        switch type {
        case "insert", "update", "delete":
            return .dbChange(DBChangeEvent(
                type: type,
                table: json["table"]?.stringValue ?? "",
                data: json["data"]?.objectValue,
                old: json["old"]?.objectValue,
                truncated: json["truncated"]?.boolValue ?? false,
                oldTruncated: json["oldTruncated"]?.boolValue ?? false,
                timestamp: json["timestamp"]?.intValue
            ))
        case "connected":
            return .connected(ConnectedEvent(
                projectId: json["projectId"]?.stringValue ?? "",
                channel: json["channel"]?.stringValue ?? "",
                timestamp: json["timestamp"]?.intValue
            ))
        case "error":
            return .error(StreamErrorEvent(
                message: json["message"]?.stringValue ?? "",
                code: json["code"]?.stringValue,
                timestamp: json["timestamp"]?.intValue
            ))
        case "presence":
            return .presence(PresenceEvent(
                event: json["event"]?.stringValue ?? "",
                userId: json["userId"]?.stringValue ?? "",
                metadata: json["metadata"]?.objectValue,
                timestamp: json["timestamp"]?.intValue
            ))
        case "broadcast":
            return .broadcast(BroadcastEvent(
                channel: json["channel"]?.stringValue ?? "",
                payload: json["payload"]?.objectValue ?? [:],
                timestamp: json["timestamp"]?.intValue ?? 0
            ))
        default:
            return .error(StreamErrorEvent(message: "Unknown event type: \(type)", code: nil, timestamp: nil))
        }
    }
}
