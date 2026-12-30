import Darwin
import Foundation

public struct CoordinatorSnapshot: Sendable {
    public var summary: MonitorSummary
    public var needsIdleConfirmationRecheck: Bool
    public var hasEligibleAppSessions: Bool
}

/// Serial background coordinator owning incremental JSON caching, persistent read-only SQLite observer,
/// LS snapshot caching, reconciliation memory, and optional low-frequency safe idle pruning.
/// Never shares a queue with AX scanning.
public final class StateCoordinator: @unchecked Sendable {
    private struct FileFingerprint: Equatable {
        var ino: ino_t
        var mtimeSec: Int
        var mtimeNsec: Int
        var size: off_t
    }

    private struct CachedSession {
        var fingerprint: FileFingerprint
        var record: SessionRecord
    }

    private let store: StateStore
    private let dbObserver: LocalDBObserver
    private let queue = DispatchQueue(label: "com.elvis.agy-task-menubar.state", qos: .utility)

    // Exclusively accessed on `queue`.
    private var sessionCache: [String: CachedSession] = [:]
    private var lsFingerprint: FileFingerprint?
    private var cachedLSSnapshot: LSSnapshot?
    private var memory = ReconciliationMemory()
    private var knownIdsForDB: Set<String> = []
    private var lastFullCacheAuditMonotonic: TimeInterval = 0
    private var lastIdlePruneMonotonic: TimeInterval = 0

    public init(store: StateStore, dbPath: String? = nil) {
        self.store = store
        self.dbObserver = LocalDBObserver(dbPath: dbPath)
    }

    public func refreshAsync(
        config: MonitorConfig,
        forceFreshDB: Bool = false,
        requireStableIdleConfirmation: Bool = true,
        completion: @escaping @Sendable (CoordinatorSnapshot) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let snap = self.evaluateOnQueue(
                config: config,
                forceFreshDB: forceFreshDB,
                requireStableIdleConfirmation: requireStableIdleConfirmation
            )
            completion(snap)
        }
    }

    public func pruneOldIdleFilesAsync() {
        queue.async { [weak self] in
            guard let self else { return }
            let mono = ProcessInfo.processInfo.systemUptime
            if self.lastIdlePruneMonotonic > 0 && (mono - self.lastIdlePruneMonotonic) < 600.0 {
                return
            }
            self.lastIdlePruneMonotonic = mono
            self.store.pruneOldIdleFiles(now: Date().timeIntervalSince1970)
        }
    }

    public func clearAllActiveAndStaleAsync(
        config: MonitorConfig,
        completion: @escaping @Sendable (CoordinatorSnapshot) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.store.clearAllActiveAndStale(now: Date().timeIntervalSince1970)
            self.sessionCache.removeAll()
            self.lsFingerprint = nil
            self.cachedLSSnapshot = nil
            self.memory = ReconciliationMemory()
            self.knownIdsForDB.removeAll()
            let snap = self.evaluateOnQueue(
                config: config,
                forceFreshDB: true,
                requireStableIdleConfirmation: false
            )
            completion(snap)
        }
    }

    /// Synchronous single-shot evaluation for CLI `--status`.
    public func evaluateOnce(config: MonitorConfig) -> MonitorSummary {
        queue.sync {
            evaluateOnQueue(
                config: config,
                forceFreshDB: true,
                requireStableIdleConfirmation: false
            ).summary
        }
    }

    private func evaluateOnQueue(
        config: MonitorConfig,
        forceFreshDB: Bool,
        requireStableIdleConfirmation: Bool
    ) -> CoordinatorSnapshot {
        let now = Date().timeIntervalSince1970
        let mono = ProcessInfo.processInfo.systemUptime

        // Force full cache validation periodically (every 45s) as a belt-and-suspenders guard.
        let forceFullJSONAudit = lastFullCacheAuditMonotonic == 0 || (mono - lastFullCacheAuditMonotonic) >= 45.0
        if forceFullJSONAudit {
            lastFullCacheAuditMonotonic = mono
        }

        let records = loadSessionsIncremental(forceFullAudit: forceFullJSONAudit)
        let lsSnap = loadLSSnapshotCached()

        var dbIds = knownIdsForDB
        for rec in records {
            if rec.phase != .idle || (now - rec.updatedAt) <= 300.0 {
                dbIds.insert(rec.conversationId)
            }
        }
        if let lsSnap {
            for entry in lsSnap.conversations {
                dbIds.insert(entry.id)
            }
        }

        let dbObs = dbObserver.observe(
            knownIds: dbIds,
            now: now,
            monotonicNow: mono,
            forceFreshRead: forceFreshDB
        )

        let out = StateReconciler.reconcile(
            records: records,
            dbObservation: dbObs,
            lsSnapshot: lsSnap,
            config: config,
            now: now,
            monotonicNow: mono,
            probe: .live,
            memory: &memory,
            requireStableIdleConfirmation: requireStableIdleConfirmation
        )

        knownIdsForDB = out.knownIdsForNextDBQuery
        let hasEligibleApp = !out.summary.waitingSessions.filter { $0.source != .cli && !$0.isSubagent }.isEmpty
            || !out.summary.runningSessions.filter { $0.source != .cli && !$0.isSubagent }.isEmpty

        return CoordinatorSnapshot(
            summary: out.summary,
            needsIdleConfirmationRecheck: out.pendingIdleConfirmationCount > 0,
            hasEligibleAppSessions: hasEligibleApp
        )
    }

    private func loadSessionsIncremental(forceFullAudit: Bool) -> [SessionRecord] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: store.sessionsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            // Directory enumeration error MUST NOT be treated as empty directory!
            return sessionCache.values.map(\.record)
        }

        var seenKeys = Set<String>()
        let decoder = JSONDecoder()

        for file in entries {
            let name = file.lastPathComponent
            if name.hasPrefix(".") || file.pathExtension != "json" {
                continue
            }
            seenKeys.insert(name)

            guard let fp = Self.statFingerprint(path: file.path) else {
                continue
            }

            if !forceFullAudit, let cached = sessionCache[name], cached.fingerprint == fp {
                continue
            }

            guard let data = try? Data(contentsOf: file),
                  let rec = try? decoder.decode(SessionRecord.self, from: data) else {
                // Keep last valid cached record on transient read failure.
                continue
            }

            sessionCache[name] = CachedSession(fingerprint: fp, record: rec)
        }

        // Only remove cache entries after a successful directory listing.
        for key in Array(sessionCache.keys) where !seenKeys.contains(key) {
            sessionCache.removeValue(forKey: key)
        }

        return sessionCache.values.map(\.record)
    }

    private func loadLSSnapshotCached() -> LSSnapshot? {
        let path = store.lsSnapshotURL.path
        guard let fp = Self.statFingerprint(path: path) else {
            lsFingerprint = nil
            cachedLSSnapshot = nil
            return nil
        }
        if fp == lsFingerprint, let cached = cachedLSSnapshot {
            return cached
        }
        if let snap = store.loadLSSnapshot() {
            lsFingerprint = fp
            cachedLSSnapshot = snap
            return snap
        }
        return cachedLSSnapshot
    }

    private static func statFingerprint(path: String) -> FileFingerprint? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileFingerprint(
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
    }
}
