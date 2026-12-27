import Foundation

/// Closure wiring table-level realtime subscriptions.
public typealias TableSubscribeHandler = @Sendable (
    _ table: String,
    _ callback: @escaping @Sendable (RealtimeEvent) -> Void
) async -> @Sendable () async -> Void

/// Table-level CRUD, pagination, typed Codable decoding, and realtime subscription interface.
public struct TableClient: Sendable {
    private let transport: BackenlyTransport
    private let tableName: String
    private let subscribeHandler: TableSubscribeHandler?

    public init(
        transport: BackenlyTransport,
        tableName: String,
        subscribeHandler: TableSubscribeHandler? = nil
    ) {
        self.transport = transport
        self.tableName = tableName
        self.subscribeHandler = subscribeHandler
    }

    /// Return one page of records (up to `limit`, default 100, max 1000).
    public func list(
        where whereClause: [String: JSONValue]? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        orderBy: String? = nil,
        order: String = "asc",
        include: IncludeSpec? = nil
    ) async throws -> [[String: JSONValue]] {
        var payload: [String: JSONValue] = ["table": .string(tableName)]
        if let whereClause { payload["where"] = .object(whereClause) }
        if let orderBy, !orderBy.isEmpty {
            payload["orderBy"] = .object([orderBy: .string(order)])
        }
        if let limit { payload["limit"] = .int(limit) }
        if let offset { payload["offset"] = .int(offset) }
        if let inc = include?.toJSON() { payload["include"] = .object(inc) }

        let response = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/database/query",
            method: "POST",
            jsonBody: .object(payload)
        )
        return unwrapRows(response)
    }

    /// Typed `Decodable` convenience overload for `list(...)`.
    public func list<Row: Decodable & Sendable>(
        as type: Row.Type = Row.self,
        where whereClause: [String: JSONValue]? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        orderBy: String? = nil,
        order: String = "asc",
        include: IncludeSpec? = nil
    ) async throws -> [Row] {
        let rows = try await list(
            where: whereClause,
            limit: limit,
            offset: offset,
            orderBy: orderBy,
            order: order,
            include: include
        )
        return try rows.map { try JSONValue.object($0).decode(as: Row.self) }
    }

    /// Insert one record (`[String: JSONValue]`) or batch (`JSONValue.array`) and return the inserted row(s).
    public func create(_ data: JSONValue) async throws -> JSONValue {
        let response = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/database/insert",
            method: "POST",
            jsonBody: .object(["table": .string(tableName), "data": data])
        )
        return unwrapRowOrRows(response) ?? .null
    }

    /// Typed `Encodable` -> `Decodable` convenience overload for `create(...)`.
    public func create<Input: Encodable, Output: Decodable>(
        _ data: Input,
        returning type: Output.Type = Output.self
    ) async throws -> Output {
        let jsonInput = try JSONValue.from(data)
        let result = try await create(jsonInput)
        return try result.decode(as: Output.self)
    }

    /// Fetch a single record by `id`, or `nil` if not found.
    public func get(
        _ id: String,
        include: IncludeSpec? = nil
    ) async throws -> [String: JSONValue]? {
        var payload: [String: JSONValue] = [
            "table": .string(tableName),
            "where": .object(["id": .string(id)]),
            "limit": .int(1),
        ]
        if let inc = include?.toJSON() { payload["include"] = .object(inc) }

        let response = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/database/query",
            method: "POST",
            jsonBody: .object(payload)
        )
        return unwrapRows(response).first
    }

    /// Typed `Decodable` convenience overload for `get(...)`.
    public func get<Row: Decodable>(
        _ id: String,
        as type: Row.Type = Row.self,
        include: IncludeSpec? = nil
    ) async throws -> Row? {
        guard let row = try await get(id, include: include) else { return nil }
        return try JSONValue.object(row).decode(as: Row.self)
    }

    /// Update a single record by `id` and return the updated row.
    public func update(
        _ id: String,
        data: [String: JSONValue]
    ) async throws -> JSONValue {
        let response = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/database/update",
            method: "POST",
            jsonBody: .object([
                "table": .string(tableName),
                "data": .object(data),
                "where": .object(["id": .string(id)]),
            ])
        )
        return unwrapRowOrRows(response) ?? .null
    }

    /// Typed `Encodable` -> `Decodable` convenience overload for `update(...)`.
    public func update<Input: Encodable, Output: Decodable>(
        _ id: String,
        data: Input,
        returning type: Output.Type = Output.self
    ) async throws -> Output {
        guard let obj = try JSONValue.from(data).objectValue else {
            throw BackenlyError("Update payload must encode to a JSON object.", code: "VALIDATION_ERROR")
        }
        let result = try await update(id, data: obj)
        return try result.decode(as: Output.self)
    }

    /// Delete a single record by `id`.
    public func delete(_ id: String) async throws -> [String: JSONValue] {
        let response = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/database/delete",
            method: "POST",
            jsonBody: .object([
                "table": .string(tableName),
                "where": .object(["id": .string(id)]),
            ])
        )
        return unwrapResult(response)?.objectValue ?? [:]
    }

    /// Count matching records.
    public func count(where whereClause: [String: JSONValue]? = nil) async throws -> Int {
        var payload: [String: JSONValue] = [
            "table": .string(tableName),
            "limit": .int(1),
        ]
        if let whereClause { payload["where"] = .object(whereClause) }

        let response = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/database/query",
            method: "POST",
            jsonBody: .object(payload)
        )
        if let topCount = response?["count"]?.intValue {
            return topCount
        }
        if let dataCount = response?["data"]?["count"]?.intValue {
            return dataCount
        }
        if let firstCount = response?["data"]?.arrayValue?.first?["count"]?.intValue {
            return firstCount
        }
        return 0
    }

    /// Return one page of records with `total`, `hasMore`, and `nextCursor` metadata.
    public func page(
        where whereClause: [String: JSONValue]? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        orderBy: String? = nil,
        order: String = "asc",
        include: IncludeSpec? = nil,
        page: Int? = nil,
        cursor: String? = nil,
        cursorColumn: String? = nil
    ) async throws -> TablePage<[String: JSONValue]> {
        var payload: [String: JSONValue] = ["table": .string(tableName)]
        if let whereClause { payload["where"] = .object(whereClause) }
        if let orderBy, !orderBy.isEmpty {
            payload["orderBy"] = .object([orderBy: .string(order)])
        }
        if let limit { payload["limit"] = .int(limit) }
        if let offset { payload["offset"] = .int(offset) }
        if let page { payload["page"] = .int(page) }
        if let cursor { payload["cursor"] = .string(cursor) }
        if let cursorColumn { payload["cursorColumn"] = .string(cursorColumn) }
        if let inc = include?.toJSON() { payload["include"] = .object(inc) }

        let response = try await transport.requestJSON(
            "/api/v1/\(transport.projectId)/database/query",
            method: "POST",
            jsonBody: .object(payload)
        )
        let data = unwrapRows(response)
        let meta = response?["meta"]?.objectValue ?? [:]

        return TablePage(
            data: data,
            total: meta["total"]?.intValue ?? data.count,
            hasMore: meta["hasMore"]?.boolValue ?? false,
            limit: meta["limit"]?.intValue ?? data.count,
            page: meta["page"]?.intValue,
            nextCursor: meta["nextCursor"]?.stringValue
        )
    }

    /// Read every matching record page-by-page using cursor pagination.
    public func listAll(
        where whereClause: [String: JSONValue]? = nil,
        include: IncludeSpec? = nil,
        cursorColumn: String = "id",
        max maxRows: Int = 10_000
    ) async throws -> [[String: JSONValue]] {
        var rows: [[String: JSONValue]] = []
        var currentCursor: String?

        while true {
            let next = try await page(
                where: whereClause,
                limit: BackenlyLimits.listAllPageSize,
                orderBy: cursorColumn,
                include: include,
                cursor: currentCursor,
                cursorColumn: cursorColumn
            )

            if next.total > maxRows || rows.count + next.data.count > maxRows {
                let seen = max(next.total, rows.count + next.data.count)
                throw BackenlyError(
                    "\(seen) records of \"\(tableName)\" match, more than listAll() returns at once (\(maxRows)). " +
                        "Filter with where, pass a larger max, or read page by page with page().",
                    code: "RESULT_TOO_LARGE"
                )
            }

            rows.append(contentsOf: next.data)
            if !next.hasMore { return rows }

            guard let nextCursor = next.nextCursor, !nextCursor.isEmpty else {
                throw BackenlyError(
                    "listAll() read \(rows.count) records of \"\(tableName)\" and could not go on: " +
                        "the server did not say where the next page starts. \"\(cursorColumn)\" must be a " +
                        "column whose values are unique and never empty, such as id.",
                    code: "PAGING_UNAVAILABLE"
                )
            }
            currentCursor = nextCursor
        }
    }

    /// Return a fluent `QueryBuilder` for complex queries and ranged mutations.
    public func query() -> QueryBuilder {
        QueryBuilder(transport: transport, table: tableName)
    }

    /// Subscribe to live DB change events on this table.
    public func subscribe(
        _ callback: @escaping @Sendable (RealtimeEvent) -> Void
    ) async -> (@Sendable () async -> Void) {
        guard let subscribeHandler else {
            return {}
        }
        return await subscribeHandler(tableName, callback)
    }
}

