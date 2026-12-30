import CoreGraphics
import Foundation

private final class TestRunner {
    var passed = 0
    var failed = 0

    func run(_ name: String, _ block: () throws -> Void) {
        do {
            try block()
            passed += 1
            print("  [PASS] \(name)")
        } catch {
            failed += 1
            fputs("  [FAIL] \(name): \(error)\n", stderr)
        }
    }

    func expect(_ condition: @autoclosure () -> Bool, _ message: String = "Assertion failed", file: String = #file, line: Int = #line) throws {
        if !condition() {
            throw NSError(domain: "TestAssert", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(message) (\(file):\(line))"])
        }
    }

    func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: String = #file, line: Int = #line) throws {
        if actual != expected {
            throw NSError(
                domain: "TestAssert",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "\(message) expected=\(expected) actual=\(actual) (\(file):\(line))"]
            )
        }
    }
}

private func makeTempDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("agy-task-menubar-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func countPixels(in image: CGImage) -> (green: Int, cyan: Int, orangeRed: Int, darkBg: Int, total: Int) {
    let w = image.width
    let h = image.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(
        data: &bytes,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

    var green = 0
    var cyan = 0
    var orangeRed = 0
    var darkBg = 0
    for i in stride(from: 0, to: bytes.count, by: 4) {
        let r = Int(bytes[i])
        let g = Int(bytes[i + 1])
        let b = Int(bytes[i + 2])
        let a = Int(bytes[i + 3])
        if a < 180 { continue }
        if g > 140 && g > r + 60 && g > b + 20 {
            green += 1
        }
        if b > 170 && g > 110 && r < 60 && b > g + 20 {
            cyan += 1
        }
        if r > 200 && g < 150 && b < 60 {
            orangeRed += 1
        }
        if a >= 200 && r < 55 && g < 60 && b < 70 {
            darkBg += 1
        }
    }
    return (green, cyan, orangeRed, darkBg, w * h)
}

@main
struct StateMachineTestsMain {
    static func main() {
        let t = TestRunner()
        print("Running agy-task-menubar Swift unit tests...")

        t.run("full hook lifecycle transitions & protojson outputs") {
            let dir = makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = StateStore(rootURL: dir)
            let base: [String: Any] = [
                "conversationId": "conv-life-01",
                "cwd": "/Users/developer/projects/demo-app",
                "workspacePaths": ["/Users/developer/projects/demo-app"],
                "transcriptPath": "/Users/developer/.gemini/antigravity/brain/conv-life-01/.system_generated/logs/transcript.jsonl",
                "lastUserInput": "检查并发状态机边界",
                "modelName": "gemini-4-neon",
            ]

            let rStart = HookHandler.handle(
                event: .sessionStart,
                stdinData: try JSONSerialization.data(withJSONObject: base),
                store: store,
                env: [:],
                now: 1000,
                allowLSSync: false
            )
            try t.expectEqual(rStart, "{}")
            try t.expectEqual(store.loadSession(conversationId: "conv-life-01")?.phase, .idle)

            let rPre = HookHandler.handle(
                event: .preInvocation,
                stdinData: try JSONSerialization.data(withJSONObject: base),
                store: store,
                env: [:],
                now: 1001,
                allowLSSync: false
            )
            try t.expectEqual(rPre, "{}")
            let s1 = try t.expectUnwrap(store.loadSession(conversationId: "conv-life-01"))
            try t.expectEqual(s1.phase, .running)
            try t.expectEqual(s1.source, .app)
            try t.expectEqual(s1.projectName, "demo-app")

            var preToolPayload = base
            preToolPayload["toolCall"] = ["id": "t1", "name": "read_file", "args": ["Path": "/tmp/a.swift"]]
            let rPreTool = HookHandler.handle(
                event: .preToolUse,
                stdinData: try JSONSerialization.data(withJSONObject: preToolPayload),
                store: store,
                env: [:],
                now: 1005,
                allowLSSync: false
            )
            try t.expectEqual(rPreTool, "{\"decision\":\"allow\"}", "PreToolUse MUST explicitly return decision=allow to avoid AGY pre-tool hook denial")
            try t.expectEqual(store.loadSession(conversationId: "conv-life-01")?.phase, .running)

            let rPostTool = HookHandler.handle(
                event: .postToolUse,
                stdinData: try JSONSerialization.data(withJSONObject: preToolPayload),
                store: store,
                env: [:],
                now: 1006,
                allowLSSync: false
            )
            try t.expectEqual(rPostTool, "{}")
            try t.expect(store.loadSession(conversationId: "conv-life-01")?.pendingTools.isEmpty == true)

            let rPostInv = HookHandler.handle(
                event: .postInvocation,
                stdinData: try JSONSerialization.data(withJSONObject: base),
                store: store,
                env: [:],
                now: 1008,
                allowLSSync: false
            )
            try t.expectEqual(rPostInv, "{}")
            let sPostInv = try t.expectUnwrap(store.loadSession(conversationId: "conv-life-01"))
            try t.expectEqual(sPostInv.phase, .running)
            try t.expectEqual(sPostInv.statusDetail, "处理工具结果")

            var stopBg = base
            stopBg["fullyIdle"] = false
            stopBg["terminationReason"] = "NO_TOOL_CALL"
            let rStopBg = HookHandler.handle(
                event: .stop,
                stdinData: try JSONSerialization.data(withJSONObject: stopBg),
                store: store,
                env: [:],
                now: 1010,
                allowLSSync: false
            )
            try t.expectEqual(rStopBg, "{\"decision\":\"\"}")
            let sBg = try t.expectUnwrap(store.loadSession(conversationId: "conv-life-01"))
            try t.expectEqual(sBg.phase, .running, "disk phase stays 3-state running for rollback safety")
            try t.expectEqual(sBg.lastStopFullyIdle, false, "lastStopFullyIdle=false persisted for background display")

            var stopDone = base
            stopDone["fullyIdle"] = true
            stopDone["terminationReason"] = "NO_TOOL_CALL"
            let rStopDone = HookHandler.handle(
                event: .stop,
                stdinData: try JSONSerialization.data(withJSONObject: stopDone),
                store: store,
                env: [:],
                now: 1020,
                allowLSSync: false
            )
            try t.expectEqual(rStopDone, "{\"decision\":\"\"}")
            let sDone = try t.expectUnwrap(store.loadSession(conversationId: "conv-life-01"))
            try t.expectEqual(sDone.phase, .idle)
            try t.expectEqual(sDone.finishedAt, 1020)

            // PostInvocation on an idle session must not falsely re-activate it
            let rPostIdle = HookHandler.handle(
                event: .postInvocation,
                stdinData: try JSONSerialization.data(withJSONObject: base),
                store: store,
                env: [:],
                now: 1021,
                allowLSSync: false
            )
            try t.expectEqual(rPostIdle, "{}")
            try t.expectEqual(store.loadSession(conversationId: "conv-life-01")?.phase, .idle)
        }

        t.run("parallel tool calls preserve waiting state and same-conversation concurrent hooks lose zero updates") {
            let dir = makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = StateStore(rootURL: dir)

            // 1) ask_question + parallel read_file: read_file starting/finishing must NOT clear ask_question waiting state
            let askPayload: [String: Any] = [
                "conversationId": "conv-parallel-1",
                "cwd": "/tmp/demo",
                "toolCall": ["id": "t-ask", "name": "ask_question", "args": [:]],
            ]
            let readPayload: [String: Any] = [
                "conversationId": "conv-parallel-1",
                "cwd": "/tmp/demo",
                "toolCall": ["id": "t-read", "name": "read_file", "args": ["Path": "/tmp/a.txt"]],
            ]
            var rec = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: askPayload, now: 1500))
            try t.expectEqual(rec.phase, .waiting)
            rec = try t.expectUnwrap(StateStore.applyHookEvent(existing: rec, event: .preToolUse, payload: readPayload, now: 1501))
            try t.expectEqual(rec.phase, .waiting, "parallel read_file PreToolUse must not overwrite ask_question waiting")
            try t.expectEqual(rec.pendingTools.count, 2)

            rec = try t.expectUnwrap(StateStore.applyHookEvent(existing: rec, event: .postToolUse, payload: readPayload, now: 1502))
            try t.expectEqual(rec.phase, .waiting, "parallel read_file PostToolUse must not clear still-waiting ask_question")
            try t.expectEqual(rec.pendingTools.count, 1)

            rec = try t.expectUnwrap(StateStore.applyHookEvent(existing: rec, event: .postToolUse, payload: askPayload, now: 1510))
            try t.expectEqual(rec.phase, .running)
            try t.expect(rec.pendingTools.isEmpty)

            // 2) parallel write_file + fast read_file: write_file must still promote to waiting after 4s
            let writePayload: [String: Any] = [
                "conversationId": "conv-parallel-2",
                "cwd": "/tmp/demo",
                "toolCall": ["id": "t-write", "name": "write_file", "args": ["Path": "/tmp/out.txt"]],
            ]
            let readPayload2: [String: Any] = [
                "conversationId": "conv-parallel-2",
                "cwd": "/tmp/demo",
                "toolCall": ["id": "t-read2", "name": "read_file", "args": ["Path": "/tmp/in.txt"]],
            ]
            var rec2 = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: writePayload, now: 1600))
            rec2 = try t.expectUnwrap(StateStore.applyHookEvent(existing: rec2, event: .preToolUse, payload: readPayload2, now: 1600.5))
            rec2 = try t.expectUnwrap(StateStore.applyHookEvent(existing: rec2, event: .postToolUse, payload: readPayload2, now: 1601.0))
            let sPromoted = StateStore.buildSummary(records: [rec2], lsSnapshot: nil, config: .default, now: 1604.5)
            try t.expectEqual(sPromoted.waitingCount, 1, "in-flight write_file must still promote after sibling read_file completes")

            // 3) 8 concurrent HookHandler updates to the SAME conversationId lose zero pending tools
            let group = DispatchGroup()
            for i in 0..<8 {
                group.enter()
                DispatchQueue.global().async {
                    let payload: [String: Any] = [
                        "conversationId": "conv-same-lock",
                        "cwd": "/tmp/locktest",
                        "toolCall": ["id": "tool-\(i)", "name": "read_file", "args": ["Path": "/tmp/f\(i)"]],
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: payload) {
                        _ = HookHandler.handle(
                            event: .preToolUse,
                            stdinData: data,
                            store: store,
                            env: [:],
                            now: 1700 + Double(i),
                            allowLSSync: false
                        )
                    }
                    group.leave()
                }
            }
            group.wait()
            let lockedRec = try t.expectUnwrap(store.loadSession(conversationId: "conv-same-lock"))
            try t.expectEqual(lockedRec.pendingTools.count, 8, "session flock must prevent lost updates on same conversation")
        }

        t.run("interactive tool immediately enters waiting and clears on PostToolUse") {
            let payload: [String: Any] = [
                "conversationId": "conv-ask-01",
                "cwd": "/tmp/demo",
                "toolCall": ["id": "q1", "name": "ask_question", "args": [:]],
            ]
            let rec = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: payload, now: 2000))
            try t.expectEqual(rec.phase, .waiting)

            let summary = StateStore.buildSummary(records: [rec], lsSnapshot: nil, config: .default, now: 2000)
            try t.expectEqual(summary.waitingCount, 1)
            try t.expectEqual(summary.runningCount, 0)

            let after = try t.expectUnwrap(StateStore.applyHookEvent(existing: rec, event: .postToolUse, payload: payload, now: 2015))
            try t.expectEqual(after.phase, .running)
            try t.expect(after.pendingTools.isEmpty)
        }

        t.run("run_command approval promotion respects WaitMsBeforeAsync without false positives") {
            let payload5s: [String: Any] = [
                "conversationId": "conv-cmd-5s",
                "cwd": "/tmp/repo",
                "toolCall": [
                    "id": "c1",
                    "name": "run_command",
                    "args": ["CommandLine": "npm test", "WaitMsBeforeAsync": 5000],
                ],
            ]
            let rec5s = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: payload5s, now: 3000))
            try t.expectEqual(rec5s.phase, .running)
            // Threshold = clamp(5, 5, 10) + 4 = 9s
            let at8s = StateStore.buildSummary(records: [rec5s], lsSnapshot: nil, config: .default, now: 3008.5)
            try t.expectEqual(at8s.runningCount, 1, "must stay running before threshold")
            try t.expectEqual(at8s.waitingCount, 0)

            let at9s = StateStore.buildSummary(records: [rec5s], lsSnapshot: nil, config: .default, now: 3009.2)
            try t.expectEqual(at9s.waitingCount, 1, "must promote to waiting after WaitMsBeforeAsync + 4s")
            try t.expectEqual(at9s.runningCount, 0)
            try t.expect(at9s.waitingSessions[0].detail.contains(">_"))

            // 10s WaitMsBeforeAsync -> threshold 14s
            let payload10s: [String: Any] = [
                "conversationId": "conv-cmd-10s",
                "cwd": "/tmp/repo",
                "toolCall": [
                    "id": "c2",
                    "name": "run_command",
                    "args": ["CommandLine": "mvn test", "WaitMsBeforeAsync": 10000],
                ],
            ]
            let rec10s = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: payload10s, now: 4000))
            let at13s = StateStore.buildSummary(records: [rec10s], lsSnapshot: nil, config: .default, now: 4013.5)
            try t.expectEqual(at13s.runningCount, 1)
            try t.expectEqual(at13s.waitingCount, 0)

            let at14s = StateStore.buildSummary(records: [rec10s], lsSnapshot: nil, config: .default, now: 4014.1)
            try t.expectEqual(at14s.waitingCount, 1)
        }

        t.run("write_file promotes after 4s while read-only/search tools never false-promote") {
            let writePayload: [String: Any] = [
                "conversationId": "conv-write",
                "cwd": "/tmp/repo",
                "toolCall": ["id": "w1", "name": "write_file", "args": ["Path": "/etc/hosts"]],
            ]
            let writeRec = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: writePayload, now: 5000))
            try t.expectEqual(StateStore.buildSummary(records: [writeRec], lsSnapshot: nil, config: .default, now: 5003.5).runningCount, 1)
            try t.expectEqual(StateStore.buildSummary(records: [writeRec], lsSnapshot: nil, config: .default, now: 5004.2).waitingCount, 1)

            let searchPayload: [String: Any] = [
                "conversationId": "conv-search",
                "cwd": "/tmp/repo",
                "toolCall": ["id": "s1", "name": "search_web", "args": ["query": "swift"]],
            ]
            let searchRec = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: searchPayload, now: 5000))
            let at40s = StateStore.buildSummary(records: [searchRec], lsSnapshot: nil, config: .default, now: 5040)
            try t.expectEqual(at40s.runningCount, 1)
            try t.expectEqual(at40s.waitingCount, 0)
        }

        t.run("anti-stale reconciliation via CLI dead PID and transcript mtime") {
            let cliRec = SessionRecord(
                conversationId: "conv-cli-dead",
                source: .cli,
                projectName: "cli-proj",
                title: "cli task",
                transcriptPath: "/Users/developer/.gemini/antigravity-cli/brain/conv-cli-dead/transcript.jsonl",
                hostPid: 99999,
                phase: .running,
                statusDetail: "运行中",
                startedAt: 6000,
                updatedAt: 6010
            )
            let deadProbe = ProcessProbe(isPidAlive: { _ in false }, fileMtime: { _ in nil })
            let sDead = StateStore.buildSummary(records: [cliRec], lsSnapshot: nil, config: .default, now: 6020, probe: deadProbe)
            try t.expectEqual(sDead.runningCount, 0, "dead CLI process must be cleared")

            let appRec = SessionRecord(
                conversationId: "conv-app-stale",
                source: .app,
                projectName: "app-proj",
                title: "long app task",
                transcriptPath: "/Users/developer/.gemini/antigravity/brain/conv-app-stale/transcript.jsonl",
                phase: .running,
                statusDetail: "运行中",
                startedAt: 6000,
                updatedAt: 6000
            )
            // Transcript recently updated -> stays alive past 30min hook age
            let activeMtimeProbe = ProcessProbe(isPidAlive: { _ in true }, fileMtime: { _ in 8500 })
            let sAlive = StateStore.buildSummary(records: [appRec], lsSnapshot: nil, config: .default, now: 8600, probe: activeMtimeProbe)
            try t.expectEqual(sAlive.runningCount, 1, "active transcript mtime should keep task alive")

            // Both hook and transcript stale -> cleared
            let staleProbe = ProcessProbe(isPidAlive: { _ in true }, fileMtime: { _ in 6000 })
            let sStale = StateStore.buildSummary(records: [appRec], lsSnapshot: nil, config: .default, now: 8600, probe: staleProbe)
            try t.expectEqual(sStale.runningCount, 0, "stale hook + stale transcript must converge to idle")
        }

        t.run("LS snapshot bidirectional reconciliation clears ghosts and synthesizes pre-existing running sessions") {
            let ghost = SessionRecord(
                conversationId: "conv-ghost",
                source: .app,
                projectName: "demo-app",
                title: "old title",
                phase: .running,
                startedAt: 7000,
                updatedAt: 7005
            )
            let active = SessionRecord(
                conversationId: "conv-active",
                source: .app,
                projectName: "demo-app",
                title: "first prompt",
                phase: .running,
                startedAt: 7000,
                updatedAt: 7008
            )
            let snap = LSSnapshot(
                capturedAt: 7020,
                conversations: [
                    LSConversationEntry(id: "conv-ghost", title: "Ghost Task", summary: "", projectId: "demo-app", runState: "RUN_STATE_IDLE", updateTime: 7015),
                    LSConversationEntry(id: "conv-active", title: "核心状态机重构", summary: "", projectId: "demo-app", runState: "RUN_STATE_RUNNING", updateTime: 7019),
                    LSConversationEntry(id: "conv-preexisting", title: "Review Daily Dev", summary: "", projectId: "openspec", runState: "RUN_STATE_RUNNING", updateTime: 7018),
                ]
            )
            let summary = StateStore.buildSummary(records: [ghost, active], lsSnapshot: snap, config: .default, now: 7025)
            try t.expectEqual(summary.runningCount, 2, "ghost cleared, active kept, preexisting synthesized")
            try t.expectEqual(summary.waitingCount, 0)
            let ids = summary.runningSessions.map(\.conversationId)
            try t.expect(ids.contains("conv-active"))
            try t.expect(ids.contains("conv-preexisting"))
            try t.expect(!ids.contains("conv-ghost"))
            let activeResolved = try t.expectUnwrap(summary.runningSessions.first(where: { $0.conversationId == "conv-active" }))
            try t.expectEqual(activeResolved.displayTitle, "核心状态机重构")
        }

        t.run("security: loopback guard, path traversal rejection, zero token persistence") {
            try t.expect(LocalhostGuard.validatedLoopbackEndpoint("127.0.0.1:5387") != nil)
            try t.expect(LocalhostGuard.validatedLoopbackEndpoint("localhost:8081") != nil)
            try t.expect(LocalhostGuard.validatedLoopbackEndpoint("[::1]:5387") != nil)
            try t.expect(LocalhostGuard.validatedLoopbackEndpoint("evil.example.com:443") == nil)
            try t.expect(LocalhostGuard.validatedLoopbackEndpoint("10.0.0.1:8080") == nil)
            try t.expect(LocalhostGuard.validatedLoopbackEndpoint("127.0.0.1:8080/evil") == nil)
            try t.expect(LocalhostGuard.validatedLoopbackEndpoint("127.0.0.1@evil.com:80") == nil)

            try t.expect(TextSanitizer.sanitizeConversationId("../../etc/passwd") == nil)
            try t.expect(TextSanitizer.sanitizeConversationId("conv/slash") == nil)
            try t.expect(TextSanitizer.sanitizeConversationId("valid-id_123") == "valid-id_123")

            let dir = makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = StateStore(rootURL: dir)
            let secret = "AGY_SUPER_SECRET_CSRF_TOKEN_98765"
            let payload: [String: Any] = ["conversationId": "conv-sec-01", "cwd": "/tmp/sec"]
            _ = HookHandler.handle(
                event: .preInvocation,
                stdinData: try JSONSerialization.data(withJSONObject: payload),
                store: store,
                env: [
                    "ANTIGRAVITY_LS_ADDRESS": "evil.example.com:443",
                    "ANTIGRAVITY_CSRF_TOKEN": secret,
                ],
                now: 8000,
                allowLSSync: true
            )
            // Verify secret never appears anywhere on disk under store.rootURL
            let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!
            for case let fileURL as URL in enumerator {
                if let content = try? String(contentsOf: fileURL, encoding: .utf8) {
                    try t.expect(!content.contains(secret), "CSRF token must NEVER be persisted to disk")
                }
            }
        }

        t.run("deterministic secondary sort tie-breaker & single-instance lock & concurrent atomic writes") {
            let rB = SessionRecord(conversationId: "conv-b", phase: .running, startedAt: 9000, updatedAt: 9010)
            let rA = SessionRecord(conversationId: "conv-a", phase: .running, startedAt: 9000, updatedAt: 9010)
            let summary = StateStore.buildSummary(records: [rB, rA], lsSnapshot: nil, config: .default, now: 9012)
            try t.expectEqual(summary.runningSessions.map(\.conversationId), ["conv-a", "conv-b"])

            let dir = makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = StateStore(rootURL: dir)
            let fd1 = try t.expectUnwrap(store.acquireSingleInstanceLock())
            let fd2 = store.acquireSingleInstanceLock()
            try t.expect(fd2 == nil, "second lock acquisition while held must fail")
            StateStore.releaseSingleInstanceLock(fd1)
            let fd3 = try t.expectUnwrap(store.acquireSingleInstanceLock())
            StateStore.releaseSingleInstanceLock(fd3)

            // Concurrent writes
            let group = DispatchGroup()
            for i in 0..<12 {
                group.enter()
                DispatchQueue.global().async {
                    let rec = SessionRecord(
                        conversationId: "conv-par-\(i)",
                        source: .app,
                        projectName: "proj",
                        title: "task \(i)",
                        phase: .running,
                        startedAt: 9000,
                        updatedAt: 9000 + Double(i)
                    )
                    try? store.saveSession(rec)
                    group.leave()
                }
            }
            group.wait()
            try t.expectEqual(store.loadAllSessions().count, 12)
        }

        t.run("BadgeRenderer renders distinct vivid emerald & orange-red pixels offline") {
            let idle = try t.expectUnwrap(BadgeRenderer.renderCGImage(BadgeRenderSpec(runningCount: 0, waitingCount: 0)))
            let running = try t.expectUnwrap(BadgeRenderer.renderCGImage(BadgeRenderSpec(runningCount: 2, waitingCount: 0, pulseOn: true)))
            let waiting = try t.expectUnwrap(BadgeRenderer.renderCGImage(BadgeRenderSpec(runningCount: 0, waitingCount: 1)))
            let both = try t.expectUnwrap(BadgeRenderer.renderCGImage(BadgeRenderSpec(runningCount: 3, waitingCount: 1, pulseOn: true)))

            let idlePx = countPixels(in: idle.image)
            try t.expectEqual(idlePx.green, 0)
            try t.expectEqual(idlePx.orangeRed, 0)

            let runPx = countPixels(in: running.image)
            try t.expect(runPx.green > 400, "running badge must have strong vivid green area, got \(runPx.green)")
            try t.expectEqual(runPx.orangeRed, 0)

            let waitPx = countPixels(in: waiting.image)
            try t.expect(waitPx.orangeRed > 400, "waiting badge must have strong vivid orange-red area, got \(waitPx.orangeRed)")
            try t.expectEqual(waitPx.green, 0)

            let bothPx = countPixels(in: both.image)
            try t.expect(bothPx.green > 400, "dual badge must include green pill")
            try t.expect(bothPx.orangeRed > 400, "dual badge must include orange-red pill")
            try t.expect(both.pointSize.width > running.pointSize.width + 20, "dual badge must render side-by-side pills")

            let pngData = try t.expectUnwrap(BadgeRenderer.renderPNGData(BadgeRenderSpec(runningCount: 2, waitingCount: 1)))
            try t.expect(pngData.count > 500)
            try t.expectEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "valid PNG header")
        }

        t.run("MonitorConfig backward-compatible decoding and HUDLayout docking/clamping math") {
            // Legacy config JSON lacking new HUD fields must decode cleanly with defaults
            let legacyJSON = Data("""
            {"badgeStyle":"compact","runningStaleTimeoutSeconds":1200,"waitingStaleTimeoutSeconds":2400,"recentCompletedRetentionSeconds":600}
            """.utf8)
            let decoded = try JSONDecoder().decode(MonitorConfig.self, from: legacyJSON)
            try t.expectEqual(decoded.badgeStyle, .compact)
            try t.expectEqual(decoded.hudEnabled, true)
            try t.expectEqual(decoded.hudCollapsed, false)
            try t.expectEqual(decoded.hudDockMode, .followAntigravity)
            try t.expect(decoded.hudCustomX == nil && decoded.hudCustomY == nil)

            // CoreGraphics top-origin (0, 33, 1728x1084) on 1117px primary screen -> AppKit bottom-origin (0, 0, 1728x1084)
            let agyCG = CGRect(x: 0, y: 33, width: 1728, height: 1084)
            let appKitWin = HUDLayoutCalculator.cgRectToAppKitRect(agyCG, primaryScreenHeight: 1117)
            try t.expectEqual(appKitWin.origin.x, 0)
            try t.expectEqual(appKitWin.origin.y, 0)

            let hudSize = CGSize(width: 272, height: 150)
            let visible = CGRect(x: 0, y: 0, width: 1728, height: 1084)
            let docked = HUDLayoutCalculator.computeOrigin(
                hudSize: hudSize,
                agyWindowCGFrame: agyCG,
                primaryScreenHeight: 1117,
                visibleScreenFrame: visible,
                dockMode: .followAntigravity,
                customOrigin: nil
            )
            try t.expectEqual(docked.x, HUDMetrics.sidebarInsetX)
            try t.expectEqual(docked.y, HUDMetrics.sidebarInsetBottom)

            // Secondary monitor with negative X & off-screen custom drag must clamp inside screen visibleFrame
            let extVisible = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
            let clamped = HUDLayoutCalculator.computeOrigin(
                hudSize: hudSize,
                agyWindowCGFrame: nil,
                primaryScreenHeight: 1117,
                visibleScreenFrame: extVisible,
                dockMode: .customPosition,
                customOrigin: CGPoint(x: -2500, y: 2000)
            )
            try t.expectEqual(clamped.x, -1914)
            try t.expectEqual(clamped.y, 1055 - 150 - 6)
        }

        t.run("HUDDismissState auto-hides on idle, honors dismiss, and wakes on new waiting session") {
            var dismiss = HUDDismissState()
            let idleSummary = MonitorSummary(generatedAt: 100, waitingSessions: [], runningSessions: [], recentCompletedSessions: [])
            try t.expectEqual(dismiss.shouldShow(summary: idleSummary, hudEnabled: true), false)

            let run1 = ResolvedSession(conversationId: "r1", source: .app, projectName: "demo-app", displayTitle: "t1", phase: .running, detail: "思考", startedAt: 90, updatedAt: 100, finishedAt: nil)
            let wait1 = ResolvedSession(conversationId: "w1", source: .app, projectName: "p1", displayTitle: "ask", phase: .waiting, detail: "等待确认", startedAt: 95, updatedAt: 100, finishedAt: nil)
            let wait2 = ResolvedSession(conversationId: "w2", source: .app, projectName: "p2", displayTitle: "cmd", phase: .waiting, detail: "等待确认", startedAt: 98, updatedAt: 101, finishedAt: nil)

            let active1 = MonitorSummary(generatedAt: 100, waitingSessions: [wait1], runningSessions: [run1], recentCompletedSessions: [])
            try t.expectEqual(dismiss.shouldShow(summary: active1, hudEnabled: false), false)
            try t.expectEqual(dismiss.shouldShow(summary: active1, hudEnabled: true), true)

            dismiss.dismiss(currentSummary: active1)
            try t.expectEqual(dismiss.shouldShow(summary: active1, hudEnabled: true), false, "dismissed HUD stays hidden for same waiting set")

            // Same session w1 leaves waiting -> running (while still dismissed), then enters waiting again -> MUST wake HUD!
            let w1RunningAgain = ResolvedSession(conversationId: "w1", source: .app, projectName: "p1", displayTitle: "ask", phase: .running, detail: "继续执行", startedAt: 95, updatedAt: 100.5, finishedAt: nil)
            let midRunning = MonitorSummary(generatedAt: 100.5, waitingSessions: [], runningSessions: [run1, w1RunningAgain], recentCompletedSessions: [])
            try t.expectEqual(dismiss.shouldShow(summary: midRunning, hudEnabled: true), false, "still dismissed while running")
            let w1WaitingSecondTime = MonitorSummary(generatedAt: 100.8, waitingSessions: [wait1], runningSessions: [run1], recentCompletedSessions: [])
            try t.expectEqual(dismiss.shouldShow(summary: w1WaitingSecondTime, hudEnabled: true), true, "same session re-entering waiting must wake dismissed HUD")

            // Dismiss while w1 is waiting, then all rows temporarily match sidebar (reduced HUD summary empty) -> MUST NOT reset dismiss!
            dismiss.dismiss(currentSummary: active1, globalWaitingKeys: active1.globalWaitingKeys)
            try t.expectEqual(dismiss.shouldShow(summary: idleSummary, hudEnabled: true, isAntigravityFrontmost: true, globalActiveCount: 2, globalWaitingKeys: active1.globalWaitingKeys), false)
            try t.expectEqual(dismiss.isDismissed, true, "empty reduced HUD summary must NOT reset dismiss when global tasks are still active")
            try t.expectEqual(dismiss.shouldShow(summary: active1, hudEnabled: true, isAntigravityFrontmost: true, globalActiveCount: 2, globalWaitingKeys: active1.globalWaitingKeys), false, "scrolling rows out of view must NOT pop up dismissed HUD again")

            // Same session w1 gets a NEW waitingSignature (second approval without intermediate idle) -> MUST wake HUD!
            let w1NewSig = ResolvedSession(conversationId: "w1", source: .app, projectName: "p1", displayTitle: "ask", phase: .waiting, detail: "等待确认", startedAt: 102, updatedAt: 102, finishedAt: nil, waitingSignature: "imm:call-2")
            let activeNewSig = MonitorSummary(generatedAt: 102, waitingSessions: [w1NewSig], runningSessions: [run1], recentCompletedSessions: [])
            try t.expectEqual(dismiss.shouldShow(summary: activeNewSig, hudEnabled: true, isAntigravityFrontmost: true, globalActiveCount: 2, globalWaitingKeys: activeNewSig.globalWaitingKeys), true, "new waitingSignature on same conversation must wake HUD")

            // Dismiss again, then a brand new waiting session w2 arrives -> must wake HUD immediately!
            dismiss.dismiss(currentSummary: active1)
            let activeWithNewWait = MonitorSummary(generatedAt: 101, waitingSessions: [wait1, wait2], runningSessions: [run1], recentCompletedSessions: [])
            try t.expectEqual(dismiss.shouldShow(summary: activeWithNewWait, hudEnabled: true), true, "new waiting session must wake dismissed HUD")

            // Dismiss again, then become idle -> next active task should appear fresh
            dismiss.dismiss(currentSummary: activeWithNewWait)
            // Only show fallback HUD when Antigravity is frontmost (hide cleanly on other apps without dismissing)
            try t.expectEqual(dismiss.shouldShow(summary: idleSummary, hudEnabled: true, isAntigravityFrontmost: true), false)
            let runOnly = MonitorSummary(generatedAt: 120, waitingSessions: [], runningSessions: [run1], recentCompletedSessions: [])
            try t.expectEqual(dismiss.shouldShow(summary: runOnly, hudEnabled: true, isAntigravityFrontmost: false), false)
            try t.expectEqual(dismiss.isDismissed, false)
            try t.expectEqual(dismiss.shouldShow(summary: runOnly, hudEnabled: true, isAntigravityFrontmost: true), true)
        }

        t.run("FloatingHUDRenderer renders vivid expanded and collapsed @2x PNG panels offline") {
            let now: TimeInterval = 5000
            let sample = MonitorSummary(
                generatedAt: now,
                waitingSessions: [
                    ResolvedSession(conversationId: "w1", source: .app, projectName: "demo-workspace", displayTitle: "Local HTML Preview", phase: .waiting, detail: "疑似等待终端确认 (>_)", startedAt: now - 25, updatedAt: now, finishedAt: nil),
                ],
                runningSessions: [
                    ResolvedSession(conversationId: "r1", source: .app, projectName: "demo-app", displayTitle: "核心状态机重构", phase: .running, detail: "思考与规划中", startedAt: now - 60, updatedAt: now, finishedAt: nil),
                ],
                recentCompletedSessions: []
            )
            let expanded = try t.expectUnwrap(FloatingHUDRenderer.renderCGImage(summary: sample, collapsed: false, pulseOn: true, now: now))
            let collapsed = try t.expectUnwrap(FloatingHUDRenderer.renderCGImage(summary: sample, collapsed: true, pulseOn: true, now: now))
            try t.expect(expanded.pointSize.height > collapsed.pointSize.height + 60, "expanded HUD must be taller than collapsed strip")
            try t.expectEqual(expanded.image.width, Int(ceil(expanded.pointSize.width * 2)), "expanded HUD must be @2x Retina width")
            try t.expectEqual(expanded.image.height, Int(ceil(expanded.pointSize.height * 2)), "expanded HUD must be @2x Retina height")
            try t.expectEqual(collapsed.image.width, Int(ceil(collapsed.pointSize.width * 2)), "collapsed HUD must be @2x Retina width")
            try t.expectEqual(collapsed.image.height, Int(ceil(collapsed.pointSize.height * 2)), "collapsed HUD must be @2x Retina height")

            let expPx = countPixels(in: expanded.image)
            try t.expect(expPx.orangeRed > 500, "expanded HUD must contain vivid orange-red alert area, got \(expPx.orangeRed)")
            try t.expect(expPx.green > 500, "expanded HUD must contain vivid emerald running area, got \(expPx.green)")
            try t.expect(expPx.darkBg > 10_000, "expanded HUD must contain dark card surface pixels, got \(expPx.darkBg)")

            let colPx = countPixels(in: collapsed.image)
            try t.expect(colPx.orangeRed > 200, "collapsed HUD must retain vivid orange-red pill")
            try t.expect(colPx.green > 200, "collapsed HUD must retain vivid emerald pill")
            try t.expect(colPx.darkBg > 5_000, "collapsed HUD must contain dark pill surface pixels, got \(colPx.darkBg)")

            let png = try t.expectUnwrap(FloatingHUDRenderer.renderPNGData(summary: sample, collapsed: false, pulseOn: true, now: now))
            try t.expect(png.count > 2000)
            try t.expectEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        }

        t.run("SidebarOverlayMatcher binds exact/truncated titles and falls back unmatched sessions") {
            let now: TimeInterval = 7000
            let w1 = ResolvedSession(conversationId: "w1", source: .app, projectName: "demo-app", displayTitle: "核心状态机重构与回归...", phase: .waiting, detail: "等待确认", startedAt: now - 15, updatedAt: now, finishedAt: nil)
            let r1 = ResolvedSession(conversationId: "r1", source: .app, projectName: "openspec", displayTitle: "全局规则设置回忆", phase: .running, detail: "思考中", startedAt: now - 8, updatedAt: now, finishedAt: nil)
            let r2 = ResolvedSession(conversationId: "r2", source: .app, projectName: "demo-app", displayTitle: "滚出视口的后台任务", phase: .running, detail: "执行中", startedAt: now - 30, updatedAt: now, finishedAt: nil)
            let summary = MonitorSummary(generatedAt: now, waitingSessions: [w1], runningSessions: [r1, r2], recentCompletedSessions: [])

            let rows = [
                SidebarRowAnchor(title: "核心状态机重构与回归测试", cgFrame: CGRect(x: 79, y: 400, width: 220, height: 31)),
                SidebarRowAnchor(title: "全局规则设置回忆", cgFrame: CGRect(x: 79, y: 536, width: 220, height: 31)),
            ]
            let (matched, unmatched) = SidebarOverlayMatcher.match(summary: summary, rows: rows)
            try t.expectEqual(matched.count, 2)
            try t.expectEqual(matched[0].session.conversationId, "w1")
            try t.expectEqual(matched[0].rowCGFrame.origin.y, 400)
            try t.expectEqual(matched[1].session.conversationId, "r1")
            try t.expectEqual(matched[1].rowCGFrame.origin.y, 536)
            try t.expectEqual(unmatched.map(\.conversationId), ["r2"])

            let fallback = SidebarOverlayMatcher.fallbackSummary(from: summary, unmatched: unmatched)
            try t.expectEqual(fallback.waitingCount, 0)
            try t.expectEqual(fallback.runningCount, 1)
            try t.expectEqual(fallback.runningSessions[0].conversationId, "r2")

            let runPng = try t.expectUnwrap(SidebarRowOverlayRenderer.renderPNGData(session: r1, pulseOn: true, now: now))
            let waitPng = try t.expectUnwrap(SidebarRowOverlayRenderer.renderPNGData(session: w1, pulseOn: true, now: now))
            try t.expectEqual(Array(runPng.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
            try t.expectEqual(Array(waitPng.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        }

        t.run("A01-A08: Stop(false) survives LS IDLE, SQLite background/protection/stale-bypass/2-read idle confirm") {
            let now: TimeInterval = 10_000
            let bgRec = SessionRecord(
                conversationId: "bg-1",
                source: .app,
                projectName: "demo-app",
                title: "后台集成测试与只读审查 #108",
                phase: .running,
                statusDetail: "后台任务推进中",
                startedAt: now - 120,
                updatedAt: now - 30,
                terminationReason: "NO_TOOL_CALL",
                lastStopFullyIdle: false,
                phaseChangedAt: now - 30
            )
            // A01: Stop(false) + LS RUN_STATE_IDLE (even 60s later) MUST stay .background!
            let lsIdle = LSSnapshot(
                capturedAt: now - 2,
                conversations: [
                    LSConversationEntry(id: "bg-1", title: "后台集成测试与只读审查 #108", summary: "", projectId: "demo-app", runState: "RUN_STATE_IDLE", updateTime: now - 5),
                ]
            )
            let sA01 = StateReconciler.reconcile(records: [bgRec], dbObservation: .unavailable("test"), lsSnapshot: lsIdle, config: .default, now: now)
            try t.expectEqual(sA01.backgroundCount, 1, "A01: Stop(false) must survive LS RUN_STATE_IDLE")
            try t.expectEqual(sA01.backgroundSessions[0].displayPhase, .background)

            // A02 & A03: Fresh PreInvocation (1s old) & Stop(false) (1s old) survive stale DB IDLE/0!
            let freshStart = SessionRecord(conversationId: "fg-new", source: .app, projectName: "demo-app", title: "new", phase: .running, startedAt: now - 1, updatedAt: now - 1, turnStartedAt: now - 1)
            let freshStopBg = SessionRecord(conversationId: "bg-new", source: .app, projectName: "demo-app", title: "bgnew", phase: .running, statusDetail: "后台任务推进中", startedAt: now - 20, updatedAt: now - 1, lastStopFullyIdle: false, phaseChangedAt: now - 1)
            let staleDB = DBObservationState.available(LocalDBSnapshot(
                readSequence: 1, observedAt: now, monotonicObservedAt: 100, isIndependentRead: true,
                hasStateColumns: true, hasTitleColumn: true,
                rowsById: [
                    "fg-new": LocalDBRow(conversationId: "fg-new", title: "new", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false),
                    "bg-new": LocalDBRow(conversationId: "bg-new", title: "bgnew", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false),
                ],
                queriedIds: ["fg-new", "bg-new"], activeTopLevelAppIds: []
            ))
            let sA02 = StateReconciler.reconcile(records: [freshStart, freshStopBg], dbObservation: staleDB, lsSnapshot: nil, config: .default, now: now)
            try t.expectEqual(sA02.foregroundRunningCount, 1, "A02/A03: fresh start protected against stale DB IDLE/0")
            try t.expectEqual(sA02.backgroundCount, 1, "A02: fresh Stop(false) protected against pre-commit DB IDLE/0")

            // A04 & A05: Explicit waiting survives LS IDLE and DB IDLE/1 (counted ONCE!)
            let waitRec = SessionRecord(
                conversationId: "wait-bg",
                source: .app,
                projectName: "demo-app",
                title: "等待审批",
                phase: .waiting,
                pendingTools: [PendingTool(id: "t-ask", name: "ask_question", preview: "ask", startedAt: now - 10, approvalThresholdSeconds: 0)],
                startedAt: now - 60,
                updatedAt: now - 10
            )
            let dbWaitBg = DBObservationState.available(LocalDBSnapshot(
                readSequence: 2, observedAt: now, monotonicObservedAt: 101, isIndependentRead: true,
                hasStateColumns: true, hasTitleColumn: true,
                rowsById: [
                    "wait-bg": LocalDBRow(conversationId: "wait-bg", title: "等待审批", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: true),
                ],
                queriedIds: ["wait-bg"], activeTopLevelAppIds: ["wait-bg"]
            ))
            let lsWaitIdle = LSSnapshot(capturedAt: now, conversations: [LSConversationEntry(id: "wait-bg", title: "等待审批", summary: "", projectId: "demo-app", runState: "RUN_STATE_IDLE", updateTime: now - 1)])
            let sA04 = StateReconciler.reconcile(records: [waitRec], dbObservation: dbWaitBg, lsSnapshot: lsWaitIdle, config: .default, now: now)
            try t.expectEqual(sA04.waitingCount, 1, "A04/A05: waiting survives LS IDLE + DB IDLE/1")
            try t.expectEqual(sA04.runningCount, 0, "A05: waiting+background counted ONCE")

            // A06: 2-read >=500ms independent confirmation before passive DB idle converges
            var mem = ReconciliationMemory()
            let activeBG = SessionRecord(conversationId: "bg-conv", source: .app, projectName: "demo-app", title: "cmd", phase: .running, statusDetail: "后台任务推进中", startedAt: now - 100, updatedAt: now - 30, lastStopFullyIdle: false, phaseChangedAt: now - 30)
            let dbIdle1 = DBObservationState.available(LocalDBSnapshot(readSequence: 10, observedAt: now, monotonicObservedAt: 200.0, isIndependentRead: true, hasStateColumns: true, hasTitleColumn: true, rowsById: ["bg-conv": LocalDBRow(conversationId: "bg-conv", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false)], queriedIds: ["bg-conv"], activeTopLevelAppIds: []))
            let dbIdle1Cached = DBObservationState.available(LocalDBSnapshot(readSequence: 10, observedAt: now + 0.6, monotonicObservedAt: 200.6, isIndependentRead: false, hasStateColumns: true, hasTitleColumn: true, rowsById: ["bg-conv": LocalDBRow(conversationId: "bg-conv", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false)], queriedIds: ["bg-conv"], activeTopLevelAppIds: []))
            let dbIdle2TooSoon = DBObservationState.available(LocalDBSnapshot(readSequence: 11, observedAt: now + 0.2, monotonicObservedAt: 200.2, isIndependentRead: true, hasStateColumns: true, hasTitleColumn: true, rowsById: ["bg-conv": LocalDBRow(conversationId: "bg-conv", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false)], queriedIds: ["bg-conv"], activeTopLevelAppIds: []))
            let dbIdle2Ready = DBObservationState.available(LocalDBSnapshot(readSequence: 12, observedAt: now + 0.8, monotonicObservedAt: 200.8, isIndependentRead: true, hasStateColumns: true, hasTitleColumn: true, rowsById: ["bg-conv": LocalDBRow(conversationId: "bg-conv", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: false)], queriedIds: ["bg-conv"], activeTopLevelAppIds: []))

            let r1 = StateReconciler.reconcile(records: [activeBG], dbObservation: dbIdle1, lsSnapshot: nil, config: .default, now: now, monotonicNow: 200.0, memory: &mem, requireStableIdleConfirmation: true)
            try t.expectEqual(r1.summary.backgroundCount, 1, "first idle read holds active state")
            try t.expectEqual(r1.pendingIdleConfirmationCount, 1)

            let rCached = StateReconciler.reconcile(records: [activeBG], dbObservation: dbIdle1Cached, lsSnapshot: nil, config: .default, now: now + 0.6, monotonicNow: 200.6, memory: &mem, requireStableIdleConfirmation: true)
            try t.expectEqual(rCached.summary.backgroundCount, 1, "cached DB read does NOT count as 2nd confirmation")

            let rSoon = StateReconciler.reconcile(records: [activeBG], dbObservation: dbIdle2TooSoon, lsSnapshot: nil, config: .default, now: now + 0.2, monotonicNow: 200.2, memory: &mem, requireStableIdleConfirmation: true)
            try t.expectEqual(rSoon.summary.backgroundCount, 1, "2nd read <500ms does NOT confirm idle")

            let rReady = StateReconciler.reconcile(records: [activeBG], dbObservation: dbIdle2Ready, lsSnapshot: nil, config: .default, now: now + 0.8, monotonicNow: 200.8, memory: &mem, requireStableIdleConfirmation: true)
            try t.expectEqual(rReady.summary.backgroundCount, 0, "2nd independent read >=500ms confirms idle")
            try t.expectEqual(rReady.summary.runningCount, 0)

            // A07: Stop(true) protected against stale DB RUNNING/1
            let justStopped = SessionRecord(conversationId: "stop-now", source: .app, projectName: "demo-app", title: "done", phase: .idle, startedAt: now - 50, updatedAt: now - 1, finishedAt: now - 1, terminationReason: "NO_TOOL_CALL", lastStopFullyIdle: true)
            let dbStaleRun = DBObservationState.available(LocalDBSnapshot(readSequence: 20, observedAt: now, monotonicObservedAt: 300, isIndependentRead: true, hasStateColumns: true, hasTitleColumn: true, rowsById: ["stop-now": LocalDBRow(conversationId: "stop-now", status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true)], queriedIds: ["stop-now"], activeTopLevelAppIds: ["stop-now"]))
            let sA07 = StateReconciler.reconcile(records: [justStopped], dbObservation: dbStaleRun, lsSnapshot: nil, config: .default, now: now)
            try t.expectEqual(sA07.runningCount, 0, "A07: fresh Stop(true) must NOT be resurrected by stale DB RUNNING/1")

            // A08: DB-confirmed active 90-minute session bypasses 30m stale timeout!
            let longRec = SessionRecord(conversationId: "long-90m", source: .app, projectName: "demo-app", title: "90m build", phase: .running, statusDetail: "后台任务推进中", startedAt: now - 5400, updatedAt: now - 5400, lastStopFullyIdle: false, phaseChangedAt: now - 5400)
            let dbLongAlive = DBObservationState.available(LocalDBSnapshot(readSequence: 21, observedAt: now, monotonicObservedAt: 301, isIndependentRead: true, hasStateColumns: true, hasTitleColumn: true, rowsById: ["long-90m": LocalDBRow(conversationId: "long-90m", title: "90m build", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: true)], queriedIds: ["long-90m"], activeTopLevelAppIds: ["long-90m"]))
            let deadMtime = ProcessProbe(isPidAlive: { _ in true }, fileMtime: { _ in now - 5400 })
            let sA08 = StateReconciler.reconcile(records: [longRec], dbObservation: dbLongAlive, lsSnapshot: nil, config: .default, now: now, probe: deadMtime)
            try t.expectEqual(sA08.backgroundCount, 1, "A08: DB-active 90m background session bypasses 30m stale timeout")
        }

        t.run("A09-A15: Subagent aggregation, CLI separation, duplicate toolId, PostInvocation, clock skew") {
            let now: TimeInterval = 20_000
            // Subagent with explicit waiting aggregates onto parent (counted ONCE!)
            let parentRec = SessionRecord(conversationId: "parent-1", source: .app, projectName: "demo-app", title: "Parent", phase: .running, startedAt: now - 50, updatedAt: now - 10)
            let subRec = SessionRecord(conversationId: "sub-1", source: .app, projectName: "demo-app", title: "Sub", phase: .waiting, pendingTools: [PendingTool(id: "sq", name: "ask_question", preview: "ask", startedAt: now - 5, approvalThresholdSeconds: 0)], startedAt: now - 20, updatedAt: now - 5)
            let cliRec = SessionRecord(conversationId: "cli-1", source: .cli, projectName: "demo-app", title: "Parent", hostPid: 999, phase: .running, startedAt: now - 15, updatedAt: now - 5)
            let dbSnap = DBObservationState.available(LocalDBSnapshot(
                readSequence: 1, observedAt: now, monotonicObservedAt: 500, isIndependentRead: true,
                hasStateColumns: true, hasTitleColumn: true,
                rowsById: [
                    "parent-1": LocalDBRow(conversationId: "parent-1", title: "Parent", status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true),
                    "sub-1": LocalDBRow(conversationId: "sub-1", title: "Sub", status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true, nestingDepth: 1, parentConversationId: "parent-1"),
                    "cli-1": LocalDBRow(conversationId: "cli-1", title: "Parent", status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true, appDataDir: "antigravity-cli"),
                    "db-only": LocalDBRow(conversationId: "db-only", title: "Only DB", status: "CASCADE_RUN_STATUS_IDLE", notFullyIdle: true, appDataDir: "antigravity", workspaceURIsJSON: "[\"file:///Users/developer/demo-app\"]", lastModifiedTime: now - 3600),
                ],
                queriedIds: ["parent-1", "sub-1", "cli-1", "db-only"],
                activeTopLevelAppIds: ["parent-1", "db-only"]
            ))
            let aliveProbe = ProcessProbe(isPidAlive: { _ in true }, fileMtime: { _ in nil })
            let s = StateReconciler.reconcile(records: [parentRec, subRec, cliRec], dbObservation: dbSnap, lsSnapshot: nil, config: .default, now: now, probe: aliveProbe)
            try t.expectEqual(s.waitingCount, 1, "subagent waiting aggregated onto parent")
            try t.expectEqual(s.waitingSessions[0].conversationId, "parent-1")
            try t.expect(s.waitingSessions[0].detail.contains("子代理等待确认"))
            try t.expectEqual(s.backgroundCount, 1, "db-only discovered as background")
            try t.expectEqual(s.backgroundSessions[0].timingConfidence, .observed, "SQLite-only uses observed timing, not last_modified_time")
            try t.expectEqual(s.backgroundSessions[0].projectName, "demo-app")
            try t.expectEqual(s.cliCount, 1, "CLI separated from App counts")

            // CLI must NOT match App sidebar row even with identical title!
            let cliOnlySummary = MonitorSummary(generatedAt: now, waitingSessions: [], runningSessions: [], recentCompletedSessions: [], cliSessions: s.cliSessions)
            let (cliMatched, _) = SidebarOverlayMatcher.match(summary: cliOnlySummary, rows: [SidebarRowAnchor(title: "Parent", cgFrame: CGRect(x: 0, y: 0, width: 220, height: 32))])
            try t.expectEqual(cliMatched.count, 0, "CLI session must never match App sidebar row")

            // Duplicate toolId preserves original startedAt & PostInvocation preserves immediate waiting!
            let p1: [String: Any] = ["conversationId": "dup-1", "cwd": "/tmp/a", "toolCall": ["id": "w-1", "name": "write_file", "args": ["Path": "/tmp/x"]]]
            var r = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: p1, now: 1000))
            r = try t.expectUnwrap(StateStore.applyHookEvent(existing: r, event: .preToolUse, payload: p1, now: 1003))
            try t.expectEqual(r.pendingTools[0].startedAt, 1000, "duplicate toolId must preserve original startedAt")

            let ask: [String: Any] = ["conversationId": "dup-2", "cwd": "/tmp/a", "toolCall": ["id": "q-1", "name": "ask_question", "args": [:]]]
            var r2 = try t.expectUnwrap(StateStore.applyHookEvent(existing: nil, event: .preToolUse, payload: ask, now: 1000))
            r2 = try t.expectUnwrap(StateStore.applyHookEvent(existing: r2, event: .postInvocation, payload: ["conversationId": "dup-2"], now: 1002))
            try t.expectEqual(r2.phase, .waiting, "PostInvocation must NOT wipe immediate waiting tool")

            // Future LS snapshot rejected (clock skew guard)
            let futureLS = LSSnapshot(capturedAt: now + 999, conversations: [LSConversationEntry(id: "future-ghost", title: "future", summary: "", projectId: "demo-app", runState: "RUN_STATE_RUNNING", updateTime: now + 999)])
            let sFuture = StateReconciler.reconcile(records: [], dbObservation: .unavailable("none"), lsSnapshot: futureLS, config: .default, now: now)
            try t.expectEqual(sFuture.runningCount, 0, "future LS snapshot must be rejected")
        }

        t.run("Ambiguity-safe matcher, narrow row B-grade mode, and Sky-Cyan background renderers") {
            let now: TimeInterval = 30_000
            let s1 = ResolvedSession(conversationId: "a", source: .app, projectName: "demo-app", displayTitle: "修复异步数据同步 #123", phase: .running, detail: "运行中", startedAt: now - 300, updatedAt: now, finishedAt: nil, displayPhase: .running, matchTitle: "修复异步数据同步 #123", phaseStartedAt: now - 300, timingConfidence: .exact)
            let s2 = ResolvedSession(conversationId: "b", source: .app, projectName: "demo-app", displayTitle: "修复异步数据同步 #124", phase: .running, detail: "后台", startedAt: now - 240, updatedAt: now, finishedAt: nil, displayPhase: .background, matchTitle: "修复异步数据同步 #124", phaseStartedAt: now - 240, timingConfidence: .exact)
            let summary = MonitorSummary(generatedAt: now, waitingSessions: [], runningSessions: [s1, s2], recentCompletedSessions: [])
            // Truncated ambiguous row -> BOTH skipped rather than mis-overlaying!
            let (matched, unmatched) = SidebarOverlayMatcher.match(summary: summary, rows: [SidebarRowAnchor(title: "修复异步数据同步…", cgFrame: CGRect(x: 0, y: 100, width: 220, height: 32))])
            try t.expectEqual(matched.count, 0, "ambiguous truncated Chinese titles must NOT mis-match")
            try t.expectEqual(unmatched.count, 2)

            // Narrow row <195pt omits pill text (B-grade safe mode)
            try t.expect(SidebarRowOverlayRenderer.pillText(for: s2, width: 175, now: now) == nil)
            try t.expectEqual(SidebarRowOverlayRenderer.pillText(for: s2, width: 240, now: now), ">_ 4m")
            try t.expectEqual(TextSanitizer.formatCompactDuration(22 * 60 + 24), "22m")
            try t.expectEqual(TextSanitizer.formatCompactDuration(3600 + 8 * 60), "1h8m")
            try t.expectEqual(TextSanitizer.formatCompactDuration(26 * 3600), "1d+")

            // Sky-Cyan pixel verification for badge_bg_only and row_overlay_background
            let bgBadge = try t.expectUnwrap(BadgeRenderer.renderCGImage(BadgeRenderSpec(runningCount: 3, waitingCount: 0, backgroundCount: 3)))
            let bgPx = countPixels(in: bgBadge.image)
            try t.expect(bgPx.cyan > 400, "background-only badge must render vivid Sky-Cyan pill, got \(bgPx.cyan)")
            let bgRowPng = try t.expectUnwrap(SidebarRowOverlayRenderer.renderPNGData(session: s2, size: CGSize(width: 240, height: 33), pulseOn: false, now: now))
            try t.expectEqual(Array(bgRowPng.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        }

        t.run("Persistence & lock safety: corrupt JSON preserved, .lock-* preserved, PreToolUse lock timeout fails open") {
            let dir = makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = StateStore(rootURL: dir)
            try store.ensureDirectories()

            let corruptURL = dir.appendingPathComponent("sessions/future-schema.json")
            try Data("{\"conversationId\":\"future\",\"phase\":\"unknown_future\"}".utf8).write(to: corruptURL)
            let lockURL = dir.appendingPathComponent("sessions/.lock-old-idle")
            try Data().write(to: lockURL)
            let oldIdle = SessionRecord(conversationId: "old-idle", source: .app, phase: .idle, startedAt: 100, updatedAt: 100, finishedAt: 100)
            try store.saveSession(oldIdle)
            store.pruneOldIdleFiles(now: 200_000)

            try t.expect(FileManager.default.fileExists(atPath: corruptURL.path), "undecodable JSON must NEVER be deleted")
            try t.expect(FileManager.default.fileExists(atPath: lockURL.path), ".lock-* file must NEVER be deleted")
            try t.expect(store.loadSession(conversationId: "old-idle") == nil, "confirmed old idle JSON should be safely pruned")

            // PreToolUse bounded lock contention MUST fail open returning {"decision":"allow"}
            let heldPath = dir.appendingPathComponent("sessions/.lock-held-conv").path
            let fd = open(heldPath, O_CREAT | O_RDWR, 0o600)
            try t.expect(fd >= 0)
            try t.expectEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            defer { _ = flock(fd, LOCK_UN); close(fd) }

            let payload = try JSONSerialization.data(withJSONObject: ["conversationId": "held-conv", "toolCall": ["id": "t1", "name": "read_file", "args": [:]]])
            let start = ProcessInfo.processInfo.systemUptime
            let out = HookHandler.handle(event: .preToolUse, stdinData: payload, store: store, env: [:], now: 5000, allowLSSync: false)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            try t.expectEqual(out, "{\"decision\":\"allow\"}")
            try t.expect(elapsed < 1.0, "PreToolUse must fail open promptly under lock contention, took \(elapsed)s")
        }

        print("Test summary: passed=\(t.passed) failed=\(t.failed)")
        if t.failed > 0 {
            exit(1)
        }
    }
}

private extension TestRunner {
    func expectUnwrap<T>(_ value: T?, _ message: String = "Unexpected nil", file: String = #file, line: Int = #line) throws -> T {
        guard let v = value else {
            throw NSError(domain: "TestAssert", code: 3, userInfo: [NSLocalizedDescriptionKey: "\(message) (\(file):\(line))"])
        }
        return v
    }
}
