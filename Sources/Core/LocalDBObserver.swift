import Darwin
import Foundation
import SQLite3

public struct LocalDBRow: Sendable, Equatable {
    public var conversationId: String
    public var title: String
    public var status: String
    public var notFullyIdle: Bool
    public var killed: Bool
    public var nestingDepth: Int
    public var parentConversationId: String
    public var appDataDir: String
    public var workspaceURIsJSON: String
    public var lastModifiedTime: TimeInterval?

    public init(
        conversationId: String,
        title: String = "",
        status: String = "CASCADE_RUN_STATUS_IDLE",
        notFullyIdle: Bool = false,
        killed: Bool = false,
        nestingDepth: Int = 0,
        parentConversationId: String = "",
        appDataDir: String = "antigravity",
        workspaceURIsJSON: String = "",
        lastModifiedTime: TimeInterval? = nil
    ) {
        self.conversationId = conversationId
        self.title = title
        self.status = status
        self.notFullyIdle = notFullyIdle
        self.killed = killed
        self.nestingDepth = nestingDepth
        self.parentConversationId = parentConversationId
        self.appDataDir = appDataDir
        self.workspaceURIsJSON = workspaceURIsJSON
        self.lastModifiedTime = lastModifiedTime
    }

    public var isSubagent: Bool {
        nestingDepth > 0 || !parentConversationId.isEmpty
    }

    public var isCLI: Bool {
        appDataDir == "antigravity-cli"
    }

    public var isApp: Bool {
        appDataDir == "antigravity"
    }

    public var isRunningStatus: Bool {
        status == "CASCADE_RUN_STATUS_RUNNING"
    }

    public var isIdleStatus: Bool {
        status == "CASCADE_RUN_STATUS_IDLE"
    }

    public var hasAnomalousState: Bool {
        (isRunningStatus && !notFullyIdle && !killed) || (!isRunningStatus && !isIdleStatus && !status.isEmpty)
    }
}

public struct LocalDBSnapshot: Sendable, Equatable {
    public var readSequence: UInt64
    public var observedAt: TimeInterval
    public var monotonicObservedAt: TimeInterval
    /// True only when this snapshot came from a fresh completed SQLite read transaction.
    public var isIndependentRead: Bool
    public var hasStateColumns: Bool
    public var hasTitleColumn: Bool
    public var rowsById: [String: LocalDBRow]
    public var queriedIds: Set<String>
    public var activeTopLevelAppIds: Set<String>

    public init(
        readSequence: UInt64,
        observedAt: TimeInterval,
        monotonicObservedAt: TimeInterval,
        isIndependentRead: Bool,
        hasStateColumns: Bool,
        hasTitleColumn: Bool,
        rowsById: [String: LocalDBRow],
        queriedIds: Set<String>,
        activeTopLevelAppIds: Set<String>
    ) {
        self.readSequence = readSequence
        self.observedAt = observedAt
        self.monotonicObservedAt = monotonicObservedAt
        self.isIndependentRead = isIndependentRead
        self.hasStateColumns = hasStateColumns
        self.hasTitleColumn = hasTitleColumn
        self.rowsById = rowsById
        self.queriedIds = queriedIds
        self.activeTopLevelAppIds = activeTopLevelAppIds
    }
}

public enum DBObservationState: Sendable, Equatable {
    case available(LocalDBSnapshot)
    case unavailable(String)
    case unsupported(String)
}

/// Strictly read-only, single-queue-owned SQLite observer for `conversation_summaries.db`.
/// Uses `file:<path>?mode=ro` (live WAL-consistent read-only, never writes/checkpoints/creates indexes).
public final class LocalDBObserver {
    private struct FileIdentity: Equatable {
        var dev: dev_t
        var ino: ino_t
    }

    private struct SchemaCapabilities {
        var hasStateColumns: Bool
        var hasTitleColumn: Bool
        var hasNestingDepth: Bool
        var hasParentId: Bool
        var hasAppDataDir: Bool
        var hasWorkspaceURIs: Bool
        var hasLastModifiedTime: Bool
    }

