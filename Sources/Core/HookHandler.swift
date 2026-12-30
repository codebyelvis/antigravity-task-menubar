import Darwin
import Foundation

public enum LocalhostGuard {
    /// Strictly validates that `host:port` targets local loopback only.
    public static func validatedLoopbackEndpoint(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("@"),
              !trimmed.contains("?"),
              !trimmed.contains("#") else {
            return nil
        }

        let host: String
        let portStr: String
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]"),
                  trimmed.index(after: closeIdx) < trimmed.endIndex,
                  trimmed[trimmed.index(after: closeIdx)] == ":" else {
                return nil
            }
            host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]).lowercased()
            portStr = String(trimmed[trimmed.index(closeIdx, offsetBy: 2)...])
        } else {
            let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            host = String(parts[0]).lowercased()
            portStr = String(parts[1])
        }

        guard host == "127.0.0.1" || host == "localhost" || host == "::1" else {
            return nil
        }
        guard let port = Int(portStr), port > 0 && port <= 65535 else {
            return nil
        }

        let hostPart: String
        if host == "localhost" {
            // Normalize to explicit loopback IPv4 literal.
            hostPart = "127.0.0.1"
        } else if host == "::1" {
            hostPart = "[::1]"
        } else {
            hostPart = host
        }
        return URL(string: "http://\(hostPart):\(port)/product.v1.ConversationService/ListConversations")
    }
}