/// Fluent chainable query builder for `/database/*` endpoints.
public struct QueryBuilder: Sendable {
    private let transport: BackenlyTransport
    private let tableName: String

    private var selectColumns: [String]?
    private var filters: [QueryFilter] = []
    private var includeSpec: [String: JSONValue]?
    private var limitCount: Int?
    private var offsetCount: Int = 0
    private var orderByColumn: String?
    private var orderDirection: String = "asc"
    private var operation: String = "select"
    private var insertData: JSONValue?
    private var updateData: [String: JSONValue]?

    public init(transport: BackenlyTransport, table: String) {
        self.transport = transport
        self.tableName = table
    }

    public func select(_ columns: String = "*") -> QueryBuilder {
        var copy = self
        if columns == "*" {
            copy.selectColumns = nil
        } else {
            let cols = columns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            copy.selectColumns = cols.isEmpty ? nil : cols
        }
        copy.operation = "select"
        return copy
    }

    public func insert(_ data: JSONValue) -> QueryBuilder {
        var copy = self
        copy.operation = "insert"
        copy.insertData = data
        return copy
    }

    public func update(_ data: [String: JSONValue]) -> QueryBuilder {
        var copy = self
        copy.operation = "update"
        copy.updateData = data
        return copy
    }

    public func delete() -> QueryBuilder {
        var copy = self
        copy.operation = "delete"
        return copy
    }

