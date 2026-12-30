import Darwin
import Foundation
import SQLite3

public struct ProcessProbe: Sendable {
    public var isPidAlive: @Sendable (Int32) -> Bool
    public var fileMtime: @Sendable (String) -> TimeInterval?

    public init(
        isPidAlive: @escaping @Sendable (Int32) -> Bool,
        fileMtime: @escaping @Sendable (String) -> TimeInterval?
    ) {
        self.isPidAlive = isPidAlive
        self.fileMtime = fileMtime
    }

    public static let live = ProcessProbe(
        isPidAlive: { pid in
            guard pid > 1 else { return false }
            if kill(pid, 0) == 0 {
                return true
            }
            // EPERM means the process exists but belongs to another user.
            return errno == EPERM
        },
        fileMtime: { path in
            guard !path.isEmpty else { return nil }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mod = attrs[.modificationDate] as? Date else {
                return nil
            }
            return mod.timeIntervalSince1970
        }
    )
}

public final class StateStore: Sendable {
    public let rootURL: URL
    public let sessionsURL: URL
    public let lsSnapshotURL: URL
    public let configURL: URL
    public let lockURL: URL

    public init(rootURL: URL? = nil) {
        let resolvedRoot: URL
        if let rootURL {
            resolvedRoot = rootURL
        } else if let envDir = ProcessInfo.processInfo.environment["AGY_TASK_MONITOR_DIR"],
                  !envDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedRoot = URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            resolvedRoot = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/antigravity/task-monitor", isDirectory: true)
        }