/// Strictly rejects all HTTP redirects so loopback-validated requests can never leave localhost.
public final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public enum HookHandler {
    /// Runs a single hook event from stdin JSON, persists local state atomically,
    /// optionally performs throttled read-only local LS snapshot sync (never persisting tokens),
    /// and returns the strictly compliant protojson stdout string.
    public static func handle(
        event: HookEvent,
        stdinData: Data,
        store: StateStore,
        env: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        allowLSSync: Bool = true
    ) -> String {
        if let obj = (try? JSONSerialization.jsonObject(with: stdinData)) as? [String: Any] {
            if let rawId = obj["conversationId"] as? String,
               let convId = TextSanitizer.sanitizeConversationId(rawId) {
                let cliPid = detectCliAncestorPid()
                // Strict bounded fail-open lock for PreToolUse so hook never blocks AGY tool calls.
                let lockTimeoutMs = (event == .preToolUse) ? 150 : 500
                try? store.withSessionLock(conversationId: convId, timeoutMs: lockTimeoutMs) {
                    let existing = store.loadSession(conversationId: convId)
                    if let updated = StateStore.applyHookEvent(
                        existing: existing,
                        event: event,
                        payload: obj,
                        now: now,
                        cliHostPid: cliPid
                    ) {
                        try store.saveSession(updated)
                    }
                }
            }
        }

        if allowLSSync {
            spawnDetachedLSSyncIfNeeded(store: store, env: env, now: now)
        }

        // Physical idle pruning is performed low-frequency by the daemon, never inside Hook hot path.
        return event.protoResponseJSON
    }

    /// Launches a short-lived detached `--sync-ls` child with stdin/stdout/stderr attached to /dev/null
    /// so AGY hook pipe closes immediately (~10ms) while the read-only local LS snapshot finishes in background.
    /// Credentials stay strictly in inherited process environment (never CLI args, never disk).
    public static func spawnDetachedLSSyncIfNeeded(
        store: StateStore,
        env: [String: String],
        now: TimeInterval
    ) {
        if let existing = store.loadLSSnapshot(), (now - existing.capturedAt) < 5.0 {
            return
        }
        guard let addr = env["ANTIGRAVITY_LS_ADDRESS"],
              let csrf = env["ANTIGRAVITY_CSRF_TOKEN"],
              !csrf.isEmpty,
              LocalhostGuard.validatedLoopbackEndpoint(addr) != nil else {
            return
        }
        guard let exePath = Bundle.main.executablePath ?? CommandLine.arguments.first,
              FileManager.default.isExecutableFile(atPath: exePath) else {
            return
        }
        // Only spawn self when running as the compiled agy-task-menubar binary (skip inside unit test runner).
        let exeName = URL(fileURLWithPath: exePath).lastPathComponent
        guard exeName == "agy-task-menubar" else {
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exePath)
        proc.arguments = ["--sync-ls"]
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    public static func parseLSSnapshotResponse(data: Data, capturedAt: TimeInterval) -> LSSnapshot? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["conversations"] as? [[String: Any]] else {
            return nil
        }
        var entries: [LSConversationEntry] = []
        entries.reserveCapacity(list.count)
        for item in list {
            guard let rawId = item["id"] as? String,
                  let safeId = TextSanitizer.sanitizeConversationId(rawId) else {
                continue
            }
            let annotations = item["annotations"] as? [String: Any] ?? [:]
            let metadata = item["metadata"] as? [String: Any] ?? [:]
            let state = item["state"] as? [String: Any] ?? [:]

            let title = TextSanitizer.singleLineCompact((annotations["title"] as? String) ?? "", maxLength: 80)
            let summary = TextSanitizer.singleLineCompact((state["summary"] as? String) ?? "", maxLength: 80)
            let projectId = (metadata["projectId"] as? String) ?? ""
            let runState = (state["runState"] as? String) ?? "RUN_STATE_IDLE"
            let updateTime: TimeInterval? = (state["updateTime"] as? String).flatMap { TextSanitizer.parseRFC3339($0) }

            entries.append(
                LSConversationEntry(
                    id: safeId,
                    title: title,
                    summary: summary,
                    projectId: projectId,
                    runState: runState,
                    updateTime: updateTime
                )
            )
        }
        return LSSnapshot(capturedAt: capturedAt, conversations: entries)
    }

    /// Best-effort read-only local Language Server reconciliation.
    /// Runs only when official loopback env vars exist and last snapshot is >5s old.
    /// Uses non-blocking flock to prevent concurrent sync storms, and never persists or logs CSRF tokens.
    public static func syncLocalLSSnapshotIfAvailable(
        store: StateStore,
        env: [String: String],
        now: TimeInterval
    ) {
        if let existing = store.loadLSSnapshot(), (now - existing.capturedAt) < 5.0 {
            return
        }
        guard let addr = env["ANTIGRAVITY_LS_ADDRESS"],
              let csrf = env["ANTIGRAVITY_CSRF_TOKEN"],
              !csrf.isEmpty,
              let endpoint = LocalhostGuard.validatedLoopbackEndpoint(addr) else {
            return
        }

        try? store.ensureDirectories()
        let syncLockPath = store.rootURL.appendingPathComponent("ls_sync.lock").path
        let lockFd = open(syncLockPath, O_CREAT | O_RDWR, 0o600)
        guard lockFd >= 0 else { return }
        defer { close(lockFd) }
        guard flock(lockFd, LOCK_EX | LOCK_NB) == 0 else {
            return
        }
        defer { _ = flock(lockFd, LOCK_UN) }

        // Re-check throttle inside lock to avoid redundant back-to-back calls.
        if let existing = store.loadLSSnapshot(), (now - existing.capturedAt) < 5.0 {
            return
        }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(csrf, forHTTPHeaderField: "x-antigravity-csrf-token")
        req.httpBody = Data("{\"pageSize\":50,\"includeArchived\":false}".utf8)

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = 2.0
        sessionCfg.timeoutIntervalForResource = 2.5
        sessionCfg.connectionProxyDictionary = [:]
        let delegate = NoRedirectSessionDelegate()
        let session = URLSession(configuration: sessionCfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let sem = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var data: Data?
        }
        let box = ResultBox()

        let task = session.dataTask(with: req) { data, response, error in
            if error == nil, let http = response as? HTTPURLResponse, http.statusCode == 200 {
                box.data = data
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 2.5)

        if let data = box.data, let snapshot = parseLSSnapshotResponse(data: data, capturedAt: Date().timeIntervalSince1970) {
            try? store.saveLSSnapshot(snapshot)
        }
    }

    private static func detectCliAncestorPid() -> Int32? {
        var pid = getppid()
        for _ in 0..<8 {
            guard pid > 1 else { break }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
            guard rc == 0, size > 0 else { break }

            let comm = withUnsafePointer(to: info.kp_proc.p_comm) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { cStr in
                    String(cString: cStr)
                }
            }.lowercased()

            if comm == "agy" || comm.contains("antigravity-cli") {
                return pid
            }
            let nextPid = info.kp_eproc.e_ppid
            if nextPid == pid {
                break
            }
            pid = nextPid
        }
        return nil
    }
}
