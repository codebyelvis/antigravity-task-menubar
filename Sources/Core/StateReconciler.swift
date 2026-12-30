import Foundation

public struct ReconciliationMemory: Sendable {
    public struct Entry: Sendable {
        public var lastDisplayPhase: DisplayPhase = .idle
        public var phaseStartedAt: TimeInterval?
        public var firstObservedAt: TimeInterval?
        public var timingConfidence: TimingConfidence = .unknown
        public var lastReadSequenceForIdle: UInt64 = 0
        public var idleConfirmationCount: Int = 0
        public var idleFirstConfirmedMonotonic: TimeInterval = 0
        public var lastStableActivePhase: DisplayPhase?
        public var firstConvergedIdleAt: TimeInterval?
        public var silentArchived: Bool = false
    }

    public var entries: [String: Entry] = [:]
    public var hasPrimed: Bool = false

    public init() {}
}

public enum StateReconciler {
    public static let startProtectionSeconds: Double = 3.0
    public static let stopBackgroundProtectionSeconds: Double = 3.0
    public static let explicitStopProtectionSeconds: Double = 2.0
    public static let idleConfirmMinIntervalSeconds: Double = 0.5
    public static let lsFreshnessMaxSeconds: Double = 60.0
    public static let lsFutureSkewMaxSeconds: Double = 30.0
    public static let legacyBackgroundDetail = "后台子任务运行中"

    public static func isWithinProtectionWindow(eventAt: TimeInterval, now: TimeInterval, window: Double) -> Bool {
        guard eventAt > 0, now >= eventAt else { return false }
        return (now - eventAt) <= window
    }

    public static func isBackgroundStopRecord(_ rec: SessionRecord) -> Bool {
        if let flag = rec.lastStopFullyIdle {
            return flag == false
        }
        // One-time legacy compatibility for older JSON files written before `lastStopFullyIdle`.
        return rec.statusDetail == legacyBackgroundDetail
    }

    public static func isExplicitStopRecord(_ rec: SessionRecord) -> Bool {
        guard rec.phase == .idle else { return false }
        if rec.lastStopFullyIdle == true { return true }
        return rec.terminationReason == "USER_CANCELED" || rec.terminationReason == "ERROR"
    }

    /// Stateless convenience wrapper (used by tests / cold callers).
    public static func reconcile(
        records: [SessionRecord],
        dbObservation: DBObservationState = .unavailable("db_not_provided"),
        lsSnapshot: LSSnapshot?,
        config: MonitorConfig,
        now: TimeInterval,
        monotonicNow: TimeInterval? = nil,
        probe: ProcessProbe = .live,
        localDBTitles: [String: String] = [:],
        requireStableIdleConfirmation: Bool = false,
        isLSProcessAlive: Bool? = nil
    ) -> MonitorSummary {
        var mem = ReconciliationMemory()
        return reconcile(
            records: records,
            dbObservation: dbObservation,
            lsSnapshot: lsSnapshot,
            config: config,
            now: now,
            monotonicNow: monotonicNow ?? now,
            probe: probe,
            localDBTitles: localDBTitles,
            memory: &mem,
            requireStableIdleConfirmation: requireStableIdleConfirmation,
            isLSProcessAlive: isLSProcessAlive
        ).summary
    }

    public struct ReconcileOutput: Sendable {
        public var summary: MonitorSummary
        public var pendingIdleConfirmationCount: Int
        public var knownIdsForNextDBQuery: Set<String>
    }