        self.rootURL = resolvedRoot
        self.sessionsURL = resolvedRoot.appendingPathComponent("sessions", isDirectory: true)
        self.lsSnapshotURL = resolvedRoot.appendingPathComponent("ls_snapshot.json")
        self.configURL = resolvedRoot.appendingPathComponent("config.json")
        self.lockURL = resolvedRoot.appendingPathComponent("menubar.lock")
    }

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: sessionsURL, withIntermediateDirectories: true)
        _ = chmod(rootURL.path, 0o700)
        _ = chmod(sessionsURL.path, 0o700)
    }

    /// Serializes read-modify-write updates for a single conversation across parallel hook processes.
    /// When `timeoutMs` is set, uses non-blocking flock polling and returns nil on timeout (fail-open).
    @discardableResult
    public func withSessionLock<T>(
        conversationId: String,
        timeoutMs: Int? = nil,
        _ body: () throws -> T
    ) throws -> T? {
        guard let safeId = TextSanitizer.sanitizeConversationId(conversationId) else {
            throw NSError(domain: "AgyTaskMonitor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid conversationId"])
        }
        try ensureDirectories()
        let lockPath = sessionsURL.appendingPathComponent(".lock-\(safeId)").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }

        if let timeoutMs {
            let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutMs)) / 1000.0
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    break
                }
                if errno != EWOULDBLOCK && errno != EAGAIN {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    return nil
                }
                usleep(5_000)
            }
        } else {
            guard flock(fd, LOCK_EX) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    public func loadConfig() -> MonitorConfig {
        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? Self.makeDecoder().decode(MonitorConfig.self, from: data) else {
            return .default
        }
        return cfg
    }

    public func saveConfig(_ config: MonitorConfig) throws {
        try ensureDirectories()
        let data = try Self.makeEncoder().encode(config)
        try atomicWrite(data: data, to: configURL)
    }

    public func loadSession(conversationId: String) -> SessionRecord? {
        guard let safeId = TextSanitizer.sanitizeConversationId(conversationId) else {
            return nil
        }
        let url = sessionsURL.appendingPathComponent("\(safeId).json")
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? Self.makeDecoder().decode(SessionRecord.self, from: data)
    }

    public func saveSession(_ record: SessionRecord) throws {
        guard let safeId = TextSanitizer.sanitizeConversationId(record.conversationId) else {
            throw NSError(domain: "AgyTaskMonitor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid conversationId"])
        }
        try ensureDirectories()
        let data = try Self.makeEncoder().encode(record)
        let target = sessionsURL.appendingPathComponent("\(safeId).json")
        try atomicWrite(data: data, to: target)
    }

    public func loadAllSessions() -> [SessionRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: sessionsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let dec = Self.makeDecoder()
        var results: [SessionRecord] = []
        results.reserveCapacity(files.count)
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let rec = try? dec.decode(SessionRecord.self, from: data) {
                results.append(rec)
            }
        }
        return results
    }

    public func loadLSSnapshot() -> LSSnapshot? {
        guard let data = try? Data(contentsOf: lsSnapshotURL) else {
            return nil
        }
        return try? Self.makeDecoder().decode(LSSnapshot.self, from: data)
    }

    public func saveLSSnapshot(_ snapshot: LSSnapshot) throws {
        try ensureDirectories()
        let data = try Self.makeEncoder().encode(snapshot)
        try atomicWrite(data: data, to: lsSnapshotURL)
    }

    public func clearAllActiveAndStale(now: TimeInterval = Date().timeIntervalSince1970) {
        let records = loadAllSessions()
        for snapshotRec in records where snapshotRec.phase != .idle {
            _ = try? withSessionLock(conversationId: snapshotRec.conversationId, timeoutMs: 100) {
                guard var rec = loadSession(conversationId: snapshotRec.conversationId), rec.phase != .idle else {
                    return
                }
                // Never overwrite a newer hook event that arrived while waiting for the lock.
                if rec.updatedAt > now || (rec.revision ?? 0) > (snapshotRec.revision ?? 0) {
                    return
                }
                rec.phase = .idle
                rec.pendingTools = []
                rec.lastStopFullyIdle = true
                rec.statusDetail = "已手动重置"
                rec.phaseChangedAt = now
                rec.finishedAt = now
                rec.updatedAt = now
                rec.revision = (rec.revision ?? 0) + 1
                try? saveSession(rec)
            }
        }
        try? FileManager.default.removeItem(at: lsSnapshotURL)
    }

    /// Safe low-frequency idle file pruning.
    /// NEVER deletes `.lock-*`, NEVER deletes undecodable/unreadable files, and NEVER deletes non-idle files.
    public func pruneOldIdleFiles(now: TimeInterval = Date().timeIntervalSince1970, maxAgeSeconds: Double = 24 * 3600) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: sessionsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let dec = Self.makeDecoder()
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let candidate = try? dec.decode(SessionRecord.self, from: data) else {
                // Never delete unreadable or undecodable files (could belong to newer schema/version).
                continue
            }
            guard candidate.phase == .idle, (now - candidate.updatedAt) > maxAgeSeconds else {
                continue
            }
            guard let safeId = TextSanitizer.sanitizeConversationId(candidate.conversationId) else {
                continue
            }
            _ = try? withSessionLock(conversationId: safeId, timeoutMs: 0) {
                let target = sessionsURL.appendingPathComponent("\(safeId).json")
                guard let freshData = try? Data(contentsOf: target),
                      let fresh = try? dec.decode(SessionRecord.self, from: freshData) else {
                    return
                }
                guard fresh.phase == .idle,
                      fresh.revision == candidate.revision,
                      (now - fresh.updatedAt) > maxAgeSeconds else {
                    return
                }
                try? fm.removeItem(at: target)
                // NEVER delete `.lock-<safeId>` to preserve inode lock integrity across processes.
            }
        }
    }

    /// Acquires a non-blocking exclusive flock to guarantee only one menubar instance runs.
    /// Returns the open file descriptor on success (caller keeps it open for process lifetime), or nil if locked.
    public func acquireSingleInstanceLock() -> Int32? {
        do {
            try ensureDirectories()
        } catch {
            return nil
        }
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }
        let pidStr = "\(getpid())\n"
        ftruncate(fd, 0)
        _ = pidStr.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
        return fd
    }

    public static func releaseSingleInstanceLock(_ fd: Int32) {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    /// Pure deterministic state transition from a single AGY hook event.
    public static func applyHookEvent(
        existing: SessionRecord?,
        event: HookEvent,
        payload: [String: Any],
        now: TimeInterval,
        cliHostPid: Int32? = nil
    ) -> SessionRecord? {
        guard let rawId = payload["conversationId"] as? String,
              let convId = TextSanitizer.sanitizeConversationId(rawId) else {
            return nil
        }

        let cwd = (payload["cwd"] as? String) ?? existing?.cwd ?? ""
        let workspaces = (payload["workspacePaths"] as? [String]) ?? []
        let projectName = !workspaces.isEmpty || !cwd.isEmpty
            ? TextSanitizer.projectName(from: cwd, workspacePaths: workspaces)
            : (existing?.projectName ?? "AGY")
        let transcriptPath = (payload["transcriptPath"] as? String) ?? existing?.transcriptPath
        let artifactDir = payload["artifactDirectoryPath"] as? String
        let detectedSource = SessionSource.detect(transcriptPath: transcriptPath, artifactDirectoryPath: artifactDir)
        let source = detectedSource != .unknown ? detectedSource : (existing?.source ?? .unknown)
        let lastUserInputRaw = (payload["lastUserInput"] as? String) ?? ""
        let lastUserInput = !lastUserInputRaw.isEmpty
            ? TextSanitizer.singleLineCompact(lastUserInputRaw, maxLength: 80)
            : (existing?.lastUserInput ?? "")
        let modelName = (payload["modelName"] as? String) ?? existing?.modelName ?? ""

        var record = existing ?? SessionRecord(
            conversationId: convId,
            source: source,
            projectName: projectName,
            cwd: cwd,
            title: lastUserInput,
            lastUserInput: lastUserInput,
            modelName: modelName,
            transcriptPath: transcriptPath,
            hostPid: source == .cli ? cliHostPid : nil,
            phase: .idle,
            statusDetail: "",
            pendingTools: [],
            startedAt: now,
            updatedAt: now,
            finishedAt: nil,
            terminationReason: nil
        )

        record.source = source
        record.projectName = projectName
        record.cwd = cwd
        if !lastUserInput.isEmpty {
            record.lastUserInput = lastUserInput
            if record.title.isEmpty {
                record.title = lastUserInput
            }
        }
        if !modelName.isEmpty {
            record.modelName = modelName
        }
        if let tp = transcriptPath, !tp.isEmpty {
            record.transcriptPath = tp
        }
        if source == .cli, let pid = cliHostPid {
            record.hostPid = pid
        }
        record.updatedAt = now
        record.revision = (record.revision ?? 0) + 1

        let wasBackground = (existing?.phase == .running && existing.map { StateReconciler.isBackgroundStopRecord($0) } == true)

        switch event {
        case .sessionStart:
            // New session created; not yet actively running until PreInvocation.
            if record.phase == .idle {
                record.statusDetail = "会话已启动"
            }

        case .preInvocation:
            if record.phase == .idle || wasBackground || record.startedAt == 0 {
                record.startedAt = now
                record.turnStartedAt = now
                record.phaseChangedAt = now
            } else if record.turnStartedAt == nil {
                record.turnStartedAt = record.startedAt
            }
            record.phase = .running
            record.lastStopFullyIdle = nil
            record.finishedAt = nil
            record.terminationReason = nil
            if let immediate = record.pendingTools.first(where: { $0.isImmediateWaiting }) {
                record.phase = .waiting
                record.statusDetail = "等待确认 · \(immediate.name)"
            } else {
                record.statusDetail = "思考与规划中"
            }

        case .postInvocation:
            if record.phase != .idle {
                // Preserve in-flight pendingTools (especially explicit waiting tools) across invocation boundaries.
                if let immediate = record.pendingTools.first(where: { $0.isImmediateWaiting }) {
                    record.phase = .waiting
                    record.statusDetail = "等待确认 · \(immediate.name)"
                } else {
                    record.phase = .running
                    record.statusDetail = "处理工具结果"
                }
            }

        case .preToolUse:
            if record.phase == .idle || wasBackground || record.startedAt == 0 {
                record.startedAt = now
                record.turnStartedAt = now
                record.phaseChangedAt = now
            }
            record.lastStopFullyIdle = nil
            record.finishedAt = nil
            let toolObj = payload["toolCall"] as? [String: Any] ?? [:]
            let toolName = (toolObj["name"] as? String ?? "tool").trimmingCharacters(in: .whitespacesAndNewlines)
            let toolId = (toolObj["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let args = toolObj["args"] as? [String: Any] ?? [:]
            let threshold = ToolClassifier.approvalThresholdSeconds(toolName: toolName, args: args)
            let preview = ToolClassifier.extractPreview(toolName: toolName, args: args)
            let pending = PendingTool(
                id: toolId,
                name: toolName,
                preview: preview,
                startedAt: now,
                approvalThresholdSeconds: threshold
            )

            // Preserve original startedAt when receiving duplicate event for the same toolId.
            if !toolId.isEmpty, let idx = record.pendingTools.firstIndex(where: { $0.id == toolId }) {
                var preserved = pending
                preserved.startedAt = min(record.pendingTools[idx].startedAt, now)
                record.pendingTools[idx] = preserved
            } else if toolId.isEmpty, let idx = record.pendingTools.firstIndex(where: { $0.id.isEmpty && $0.name == toolName }) {
                var preserved = pending
                preserved.startedAt = min(record.pendingTools[idx].startedAt, now)
                record.pendingTools[idx] = preserved
            } else {
                record.pendingTools.append(pending)
            }

            if let immediate = record.pendingTools.first(where: { $0.isImmediateWaiting }) {
                record.phase = .waiting
                record.statusDetail = "等待确认 · \(immediate.name)"
            } else {
                record.phase = .running
                record.statusDetail = "执行工具 · \(toolName)"
            }

        case .postToolUse:
            if record.phase == .idle || wasBackground || record.startedAt == 0 {
                record.startedAt = now
                record.turnStartedAt = now
                record.phaseChangedAt = now
            }
            record.lastStopFullyIdle = nil
            record.finishedAt = nil
            let toolObj = payload["toolCall"] as? [String: Any] ?? [:]
            let toolName = (toolObj["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let toolId = (toolObj["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if !toolId.isEmpty {
                record.pendingTools.removeAll(where: { $0.id == toolId })
            } else if !toolName.isEmpty,
                      let idx = record.pendingTools.firstIndex(where: { $0.name == toolName }) {
                record.pendingTools.remove(at: idx)
            } else if record.pendingTools.count == 1 {
                record.pendingTools.removeAll()
            }

            if let immediate = record.pendingTools.first(where: { $0.isImmediateWaiting }) {
                record.phase = .waiting
                record.statusDetail = "等待确认 · \(immediate.name)"
            } else {
                record.phase = .running
                if let stillRunning = record.pendingTools.last {
                    record.statusDetail = "执行工具 · \(stillRunning.name)"
                } else if !toolName.isEmpty {
                    record.statusDetail = "工具已完成 · \(toolName)"
                } else {
                    record.statusDetail = "继续执行中"
                }
            }

        case .stop:
            let fullyIdle = (payload["fullyIdle"] as? Bool) ?? true
            let reason = (payload["terminationReason"] as? String) ?? "NO_TOOL_CALL"
            record.pendingTools = []
            record.terminationReason = reason
            if !fullyIdle && reason != "USER_CANCELED" && reason != "ERROR" {
                record.phase = .running
                record.lastStopFullyIdle = false
                if !wasBackground {
                    record.phaseChangedAt = now
                }
                record.finishedAt = nil
                record.statusDetail = "后台任务推进中"
            } else {
                record.phase = .idle
                record.lastStopFullyIdle = true
                record.phaseChangedAt = now
                record.finishedAt = now
                switch reason {
                case "USER_CANCELED":
                    record.statusDetail = "已取消"
                case "ERROR":
                    record.statusDetail = "异常结束"
                default:
                    record.statusDetail = "已完成"
                }
            }
        }

        return record
    }

    /// Evaluates current sessions with timeout-based waiting promotion, anti-stale checks,
    /// and optional read-only LS snapshot reconciliation.
    /// Read-only lookup of Antigravity App sidebar titles from local conversation_summaries.db.
    /// Never writes, never locks writers, uses parameterized SQL and returns empty on any error.
    public static func loadLocalDBTitles(for conversationIds: [String], dbPath: String? = nil) -> [String: String] {
        let uniqueIds = Array(Set(conversationIds.filter { !$0.isEmpty }))
        guard !uniqueIds.isEmpty else { return [:] }
        let path = dbPath ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db").path
        guard FileManager.default.fileExists(atPath: path) else { return [:] }

        var db: OpaquePointer?
        let uri = "file:\(path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let handle = db else {
            if let handle = db { sqlite3_close(handle) }
            return [:]
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 50)

        let placeholders = Array(repeating: "?", count: uniqueIds.count).joined(separator: ",")
        let sql = "SELECT conversation_id, title FROM conversation_summaries WHERE conversation_id IN (\(placeholders));"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let query = stmt else {
            return [:]
        }
        defer { sqlite3_finalize(query) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, cid) in uniqueIds.enumerated() {
            sqlite3_bind_text(query, Int32(idx + 1), cid, -1, transient)
        }

        var result: [String: String] = [:]
        while sqlite3_step(query) == SQLITE_ROW {
            if let cIdPtr = sqlite3_column_text(query, 0),
               let titlePtr = sqlite3_column_text(query, 1) {
                let cid = String(cString: cIdPtr)
                let title = String(cString: titlePtr).trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty {
                    result[cid] = title
                }
            }
        }
        return result
    }

    public static func buildSummary(
        records: [SessionRecord],
        lsSnapshot: LSSnapshot?,
        config: MonitorConfig,
        now: TimeInterval,
        probe: ProcessProbe = .live,
        localDBTitles: [String: String] = [:],
        dbObservation: DBObservationState = .unavailable("db_not_provided")
    ) -> MonitorSummary {
        StateReconciler.reconcile(
            records: records,
            dbObservation: dbObservation,
            lsSnapshot: lsSnapshot,
            config: config,
            now: now,
            probe: probe,
            localDBTitles: localDBTitles,
            requireStableIdleConfirmation: false
        )
    }

    private func atomicWrite(data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        let tempName = ".\(destination.lastPathComponent).tmp.\(getpid()).\(UUID().uuidString)"
        let tempURL = dir.appendingPathComponent(tempName)
        do {
            try data.write(to: tempURL, options: [])
            _ = chmod(tempURL.path, 0o600)
            if rename(tempURL.path, destination.path) != 0 {
                let err = errno
                try? FileManager.default.removeItem(at: tempURL)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