    private func appending(_ column: String, _ op: String, _ value: JSONValue) -> QueryBuilder {
        var copy = self
        copy.filters.append(QueryFilter(column: column, op: op, value: value))
        return copy
    }

    public func eq(_ column: String, _ value: JSONValue) -> QueryBuilder { appending(column, "eq", value) }
    public func neq(_ column: String, _ value: JSONValue) -> QueryBuilder { appending(column, "neq", value) }
    public func gt(_ column: String, _ value: JSONValue) -> QueryBuilder { appending(column, "gt", value) }
    public func gte(_ column: String, _ value: JSONValue) -> QueryBuilder { appending(column, "gte", value) }
    public func lt(_ column: String, _ value: JSONValue) -> QueryBuilder { appending(column, "lt", value) }
    public func lte(_ column: String, _ value: JSONValue) -> QueryBuilder { appending(column, "lte", value) }
    public func like(_ column: String, _ pattern: String) -> QueryBuilder { appending(column, "like", .string(pattern)) }
    public func ilike(_ column: String, _ pattern: String) -> QueryBuilder { appending(column, "ilike", .string(pattern)) }
    public func inValues(_ column: String, _ values: [JSONValue]) -> QueryBuilder { appending(column, "in", .array(values)) }
    public func isNull(_ column: String) -> QueryBuilder { appending(column, "isNull", .null) }
    public func isNotNull(_ column: String) -> QueryBuilder { appending(column, "isNotNull", .null) }
    public func search(_ column: String, _ term: String) -> QueryBuilder { appending(column, "ilike", .string("%\(term)%")) }

    public func include(_ relations: IncludeSpec...) -> QueryBuilder {
        var copy = self
        for rel in relations {
            if let spec = rel.toJSON() {
                var merged = copy.includeSpec ?? [:]
                for (k, v) in spec { merged[k] = v }
                copy.includeSpec = merged
            }
        }
        return copy
    }

    public func limit(_ count: Int) -> QueryBuilder {
        var copy = self
        copy.limitCount = count
        return copy
    }

    public func offset(_ count: Int) -> QueryBuilder {
        var copy = self
        copy.offsetCount = count
        return copy
    }

    public func order(_ column: String, ascending: Bool = true) -> QueryBuilder {
        var copy = self
        copy.orderByColumn = column
        copy.orderDirection = ascending ? "asc" : "desc"
        return copy
    }

    /// Execute the built query and return the route's inner result object.
    public func execute() async throws -> [String: JSONValue] {
        let projectId = transport.projectId
        let endpoint: String
        var payload: [String: JSONValue]

        switch operation {
        case "select":
            endpoint = "/api/v1/\(projectId)/database/query"
            payload = [
                "table": .string(tableName),
                "offset": .int(offsetCount),
            ]
            if let selectColumns {
                payload["select"] = .array(selectColumns.map { .string($0) })
            }
            if let whereMap = try buildWhereClause(filters) {
                payload["where"] = .object(whereMap)
            }
            if let orderByColumn {
                payload["orderBy"] = .object([orderByColumn: .string(orderDirection)])
            }
            if let limitCount {
                payload["limit"] = .int(limitCount)
            }
            if let includeSpec {
                payload["include"] = .object(includeSpec)
            }
        case "insert":
            endpoint = "/api/v1/\(projectId)/database/insert"
            payload = [
                "table": .string(tableName),
                "data": insertData ?? .null,
            ]
        case "update":
            endpoint = "/api/v1/\(projectId)/database/update"
            payload = [
                "table": .string(tableName),
                "data": .object(updateData ?? [:]),
            ]
            if let whereMap = try buildWhereClause(filters) {
                payload["where"] = .object(whereMap)
            }
        case "delete":
            endpoint = "/api/v1/\(projectId)/database/delete"
            payload = ["table": .string(tableName)]
            if let whereMap = try buildWhereClause(filters) {
                payload["where"] = .object(whereMap)
            }
        default:
            throw BackenlyError("Invalid operation: \(operation)", code: "VALIDATION_ERROR")
        }

        let response = try await transport.requestJSON(
            endpoint,
            method: "POST",
            jsonBody: .object(payload)
        )
        return unwrapResult(response)?.objectValue ?? [:]
    }
}