    public static func reconcile(
        records: [SessionRecord],
        dbObservation: DBObservationState,
        lsSnapshot: LSSnapshot?,
        config: MonitorConfig,
        now: TimeInterval,
        monotonicNow: TimeInterval,
        probe: ProcessProbe = .live,
        localDBTitles: [String: String] = [:],
        memory: inout ReconciliationMemory,
        requireStableIdleConfirmation: Bool = true,
        isLSProcessAlive: Bool? = nil
    ) -> ReconcileOutput {
        let isFirstPrime = !memory.hasPrimed

        // Validate LS snapshot freshness and reject future timestamps (clock skew protection).
        let lsFresh: Bool
        if let snap = lsSnapshot {
            let age = now - snap.capturedAt
            lsFresh = age <= lsFreshnessMaxSeconds && snap.capturedAt <= (now + lsFutureSkewMaxSeconds)
        } else {
            lsFresh = false
        }
        var lsById: [String: LSConversationEntry] = [:]
        if let snap = lsSnapshot, lsFresh {
            for entry in snap.conversations {
                lsById[entry.id] = entry
            }
        }

        let dbSnap: LocalDBSnapshot?
        if case .available(let snap) = dbObservation, snap.hasStateColumns {
            dbSnap = snap
        } else {
            dbSnap = nil
        }
        let dbRows = dbSnap?.rowsById ?? [:]

        // Unify all IDs across Hook records, SQLite snapshot, and LS snapshot before classification.
        var hookById: [String: SessionRecord] = [:]
        hookById.reserveCapacity(records.count)
        for rec in records {
            if let existing = hookById[rec.conversationId] {
                if rec.updatedAt > existing.updatedAt || (rec.updatedAt == existing.updatedAt && (rec.revision ?? 0) > (existing.revision ?? 0)) {
                    hookById[rec.conversationId] = rec
                }
            } else {
                hookById[rec.conversationId] = rec
            }
        }

        var allIds = Set<String>(hookById.keys)
        if let snap = dbSnap {
            allIds.formUnion(snap.activeTopLevelAppIds)
            allIds.formUnion(snap.rowsById.keys)
        }
        allIds.formUnion(lsById.keys)

        // First pass: detect immediate waiting tools on subagents so they can aggregate onto parents.
        var subagentWaitingByParent: [String: (subId: String, toolName: String, startedAt: TimeInterval)] = [:]
        for cid in allIds {
            guard let rec = hookById[cid], let dbRow = dbRows[cid], dbRow.isSubagent, !dbRow.parentConversationId.isEmpty else {
                continue
            }
            if rec.phase != .idle, !isExplicitStopRecord(rec),
               let imm = rec.pendingTools.first(where: { $0.isImmediateWaiting && now >= $0.startedAt }) {
                subagentWaitingByParent[dbRow.parentConversationId] = (cid, imm.name, imm.startedAt)
            }
        }

        var waitingApp: [ResolvedSession] = []
        var waitingCLI: [ResolvedSession] = []
        var runningApp: [ResolvedSession] = []
        var backgroundApp: [ResolvedSession] = []
        var cliSessions: [ResolvedSession] = []
        var completed: [ResolvedSession] = []
        var pendingIdleConfirmCount = 0
        var knownIdsForNextDBQuery = Set<String>()

        for cid in allIds.sorted() {
            let rec = hookById[cid]
            let dbRow = dbRows[cid]
            let lsEntry = lsById[cid]

            let isSubagent = dbRow?.isSubagent ?? false
            let source: SessionSource
            if let dbRow, dbRow.isCLI {
                source = .cli
            } else if let dbRow, dbRow.isApp {
                source = .app
            } else if let rec {
                source = rec.source
            } else if lsEntry != nil {
                source = .app
            } else {
                source = .unknown
            }

            if let rec, rec.phase != .idle {
                knownIdsForNextDBQuery.insert(cid)
            }
            if let entry = memory.entries[cid], entry.lastDisplayPhase != .idle {
                knownIdsForNextDBQuery.insert(cid)
            }
            if let dbRow, dbRow.notFullyIdle {
                knownIdsForNextDBQuery.insert(cid)
            }

            // Skip subagents as independent top-level entries (their immediate waiting aggregates to parent).
            if isSubagent {
                continue
            }

            var memEntry = memory.entries[cid] ?? ReconciliationMemory.Entry()

            // Determine pending waiting tool from Hook record (explicit vs inferred).
            var waitingTool: PendingTool?
            var isImmediateWaiting = false
            if let rec, rec.phase != .idle, !rec.pendingTools.isEmpty {
                let immediate = rec.pendingTools
                    .filter { $0.isImmediateWaiting }
                    .sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
                    .first
                if let imm = immediate {
                    waitingTool = imm
                    isImmediateWaiting = true
                } else {
                    let promoted = rec.pendingTools
                        .filter { pt in
                            guard let threshold = pt.approvalThresholdSeconds else { return false }
                            guard now >= pt.startedAt else { return false }
                            return (now - pt.startedAt) >= threshold
                        }
                        .sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
                        .first
                    if let prom = promoted {
                        waitingTool = prom
                    }
                }
            }

            let isStartProtected = rec.map {
                $0.phase != .idle
                    && !isBackgroundStopRecord($0)
                    && isWithinProtectionWindow(eventAt: $0.updatedAt, now: now, window: startProtectionSeconds)
            } ?? false

            let isStopBgProtected = rec.map {
                $0.phase == .running
                    && isBackgroundStopRecord($0)
                    && isWithinProtectionWindow(eventAt: $0.updatedAt, now: now, window: stopBackgroundProtectionSeconds)
            } ?? false

            let isExplicitStopProtected = rec.map {
                isExplicitStopRecord($0)
                    && isWithinProtectionWindow(eventAt: $0.updatedAt, now: now, window: explicitStopProtectionSeconds)
            } ?? false

            // Raw Hook phase mapped to DisplayPhase.
            var hookDisplayPhase: DisplayPhase = .idle
            var detail = rec?.statusDetail ?? ""
            var finishedAt = rec?.finishedAt
            var updatedAt = rec?.updatedAt ?? 0

            if let rec {
                if waitingTool != nil && rec.phase != .idle {
                    hookDisplayPhase = .waiting
                } else if rec.phase == .running && isBackgroundStopRecord(rec) {
                    hookDisplayPhase = .background
                } else {
                    hookDisplayPhase = rec.phase == .waiting ? .waiting : (rec.phase == .running ? .running : .idle)
                }
            }

            if let lsTime = lsEntry?.updateTime, lsTime <= (now + lsFutureSkewMaxSeconds), lsTime > updatedAt {
                updatedAt = lsTime
            }

            var displayPhase = hookDisplayPhase
            var backedByActiveDB = false
            var isFromLSOnly = (rec == nil && dbRow == nil && lsEntry != nil)

            // Resolve waiting tool detail/signature early.
            var waitingSignature = ""
            if let wt = waitingTool, hookDisplayPhase == .waiting {
                let idPart = wt.id.isEmpty ? wt.name : wt.id
                waitingSignature = "\(isImmediateWaiting ? "imm" : "inf"):\(idPart)"
                if ToolClassifier.shellApprovalTools.contains(wt.name.lowercased()) {
                    detail = "疑似等待终端确认 (>_): \(wt.preview)"
                } else if ToolClassifier.fastWriteApprovalTools.contains(wt.name.lowercased()) {
                    detail = "疑似等待文件修改确认: \(wt.preview)"
                } else {
                    detail = "等待确认 · \(wt.name)"
                }
            }

            // Core 3-source arbitration for App / unknown sessions.
            if source == .app || source == .unknown {
                if let snap = dbSnap, let row = dbRow {
                    if row.killed {
                        displayPhase = .idle
                        detail = "已终止"
                        finishedAt = finishedAt ?? snap.observedAt
                        memEntry.idleConfirmationCount = 0
                    } else if row.hasAnomalousState {
                        // Brief hold on anomalous SQLite field combination.
                        if let prev = memEntry.lastStableActivePhase, displayPhase == .idle {
                            displayPhase = prev
                        }
                        memEntry.idleConfirmationCount = 0
                    } else if row.notFullyIdle {
                        backedByActiveDB = true
                        memEntry.idleConfirmationCount = 0

                        if isExplicitStopProtected {
                            displayPhase = .idle
                        } else if waitingTool != nil && hookDisplayPhase == .waiting {
                            displayPhase = .waiting
                            finishedAt = nil
                        } else if row.isRunningStatus {
                            displayPhase = .running
                            finishedAt = nil
                            if lsEntry?.runState == "RUN_STATE_CANCELLING" {
                                detail = "取消中"
                            } else if rec == nil || hookDisplayPhase == .idle || hookDisplayPhase == .background {
                                detail = "主回合运行中"
                            }
                        } else {
                            // CASCADE_RUN_STATUS_IDLE + not_fully_idle = 1 -> authoritative background task (>_).
                            displayPhase = .background
                            finishedAt = nil
                            detail = "后台任务推进中 · >_"
                        }
                    } else {
                        // SQLite says not_fully_idle == 0 (passive idle evidence).
                        if isStartProtected {
                            displayPhase = (waitingTool != nil) ? .waiting : .running
                            memEntry.idleConfirmationCount = 0
                        } else if isStopBgProtected {
                            displayPhase = .background
                            detail = "后台任务推进中 · >_"
                            memEntry.idleConfirmationCount = 0
                        } else if hookDisplayPhase != .idle || memEntry.lastDisplayPhase != .idle {
                            if requireStableIdleConfirmation {
                                let wasAlreadyCounting = memEntry.idleConfirmationCount > 0
                                if snap.isIndependentRead && snap.readSequence != memEntry.lastReadSequenceForIdle {
                                    memEntry.lastReadSequenceForIdle = snap.readSequence
                                    if !wasAlreadyCounting {
                                        memEntry.idleConfirmationCount = 1
                                        memEntry.idleFirstConfirmedMonotonic = monotonicNow
                                    } else if (monotonicNow - memEntry.idleFirstConfirmedMonotonic) >= idleConfirmMinIntervalSeconds {
                                        memEntry.idleConfirmationCount = 2
                                    }
                                }
                                if memEntry.idleConfirmationCount >= 2 {
                                    displayPhase = .idle
                                    detail = "已结束"
                                    finishedAt = memEntry.firstConvergedIdleAt ?? snap.observedAt
                                    memEntry.idleConfirmationCount = 0
                                } else {
                                    pendingIdleConfirmCount += 1
                                    // Hold previous active state until 2nd independent read confirms idle.
                                    if let prev = memEntry.lastStableActivePhase, prev != .idle {
                                        displayPhase = prev
                                    }
                                }
                            } else {
                                displayPhase = .idle
                                detail = "已结束"
                                finishedAt = memEntry.firstConvergedIdleAt ?? snap.observedAt
                            }
                        } else {
                            displayPhase = .idle
                            memEntry.idleConfirmationCount = 0
                        }
                    }
                } else {
                    // DB unavailable, unsupported, or row missing -> safe fallback to Hook + guarded LS.
                    memEntry.idleConfirmationCount = 0
                    if let snap = lsSnapshot, lsFresh, let entry = lsEntry {
                        let lsIsNewerByUpdateTime = (entry.updateTime ?? 0) > (rec?.updatedAt ?? 0)
                        let lsIsNewerByCaptureFallback = entry.updateTime == nil && snap.capturedAt > ((rec?.updatedAt ?? 0) + 15.0)
                        let lsAuthoritativelyNewer = (rec == nil) || lsIsNewerByUpdateTime || lsIsNewerByCaptureFallback

                        if entry.runState == "RUN_STATE_IDLE" {
                            // CRITICAL P0 FIX: LS RUN_STATE_IDLE NEVER overrides background tasks, waiting, or start/stop protection!
                            if displayPhase == .running
                                && !isStartProtected
                                && !isStopBgProtected
                                && waitingTool == nil
                                && lsAuthoritativelyNewer {
                                displayPhase = .idle
                                detail = "已结束"
                                finishedAt = entry.updateTime ?? snap.capturedAt
                            }
                        } else if entry.runState == "RUN_STATE_RUNNING" || entry.runState == "RUN_STATE_CANCELLING" {
                            if displayPhase == .idle && !isExplicitStopProtected && lsAuthoritativelyNewer {
                                displayPhase = .running
                                detail = entry.runState == "RUN_STATE_CANCELLING" ? "取消中" : "后台运行中"
                                finishedAt = nil
                                if rec == nil {
                                    isFromLSOnly = true
                                }
                            }
                        }
                    }
                }

                // Subagent explicit waiting aggregation onto parent top-level session (counted once).
                if let subWait = subagentWaitingByParent[cid], displayPhase != .waiting, !isExplicitStopProtected {
                    displayPhase = .waiting
                    detail = "子代理等待确认 · \(subWait.toolName)"
                    waitingSignature = "sub:\(subWait.subId):\(subWait.toolName)"
                    finishedAt = nil
                }

                // Optional LS process liveness degradation for DB-backed sessions only when LS is confirmed dead past grace window.
                if backedByActiveDB && isLSProcessAlive == false && !isStartProtected && !isStopBgProtected {
                    displayPhase = .idle
                    detail = "服务已退出"
                    finishedAt = finishedAt ?? now
                }
            } else {
                // CLI source: check PID liveness so dead CLI reviewers never linger.
                if displayPhase != .idle, let pid = rec?.hostPid, !probe.isPidAlive(pid) {
                    displayPhase = .idle
                    detail = "CLI 进程已退出"
                    finishedAt = finishedAt ?? (rec?.updatedAt ?? now)
                }
            }

            // Stale timeout check: BYPASSED when SQLite confirms `not_fully_idle == 1 && !killed`!
            if displayPhase != .idle && !backedByActiveDB {
                var lastActivity = updatedAt
                if let tp = rec?.transcriptPath, let mtime = probe.fileMtime(tp), mtime > lastActivity {
                    lastActivity = mtime
                }
                let limit = (displayPhase == .waiting)
                    ? config.waitingStaleTimeoutSeconds
                    : config.runningStaleTimeoutSeconds
                if lastActivity > 0 && (now - lastActivity) > limit {
                    displayPhase = .idle
                    detail = "已超时归档"
                    finishedAt = lastActivity
                }
            }

            // Phase timing & silent archival tracking.
            let wasPhase = memEntry.lastDisplayPhase
            var phaseStartedAt: TimeInterval?
            var timingConfidence: TimingConfidence = .unknown

            if displayPhase != .idle {
                memEntry.firstConvergedIdleAt = nil
                memEntry.silentArchived = false
                if memEntry.firstObservedAt == nil {
                    memEntry.firstObservedAt = now
                }

                if displayPhase == .waiting {
                    if let wt = waitingTool, wt.startedAt > 0, wt.startedAt <= now {
                        phaseStartedAt = wt.startedAt
                        timingConfidence = .exact
                    } else if let subWait = subagentWaitingByParent[cid], subWait.startedAt > 0, subWait.startedAt <= now {
                        phaseStartedAt = subWait.startedAt
                        timingConfidence = .exact
                    } else {
                        phaseStartedAt = memEntry.phaseStartedAt ?? now
                        timingConfidence = .observed
                    }
                } else if let rec {
                    if displayPhase == .background {
                        if let pc = rec.phaseChangedAt, isBackgroundStopRecord(rec), pc > 0, pc <= now {
                            phaseStartedAt = pc
                            timingConfidence = .exact
                        } else if wasPhase == .background, let existing = memEntry.phaseStartedAt {
                            phaseStartedAt = existing
                            timingConfidence = memEntry.timingConfidence
                        } else if isBackgroundStopRecord(rec), rec.updatedAt > 0, rec.updatedAt <= now {
                            phaseStartedAt = rec.updatedAt
                            timingConfidence = .exact
                        } else {
                            phaseStartedAt = memEntry.firstObservedAt ?? now
                            timingConfidence = .observed
                        }
                    } else {
                        // `.running`
                        if let ts = rec.turnStartedAt, ts > 0, ts <= now {
                            phaseStartedAt = ts
                            timingConfidence = .exact
                        } else if rec.startedAt > 0, rec.startedAt <= now, !isBackgroundStopRecord(rec) {
                            phaseStartedAt = rec.startedAt
                            timingConfidence = .exact
                        } else if wasPhase == .running, let existing = memEntry.phaseStartedAt {
                            phaseStartedAt = existing
                            timingConfidence = memEntry.timingConfidence
                        } else {
                            phaseStartedAt = memEntry.firstObservedAt ?? now
                            timingConfidence = .observed
                        }
                    }
                } else {
                    // Pure SQLite-only or LS-only synthesized session: use firstObservedAt (NEVER last_modified_time!).
                    if wasPhase == displayPhase, let existing = memEntry.phaseStartedAt {
                        phaseStartedAt = existing
                        timingConfidence = memEntry.timingConfidence
                    } else {
                        phaseStartedAt = memEntry.firstObservedAt ?? now
                        timingConfidence = .observed
                    }
                }

                memEntry.lastDisplayPhase = displayPhase
                memEntry.lastStableActivePhase = displayPhase
                memEntry.phaseStartedAt = phaseStartedAt
                memEntry.timingConfidence = timingConfidence
            } else {
                // `.idle`
                if memEntry.firstConvergedIdleAt == nil {
                    memEntry.firstConvergedIdleAt = finishedAt ?? updatedAt
                    // On cold boot, silently archive pre-existing zombie JSONs so they don't flood recentCompleted.
                    if isFirstPrime, let rec, rec.phase != .idle, (now - rec.updatedAt) > config.recentCompletedRetentionSeconds {
                        memEntry.silentArchived = true
                    } else if isFirstPrime, let rec, rec.phase != .idle, dbRow?.notFullyIdle == false {
                        memEntry.silentArchived = true
                    }
                }
                memEntry.lastDisplayPhase = .idle
                memEntry.lastStableActivePhase = nil
                memEntry.firstObservedAt = nil
                memEntry.phaseStartedAt = nil
                memEntry.timingConfidence = .unknown
                phaseStartedAt = nil
                timingConfidence = .unknown
                if finishedAt == nil {
                    finishedAt = memEntry.firstConvergedIdleAt
                }
            }

            memory.entries[cid] = memEntry

            // Compute untruncated matchTitle + compact displayTitle.
            let rawBestTitle: String
            if let dbRow, !dbRow.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rawBestTitle = dbRow.title
            } else if let dbTitle = localDBTitles[cid], !dbTitle.isEmpty {
                rawBestTitle = dbTitle
            } else if let entry = lsEntry, !entry.title.isEmpty {
                rawBestTitle = entry.title
            } else if let entry = lsEntry, !entry.summary.isEmpty {
                rawBestTitle = entry.summary
            } else if let rec, !rec.title.isEmpty {
                rawBestTitle = rec.title
            } else if let rec, !rec.lastUserInput.isEmpty {
                rawBestTitle = rec.lastUserInput
            } else {
                rawBestTitle = "会话 \(cid.prefix(8))"
            }

            let matchTitle = TextSanitizer.singleLineCompact(rawBestTitle, maxLength: 160)
            let displayTitle = TextSanitizer.singleLineCompact(rawBestTitle, maxLength: 56)

            let projectName: String
            if let rec, !rec.projectName.isEmpty, rec.projectName != "AGY" {
                projectName = rec.projectName
            } else if let wsProj = TextSanitizer.projectName(fromWorkspaceURIsJSON: dbRow?.workspaceURIsJSON) {
                projectName = wsProj
            } else if let entry = lsEntry, !entry.projectId.isEmpty {
                projectName = TextSanitizer.singleLineCompact(entry.projectId, maxLength: 24)
            } else {
                projectName = source == .app ? "Antigravity" : "AGY"
            }

            let resolvedStartedAt: TimeInterval
            if let ps = phaseStartedAt, ps > 0 {
                resolvedStartedAt = ps
            } else if let rec, rec.startedAt > 0 {
                resolvedStartedAt = rec.startedAt
            } else if let lsTime = lsEntry?.updateTime, lsTime > 0, lsTime <= (now + lsFutureSkewMaxSeconds) {
                resolvedStartedAt = lsTime
            } else {
                resolvedStartedAt = updatedAt > 0 ? updatedAt : now
            }

            let resolved = ResolvedSession(
                conversationId: cid,
                source: source,
                projectName: projectName,
                displayTitle: displayTitle,
                phase: displayPhase.taskPhase,
                detail: detail,
                startedAt: resolvedStartedAt,
                updatedAt: updatedAt > 0 ? updatedAt : (dbRow?.lastModifiedTime ?? now),
                finishedAt: finishedAt,
                isFromLSSnapshotOnly: isFromLSOnly,
                displayPhase: displayPhase,
                matchTitle: matchTitle,
                phaseStartedAt: phaseStartedAt,
                timingConfidence: timingConfidence,
                isSubagent: false,
                waitingSignature: waitingSignature
            )

            switch displayPhase {
            case .waiting:
                if source == .cli {
                    // Explicit CLI waiting (e.g. ask_question) stays visible; inferred goes to CLI list.
                    if isImmediateWaiting {
                        waitingCLI.append(resolved)
                    } else {
                        cliSessions.append(resolved)
                    }
                } else {
                    waitingApp.append(resolved)
                }
            case .running:
                if source == .cli {
                    cliSessions.append(resolved)
                } else {
                    runningApp.append(resolved)
                }
            case .background:
                if source == .cli {
                    cliSessions.append(resolved)
                } else {
                    backgroundApp.append(resolved)
                }
            case .idle:
                if rec != nil && !memEntry.silentArchived {
                    let doneAt = finishedAt ?? updatedAt
                    if doneAt > 0 && (now - doneAt) <= config.recentCompletedRetentionSeconds {
                        completed.append(resolved)
                    }
                }
            }
        }

