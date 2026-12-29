import Foundation
import SQLite3
import XPinCore

/// The index is sufficient for the sidebar and the quit prompt. No IPs, serial
/// numbers, pairing data, or application catalogs are written to the database.
struct RecordingHeader: Codable, Sendable {
    let id: UUID
    let metadata: RecordingMetadata
    let platform: DevicePlatform
    let transport: String?
    let date: Date
    let duration: Double
    let state: RecordingTimeline.ExportState
    let edits: [IndexSet]
    let exported: RecordingTimeline.ExportState?
    var count: Int { state.count - state.excluded.count }
}

/// All SQLite work is serialized, including reads after edits and deletes after resets.
/// A transaction commits the new raw tail and its editing state together.
final class RecordingStore: @unchecked Sendable {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/XPinPerfTest/Recordings", isDirectory: true)
    }
    private let queue = DispatchQueue(label: "XPinPerfTest.records", qos: .utility)
    private let db: OpaquePointer
    let directoryURL: URL

    init(directory: URL) throws {
        directoryURL = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("history-v1.sqlite")
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw CocoaError(.fileWriteUnknown)
        }
        db = handle
        sqlite3_busy_timeout(db, 2000)
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA secure_delete=ON")
        try execute("CREATE TABLE IF NOT EXISTS records (id TEXT PRIMARY KEY, header BLOB NOT NULL)")
        try execute("""
            CREATE TABLE IF NOT EXISTS samples (
              id TEXT REFERENCES records(id) ON DELETE CASCADE, seq INTEGER, data BLOB NOT NULL,
              PRIMARY KEY(id,seq)) WITHOUT ROWID
            """)
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String, id: UUID? = nil, data: Data? = nil,
                         row: ((OpaquePointer) throws -> Void)? = nil) throws {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &pointer, nil) == SQLITE_OK, let statement = pointer
        else { throw failure }
        defer { sqlite3_finalize(statement) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let id, sqlite3_bind_text(statement, 1, id.uuidString, -1, copy) != SQLITE_OK { throw failure }
        if let data {
            let result = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), copy) }
            guard result == SQLITE_OK else { throw failure }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row?(statement)
            case SQLITE_DONE: return
            default: throw failure
            }
        }
    }

    private var failure: NSError {
        NSError(domain: "RecordingStore", code: Int(sqlite3_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }

    private func decode<T: Decodable>(_ statement: OpaquePointer) throws -> T {
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard let bytes = sqlite3_column_blob(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
        return try PropertyListDecoder().decode(T.self, from: Data(bytes: bytes, count: count))
    }

    func headers() throws -> [RecordingHeader] {
        try queue.sync {
            var list: [RecordingHeader] = []
            try execute("SELECT header,id FROM records") { row in
                let header: RecordingHeader = try self.decode(row)
                guard let key = sqlite3_column_text(row, 1), String(cString: key) == header.id.uuidString else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                list.append(header)
            }
            return list
        }
    }

    func save(_ header: RecordingHeader, samples: [Sample],
              completion: @escaping @MainActor @Sendable (String?) -> Void) {
        queue.async { [self] in
            do {
                let encoder = PropertyListEncoder()
                try execute("BEGIN IMMEDIATE")
                try execute("INSERT INTO records VALUES(?1,?2) ON CONFLICT(id) DO UPDATE SET header=excluded.header",
                            id: header.id, data: encoder.encode(header))
                var start = 0
                try execute("SELECT IFNULL(MAX(seq)+1,0) FROM samples WHERE id=?1", id: header.id) {
                    start = Int(sqlite3_column_int64($0, 0))
                }
                guard start <= samples.count, header.state.count == samples.count else {
                    throw CocoaError(.fileWriteUnknown)
                }
                for index in start..<samples.count {
                    try execute("INSERT INTO samples VALUES(?1,\(index),?2)", id: header.id,
                                data: encoder.encode(samples[index]))
                }
                try execute("COMMIT")
                Task { @MainActor in completion(nil) }
            } catch {
                try? execute("ROLLBACK")
                let message = error.localizedDescription
                Task { @MainActor in completion(message) }
            }
        }
    }

    func load(_ header: RecordingHeader) async throws -> RecordingTimeline {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    var timeline = RecordingTimeline(dualCell: header.state.dualCell)
                    try execute("SELECT data FROM samples WHERE id=?1 ORDER BY seq", id: header.id) {
                        timeline.append(try self.decode($0))
                    }
                    if !header.edits.isEmpty { try timeline.restoreEdits(header.edits) }
                    guard timeline.exportState == header.state else { throw CocoaError(.fileReadCorruptFile) }
                    continuation.resume(returning: timeline)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func remove(_ id: UUID) throws {
        try queue.sync { try execute("DELETE FROM records WHERE id=?1", id: id) }
        do { try ThermalRecord.remove(in: directoryURL, id: id) }
        catch { NSLog("性能记录已删除，未能清理关联热像 %@", error.localizedDescription) }
    }

    func flush() { queue.sync {} }
}