    private let configuredPath: String?
    private var db: OpaquePointer?
    private var currentIdentity: FileIdentity?
    private var schema: SchemaCapabilities?
    private var lastDataVersion: Int64?
    private var lastSnapshot: LocalDBSnapshot?
    private var readSequence: UInt64 = 0

    private static let requiredStateColumns: Set<String> = [
        "conversation_id", "status", "not_fully_idle", "killed",
    ]

    public init(dbPath: String? = nil) {
        self.configuredPath = Self.resolveDBPath(explicitPath: dbPath)
    }

    deinit {
        closeConnection()
    }

    public static func resolveDBPath(
        explicitPath: String? = nil,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let explicitPath {
            let trimmed = explicitPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "none" {
                return nil
            }
            return (trimmed as NSString).expandingTildeInPath
        }
        if let envPath = env["AGY_TASK_MONITOR_DB_PATH"] {
            let trimmed = envPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "none" {
                return nil
            }
            return (trimmed as NSString).expandingTildeInPath
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db").path
    }

    public func closeConnection() {
        if let handle = db {
            sqlite3_close(handle)
            db = nil
        }
        currentIdentity = nil
        schema = nil
        lastDataVersion = nil
    }

    /// Performs a read-only observation. Must be called from a single serial execution domain.
    public func observe(
        knownIds: Set<String>,
        now: TimeInterval,
        monotonicNow: TimeInterval,
        forceFreshRead: Bool = false
    ) -> DBObservationState {
        guard let path = configuredPath else {
            return .unavailable("db_disabled")
        }

        guard let idInfo = Self.statIdentity(path: path) else {
            closeConnection()
            return .unavailable("db_missing")
        }

        if db == nil || currentIdentity != idInfo {
            closeConnection()
            guard openConnection(path: path, identity: idInfo) else {
                return .unavailable("db_open_failed")
            }
        }

        guard let handle = db, let caps = schema else {
            return .unavailable("db_not_initialized")
        }

        guard caps.hasStateColumns else {
            return .unsupported("missing_state_columns")
        }

        if !forceFreshRead, let dataVersion = readDataVersion(handle: handle) {
            if let lastDV = lastDataVersion, lastDV == dataVersion,
               let cached = lastSnapshot,
               knownIds.isSubset(of: cached.queriedIds) {
                var reused = cached
                reused.isIndependentRead = false
                reused.observedAt = now
                reused.monotonicObservedAt = monotonicNow
                return .available(reused)
            }
        }

        // Single consistent deferred read transaction covering both Query A and Query B.
        guard executeSimple(handle: handle, sql: "BEGIN DEFERRED;") else {
            return .unavailable("begin_failed")
        }

        var rowsById: [String: LocalDBRow] = [:]
        var activeTopLevelAppIds = Set<String>()
        var allIdsToQuery = knownIds
        if let prev = lastSnapshot {
            allIdsToQuery.formUnion(prev.activeTopLevelAppIds)
        }

        let queryAOK = runActiveDiscoveryQuery(
            handle: handle,
            caps: caps,
            into: &rowsById,
            activeTopLevelAppIds: &activeTopLevelAppIds
        )
        guard queryAOK else {
            _ = executeSimple(handle: handle, sql: "ROLLBACK;")
            return .unavailable("query_active_failed")
        }

        let missingIds = Array(allIdsToQuery.filter { !$0.isEmpty && rowsById[$0] == nil })
        if !missingIds.isEmpty {
            let queryBOK = runKnownIdsQuery(
                handle: handle,
                caps: caps,
                ids: missingIds,
                into: &rowsById
            )
            guard queryBOK else {
                _ = executeSimple(handle: handle, sql: "ROLLBACK;")
                return .unavailable("query_known_failed")
            }
        }

        let dvAfter = readDataVersion(handle: handle)
        _ = executeSimple(handle: handle, sql: "COMMIT;")

        readSequence &+= 1
        lastDataVersion = dvAfter

        let snapshot = LocalDBSnapshot(
            readSequence: readSequence,
            observedAt: now,
            monotonicObservedAt: monotonicNow,
            isIndependentRead: true,
            hasStateColumns: caps.hasStateColumns,
            hasTitleColumn: caps.hasTitleColumn,
            rowsById: rowsById,
            queriedIds: allIdsToQuery,
            activeTopLevelAppIds: activeTopLevelAppIds
        )
        lastSnapshot = snapshot
        return .available(snapshot)
    }

    private func openConnection(path: String, identity: FileIdentity) -> Bool {
        var handle: OpaquePointer?
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let uri = "file:\(encoded)?mode=ro"
        let rc = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            if let opened = handle { sqlite3_close(opened) }
            return false
        }
        sqlite3_busy_timeout(opened, 50)
        guard let caps = probeSchema(handle: opened) else {
            sqlite3_close(opened)
            return false
        }
        self.db = opened
        self.currentIdentity = identity
        self.schema = caps
        self.lastDataVersion = nil
        return true
    }