        memory.hasPrimed = true

        let sortActive: (ResolvedSession, ResolvedSession) -> Bool = { lhs, rhs in
            if lhs.displayPhase.sortPriority != rhs.displayPhase.sortPriority {
                return lhs.displayPhase.sortPriority < rhs.displayPhase.sortPriority
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.conversationId < rhs.conversationId
        }

        let allWaiting = (waitingApp + waitingCLI).sorted(by: sortActive)
        let sortedForeground = runningApp.sorted(by: sortActive)
        let sortedBackground = backgroundApp.sorted(by: sortActive)
        let allRunning = sortedForeground + sortedBackground
        let sortedCLI = cliSessions.sorted(by: sortActive)
        let sortedCompleted = completed.sorted { lhs, rhs in
            let lt = lhs.finishedAt ?? lhs.updatedAt
            let rt = rhs.finishedAt ?? rhs.updatedAt
            if lt != rt {
                return lt > rt
            }
            return lhs.conversationId < rhs.conversationId
        }

        let summary = MonitorSummary(
            generatedAt: now,
            waitingSessions: allWaiting,
            runningSessions: allRunning,
            recentCompletedSessions: Array(sortedCompleted.prefix(5)),
            backgroundSessions: sortedBackground,
            cliSessions: sortedCLI,
            globalWaitingKeys: Set(allWaiting.map(\.waitingKey))
        )

        return ReconcileOutput(
            summary: summary,
            pendingIdleConfirmationCount: pendingIdleConfirmCount,
            knownIdsForNextDBQuery: knownIdsForNextDBQuery
        )
    }
}
