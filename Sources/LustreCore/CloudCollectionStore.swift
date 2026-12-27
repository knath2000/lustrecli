import Foundation

public struct CloudWatchlistItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sourcePageURL: URL
    public var title: String
    public var provider: String
    public var thumbnailURL: URL?
    public var watched: Bool
    public var watchedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date
}

public struct CloudLibraryItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sourcePageURL: URL
    public var title: String
    public var provider: String
    public var thumbnailURL: URL?
    public var mediaKind: String
    public var completedAt: Date
    public var tags: [String]
    public var collection: String?
    public var favorite: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID, sourcePageURL: URL, title: String, provider: String, thumbnailURL: URL?, mediaKind: String, completedAt: Date, tags: [String], collection: String?, favorite: Bool, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.sourcePageURL = sourcePageURL
        self.title = title
        self.provider = provider
        self.thumbnailURL = thumbnailURL
        self.mediaKind = mediaKind
        self.completedAt = completedAt
        self.tags = tags
        self.collection = collection
        self.favorite = favorite
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct CloudCollectionMutation: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let kind: String
    public let sourcePageURL: URL
    public let payload: [String: JSONValue]
}

public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Int64), boolean(Bool), array([String]), null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .boolean(value) }
        else if let value = try? container.decode(Int64.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else { self = .array(try container.decode([String].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .boolean(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

public struct CloudCollectionSnapshot: Codable, Equatable, Sendable {
    public let watchlist: [CloudWatchlistItem]
    public let library: [CloudLibraryItem]
    public let cursor: Int64
    public let pendingChanges: Int
}

public struct CloudCollectionChange: Codable, Equatable, Sendable {
    public let sequence: Int64
    public let entityType: String
    public let entityID: UUID
    public let operation: String
    public let payload: Data

    public init(sequence: Int64, entityType: String, entityID: UUID, operation: String, payload: Data) {
        self.sequence = sequence
        self.entityType = entityType
        self.entityID = entityID
        self.operation = operation
        self.payload = payload
    }
}

public actor CloudCollectionStore {
    private let database: SQLiteDatabase
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: value) else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected an ISO-8601 timestamp.") }
            return date
        }
        return decoder
    }()

    public init(databaseURL: URL) throws {
        database = try SQLiteDatabase(url: databaseURL, schema: """
        CREATE TABLE IF NOT EXISTS cloud_collection_state (id INTEGER PRIMARY KEY CHECK (id = 1), cursor INTEGER NOT NULL DEFAULT 0);
        INSERT OR IGNORE INTO cloud_collection_state (id, cursor) VALUES (1, 0);
        CREATE TABLE IF NOT EXISTS cloud_watchlist_items (source_url TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS cloud_library_items (source_url TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS cloud_collection_outbox (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, source_url TEXT NOT NULL, payload BLOB NOT NULL, created_at REAL NOT NULL);
        """)
    }

    public func snapshot() throws -> CloudCollectionSnapshot {
        CloudCollectionSnapshot(
            watchlist: try rows(table: "cloud_watchlist_items", as: CloudWatchlistItem.self).sorted { $0.updatedAt > $1.updatedAt },
            library: try rows(table: "cloud_library_items", as: CloudLibraryItem.self).sorted { $0.completedAt > $1.completedAt },
            cursor: try cursor(),
            pendingChanges: try pendingCount()
        )
    }

    public func pendingMutations(limit: Int = 100) throws -> [CloudCollectionMutation] {
        try database.query(
            "SELECT payload FROM cloud_collection_outbox ORDER BY created_at ASC LIMIT ?",
            .integer(Int64(min(max(limit, 1), 100)))
        ) { try decoder.decode(CloudCollectionMutation.self, from: $0.blob(0)) }
    }

    public func saveWatchlist(_ item: CloudWatchlistItem, queue: Bool = true) throws {
        try upsert(item, sourceURL: item.sourcePageURL, table: "cloud_watchlist_items", updatedAt: item.updatedAt)
        if queue {
            try enqueue(kind: "watchlist_upsert", sourceURL: item.sourcePageURL, payload: [
                "title": .string(item.title), "provider": .string(item.provider),
                "thumbnailURL": item.thumbnailURL.map { .string($0.absoluteString) } ?? .null,
                "watched": .boolean(item.watched),
            ])
        }
    }

    public func removeWatchlist(sourceURL: URL, queue: Bool = true) throws {
        try remove(sourceURL: sourceURL, table: "cloud_watchlist_items")
        if queue { try enqueue(kind: "watchlist_delete", sourceURL: sourceURL, payload: [:]) }
    }

    public func saveLibrary(_ item: CloudLibraryItem, jobID: UUID, displayFilename: String?, byteCount: Int64?, queue: Bool = true) throws {
        try upsert(item, sourceURL: item.sourcePageURL, table: "cloud_library_items", updatedAt: item.updatedAt)
        if queue {
            try enqueue(kind: "library_upsert", sourceURL: item.sourcePageURL, payload: [
                "jobID": .string(jobID.uuidString.lowercased()), "title": .string(item.title),
                "provider": .string(item.provider), "thumbnailURL": item.thumbnailURL.map { .string($0.absoluteString) } ?? .null,
                "mediaKind": .string(item.mediaKind), "completedAt": .string(ISO8601DateFormatter().string(from: item.completedAt)),
                "displayFilename": displayFilename.map(JSONValue.string) ?? .null,
                "byteCount": byteCount.map(JSONValue.number) ?? .null,
            ])
        }
    }

    public func organizeLibrary(sourceURL: URL, tags: [String], collection: String?, favorite: Bool) throws {
        guard var item: CloudLibraryItem = try row(sourceURL: sourceURL, table: "cloud_library_items") else { return }
        item.tags = tags
        item.collection = collection
        item.favorite = favorite
        item.updatedAt = .now
        try upsert(item, sourceURL: sourceURL, table: "cloud_library_items", updatedAt: item.updatedAt)
        try enqueue(kind: "library_organize", sourceURL: sourceURL, payload: [
            "tags": .array(tags), "collection": collection.map(JSONValue.string) ?? .null, "favorite": .boolean(favorite),
        ])
    }

    public func removeLibrary(sourceURL: URL, queue: Bool = true) throws {
        try remove(sourceURL: sourceURL, table: "cloud_library_items")
        if queue { try enqueue(kind: "library_delete", sourceURL: sourceURL, payload: [:]) }
    }

    public func apply(changes: [CloudCollectionChange], acknowledgedMutationIDs: [UUID], cursor: Int64) throws {
        try database.transaction {
            for change in changes {
                let sourceURL = try decoder.decode(ChangeSource.self, from: change.payload).sourcePageURL
                if change.entityType == "watchlist" {
                    if change.operation == "delete" { try remove(sourceURL: sourceURL, table: "cloud_watchlist_items") }
                    else { try upsert(try decoder.decode(CloudWatchlistItem.self, from: change.payload), sourceURL: sourceURL, table: "cloud_watchlist_items", updatedAt: .now) }
                } else if change.operation == "delete" {
                    try remove(sourceURL: sourceURL, table: "cloud_library_items")
                } else {
                    try upsert(try decoder.decode(CloudLibraryItem.self, from: change.payload), sourceURL: sourceURL, table: "cloud_library_items", updatedAt: .now)
                }
            }
            for id in acknowledgedMutationIDs { try deleteMutation(id) }
            try database.execute("UPDATE cloud_collection_state SET cursor = ? WHERE id = 1", .integer(cursor))
        }
    }

    private struct ChangeSource: Decodable { let sourcePageURL: URL }

    private func enqueue(kind: String, sourceURL: URL, payload: [String: JSONValue]) throws {
        let mutation = CloudCollectionMutation(id: UUID(), kind: kind, sourcePageURL: sourceURL, payload: payload)
        try database.execute(
            "INSERT INTO cloud_collection_outbox (id, kind, source_url, payload, created_at) VALUES (?, ?, ?, ?, ?)",
            .text(mutation.id.uuidString.lowercased()), .text(kind), .text(sourceURL.absoluteString),
            .blob(try encoder.encode(mutation)), .real(Date.now.timeIntervalSince1970)
        )
    }

    private func upsert<T: Encodable>(_ value: T, sourceURL: URL, table: String, updatedAt: Date) throws {
        try database.execute(
            "INSERT INTO \(table) (source_url, payload, updated_at) VALUES (?, ?, ?) ON CONFLICT(source_url) DO UPDATE SET payload=excluded.payload, updated_at=excluded.updated_at",
            .text(sourceURL.absoluteString), .blob(try encoder.encode(value)), .real(updatedAt.timeIntervalSince1970)
        )
    }

    private func row<T: Decodable>(sourceURL: URL, table: String) throws -> T? {
        try database.query("SELECT payload FROM \(table) WHERE source_url = ?", .text(sourceURL.absoluteString)) {
            try decoder.decode(T.self, from: $0.blob(0))
        }.first
    }

    private func rows<T: Decodable>(table: String, as: T.Type) throws -> [T] {
        try database.query("SELECT payload FROM \(table)") { try decoder.decode(T.self, from: $0.blob(0)) }
    }

    private func remove(sourceURL: URL, table: String) throws {
        try database.execute("DELETE FROM \(table) WHERE source_url = ?", .text(sourceURL.absoluteString))
    }

    private func deleteMutation(_ id: UUID) throws {
        try database.execute("DELETE FROM cloud_collection_outbox WHERE id = ?", .text(id.uuidString.lowercased()))
    }

    private func cursor() throws -> Int64 {
        try database.query("SELECT cursor FROM cloud_collection_state WHERE id = 1") { $0.integer(0) }.first ?? 0
    }

    private func pendingCount() throws -> Int {
        Int(try database.query("SELECT COUNT(*) FROM cloud_collection_outbox") { $0.integer(0) }.first ?? 0)
    }
}