    private func probeSchema(handle: OpaquePointer) -> SchemaCapabilities? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(conversation_summaries);", -1, &stmt, nil) == SQLITE_OK,
              let query = stmt else {
            return nil
        }
        defer { sqlite3_finalize(query) }

        var cols = Set<String>()
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(query, 1) {
                    cols.insert(String(cString: namePtr).lowercased())
                }
            } else if step == SQLITE_DONE {
                break
            } else {
                return nil
            }
        }
        guard !cols.isEmpty else {
            return nil
        }
        return SchemaCapabilities(
            hasStateColumns: Self.requiredStateColumns.isSubset(of: cols),
            hasTitleColumn: cols.contains("title"),
            hasNestingDepth: cols.contains("nesting_depth"),
            hasParentId: cols.contains("parent_conversation_id"),
            hasAppDataDir: cols.contains("app_data_dir"),
            hasWorkspaceURIs: cols.contains("workspace_uris"),
            hasLastModifiedTime: cols.contains("last_modified_time")
        )
    }

    private func selectColumnsSQL(caps: SchemaCapabilities) -> String {
        let titleExpr = caps.hasTitleColumn ? "COALESCE(title, '')" : "''"
        let depthExpr = caps.hasNestingDepth ? "COALESCE(nesting_depth, 0)" : "0"
        let parentExpr = caps.hasParentId ? "COALESCE(parent_conversation_id, '')" : "''"
        let dirExpr = caps.hasAppDataDir ? "COALESCE(app_data_dir, 'antigravity')" : "'antigravity'"
        let wsExpr = caps.hasWorkspaceURIs ? "COALESCE(workspace_uris, '')" : "''"
        let mtimeExpr = caps.hasLastModifiedTime ? "CAST(strftime('%s', last_modified_time) AS REAL)" : "NULL"
        return """
        SELECT conversation_id, \(titleExpr), COALESCE(status, ''), COALESCE(not_fully_idle, 0),
               COALESCE(killed, 0), \(depthExpr), \(parentExpr), \(dirExpr), \(wsExpr), \(mtimeExpr)
        FROM conversation_summaries
        """
    }

    private func runActiveDiscoveryQuery(
        handle: OpaquePointer,
        caps: SchemaCapabilities,
        into rowsById: inout [String: LocalDBRow],
        activeTopLevelAppIds: inout Set<String>
    ) -> Bool {
        var clauses = ["not_fully_idle != 0", "killed = 0"]
        if caps.hasAppDataDir {
            clauses.append("app_data_dir = 'antigravity'")
        }
        if caps.hasNestingDepth {
            clauses.append("nesting_depth = 0")
        }
        if caps.hasParentId {
            clauses.append("COALESCE(parent_conversation_id, '') = ''")
        }
        let sql = "\(selectColumnsSQL(caps: caps)) WHERE \(clauses.joined(separator: " AND "));"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let query = stmt else {
            return false
        }
        defer { sqlite3_finalize(query) }

        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_ROW {
                if let row = readRow(query: query) {
                    rowsById[row.conversationId] = row
                    if row.isApp && !row.isSubagent && row.notFullyIdle && !row.killed {
                        activeTopLevelAppIds.insert(row.conversationId)
                    }
                }
            } else if step == SQLITE_DONE {
                return true
            } else {
                return false
            }
        }
    }

    private func runKnownIdsQuery(
        handle: OpaquePointer,
        caps: SchemaCapabilities,
        ids: [String],
        into rowsById: inout [String: LocalDBRow]
    ) -> Bool {
        let batchSize = 200
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var idx = 0
        while idx < ids.count {
            let end = min(idx + batchSize, ids.count)
            let chunk = ids[idx..<end]
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let sql = "\(selectColumnsSQL(caps: caps)) WHERE conversation_id IN (\(placeholders));"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
                  let query = stmt else {
                return false
            }
            for (offset, cid) in chunk.enumerated() {
                sqlite3_bind_text(query, Int32(offset + 1), cid, -1, transient)
            }
            var ok = false
            while true {
                let step = sqlite3_step(query)
                if step == SQLITE_ROW {
                    if let row = readRow(query: query) {
                        rowsById[row.conversationId] = row
                    }
                } else if step == SQLITE_DONE {
                    ok = true
                    break
                } else {
                    break
                }
            }
            sqlite3_finalize(query)
            if !ok {
                return false
            }
            idx = end
        }
        return true
    }

    private func readRow(query: OpaquePointer) -> LocalDBRow? {
        guard let cidPtr = sqlite3_column_text(query, 0) else { return nil }
        let cid = String(cString: cidPtr)
        guard !cid.isEmpty else { return nil }

        let title = sqlite3_column_text(query, 1).map { String(cString: $0) } ?? ""
        let status = sqlite3_column_text(query, 2).map { String(cString: $0) } ?? ""
        let notFullyIdle = sqlite3_column_int(query, 3) != 0
        let killed = sqlite3_column_int(query, 4) != 0
        let depth = Int(sqlite3_column_int(query, 5))
        let parentId = sqlite3_column_text(query, 6).map { String(cString: $0) } ?? ""
        let appDataDir = sqlite3_column_text(query, 7).map { String(cString: $0) } ?? "antigravity"
        let wsURIs = sqlite3_column_text(query, 8).map { String(cString: $0) } ?? ""
        let lastMod: TimeInterval? = (sqlite3_column_type(query, 9) == SQLITE_NULL) ? nil : sqlite3_column_double(query, 9)

        return LocalDBRow(
            conversationId: cid,
            title: title,
            status: status,
            notFullyIdle: notFullyIdle,
            killed: killed,
            nestingDepth: depth,
            parentConversationId: parentId,
            appDataDir: appDataDir,
            workspaceURIsJSON: wsURIs,
            lastModifiedTime: lastMod
        )
    }

    private func readDataVersion(handle: OpaquePointer) -> Int64? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA data_version;", -1, &stmt, nil) == SQLITE_OK,
              let query = stmt else {
            return nil
        }
        defer { sqlite3_finalize(query) }
        var value: Int64?
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_ROW {
                value = sqlite3_column_int64(query, 0)
            } else if step == SQLITE_DONE {
                return value
            } else {
                return nil
            }
        }
    }

    private func executeSimple(handle: OpaquePointer, sql: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let query = stmt else {
            return false
        }
        defer { sqlite3_finalize(query) }
        let rc = sqlite3_step(query)
        return rc == SQLITE_DONE
    }

    private static func statIdentity(path: String) -> FileIdentity? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileIdentity(dev: st.st_dev, ino: st.st_ino)
    }
}
