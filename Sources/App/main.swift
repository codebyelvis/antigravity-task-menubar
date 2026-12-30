import AppKit
import Foundation

private func printUsage() {
    let text = """
    Usage:
      agy-task-menubar                          Run persistent macOS menu bar monitor
      agy-task-menubar --hook <Event>           Process an official AGY lifecycle hook from stdin
      agy-task-menubar --sync-ls                Perform one-shot read-only local LS snapshot sync
      agy-task-menubar --status [--json]        Print aggregated active task summary
      agy-task-menubar --clear                  Reset active/stale local task state
      agy-task-menubar --render-preview <dir>   Render @2x Retina badge PNG previews offline
      agy-task-menubar --check-ax               Print whether macOS Accessibility permission is granted
    """
    print(text)
}

private func runHookMode(eventRaw: String, store: StateStore) -> Int32 {
    guard let event = HookEvent.parse(eventRaw) else {
        print("{}")
        return 0
    }
    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    let allowLS = (ProcessInfo.processInfo.environment["AGY_TASK_MONITOR_DISABLE_LS_SYNC"] != "1")
    let out = HookHandler.handle(
        event: event,
        stdinData: stdinData,
        store: store,
        allowLSSync: allowLS
    )
    print(out)
    return 0
}

private func runStatusMode(asJSON: Bool, store: StateStore) -> Int32 {
    let coordinator = StateCoordinator(store: store)
    let summary = coordinator.evaluateOnce(config: store.loadConfig())
    if asJSON {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(summary), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    } else {
        print("waiting=\(summary.waitingCount) running=\(summary.runningCount) foreground=\(summary.foregroundRunningCount) background=\(summary.backgroundCount) cli=\(summary.cliCount) recent_completed=\(summary.recentCompletedSessions.count)")
        for s in summary.waitingSessions {
            print("  [WAITING] [\(s.projectName)] \(s.displayTitle) (\(s.detail))")
        }
        for s in summary.foregroundRunningSessions {
            print("  [RUNNING] [\(s.projectName)] \(s.displayTitle) (\(s.detail))")
        }
        for s in summary.backgroundSessions {
            print("  [BACKGROUND] [\(s.projectName)] \(s.displayTitle) (\(s.detail))")
        }
        for s in summary.cliSessions {
            print("  [CLI] [\(s.projectName)] \(s.displayTitle) (\(s.detail))")
        }
    }
    return 0
}

private func runRenderPreview(outputDir: String) -> Int32 {
    let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
    } catch {
        fputs("Failed to create preview dir: \(error)\n", stderr)
        return 1
    }

    let cases: [(String, BadgeRenderSpec)] = [
        ("badge_idle.png", BadgeRenderSpec(runningCount: 0, waitingCount: 0, style: .pill, pulseOn: false)),
        ("badge_running.png", BadgeRenderSpec(runningCount: 2, waitingCount: 0, style: .pill, pulseOn: true)),
        ("badge_bg_only.png", BadgeRenderSpec(runningCount: 3, waitingCount: 0, backgroundCount: 3, style: .pill, pulseOn: false)),
        ("badge_waiting.png", BadgeRenderSpec(runningCount: 0, waitingCount: 1, style: .pill, pulseOn: false)),
        ("badge_both.png", BadgeRenderSpec(runningCount: 3, waitingCount: 1, style: .pill, pulseOn: true)),
        ("badge_both_compact.png", BadgeRenderSpec(runningCount: 3, waitingCount: 1, style: .compact, pulseOn: false)),
    ]

    for (filename, spec) in cases {
        guard let png = BadgeRenderer.renderPNGData(spec) else {
            fputs("Failed to render \(filename)\n", stderr)
            return 1
        }
        let target = dirURL.appendingPathComponent(filename)
        do {
            try png.write(to: target)
        } catch {
            fputs("Failed to write \(target.path): \(error)\n", stderr)
            return 1
        }
    }

    // Also render expanded & collapsed floating HUD previews using the exact same renderer.
    let now = Date().timeIntervalSince1970
    let sampleSummary = MonitorSummary(
        generatedAt: now,
        waitingSessions: [
            ResolvedSession(
                conversationId: "preview-wait-1",
                source: .app,
                projectName: "demo-workspace",
                displayTitle: "Local HTML Preview Plugin Optimization",
                phase: .waiting,
                detail: "疑似等待终端确认 (>_): npm run build",
                startedAt: now - 28,
                updatedAt: now - 2,
                finishedAt: nil
            ),
        ],
        runningSessions: [
            ResolvedSession(
                conversationId: "preview-run-1",
                source: .app,
                projectName: "demo-app",
                displayTitle: "核心状态机重构与回归测试",
                phase: .running,
                detail: "思考与规划中",
                startedAt: now - 78,
                updatedAt: now - 1,
                finishedAt: nil,
                displayPhase: .running,
                phaseStartedAt: now - 78,
                timingConfidence: .exact
            ),
            ResolvedSession(
                conversationId: "preview-bg-1",
                source: .app,
                projectName: "demo-app",
                displayTitle: "后台集成测试与只读代码审查 #108",
                phase: .running,
                detail: "后台任务推进中 · >_",
                startedAt: now - 250,
                updatedAt: now - 30,
                finishedAt: nil,
                displayPhase: .background,
                phaseStartedAt: now - 250,
                timingConfidence: .exact
            ),
        ],
        recentCompletedSessions: []
    )
    let hudCases: [(String, Bool)] = [
        ("hud_expanded.png", false),
        ("hud_collapsed.png", true),
    ]
    for (filename, collapsed) in hudCases {
        guard let png = FloatingHUDRenderer.renderPNGData(summary: sampleSummary, collapsed: collapsed, pulseOn: true, now: now) else {
            fputs("Failed to render \(filename)\n", stderr)
            return 1
        }
        let target = dirURL.appendingPathComponent(filename)
        do {
            try png.write(to: target)
        } catch {
            fputs("Failed to write \(target.path): \(error)\n", stderr)
            return 1
        }
    }

    let rowCases: [(String, ResolvedSession, CGSize)] = [
        ("row_overlay_waiting.png", sampleSummary.waitingSessions[0], CGSize(width: 240, height: 33)),
        ("row_overlay_running.png", sampleSummary.runningSessions[0], CGSize(width: 240, height: 33)),
        ("row_overlay_background.png", sampleSummary.runningSessions[1], CGSize(width: 240, height: 33)),
        ("row_overlay_narrow.png", sampleSummary.runningSessions[1], CGSize(width: 175, height: 33)),
    ]
    for (filename, sess, size) in rowCases {
        guard let png = SidebarRowOverlayRenderer.renderPNGData(session: sess, size: size, pulseOn: true, now: now) else {
            fputs("Failed to render \(filename)\n", stderr)
            return 1
        }
        let target = dirURL.appendingPathComponent(filename)
        do {
            try png.write(to: target)
        } catch {
            fputs("Failed to write \(target.path): \(error)\n", stderr)
            return 1
        }
    }

    print("Rendered \(cases.count + hudCases.count + rowCases.count) previews to \(dirURL.path)")
    return 0
}

@MainActor
private func runMenuBarApp(store: StateStore) -> Int32 {
    guard let lockFd = store.acquireSingleInstanceLock() else {
        fputs("agy-task-menubar is already running (single-instance lock held).\n", stderr)
        return 0
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = MenuBarController(store: store)
    withExtendedLifetime(controller) {
        app.run()
    }
    StateStore.releaseSingleInstanceLock(lockFd)
    return 0
}

let args = Array(CommandLine.arguments.dropFirst())
let store = StateStore()

if args.isEmpty {
    let code = MainActor.assumeIsolated {
        runMenuBarApp(store: store)
    }
    exit(code)
}

switch args[0] {
case "--hook":
    let eventRaw = args.count >= 2 ? args[1] : ""
    exit(runHookMode(eventRaw: eventRaw, store: store))

case "--sync-ls":
    HookHandler.syncLocalLSSnapshotIfAvailable(
        store: store,
        env: ProcessInfo.processInfo.environment,
        now: Date().timeIntervalSince1970
    )
    exit(0)

case "--status":
    let asJSON = args.contains("--json")
    exit(runStatusMode(asJSON: asJSON, store: store))

case "--clear":
    store.clearAllActiveAndStale()
    print("Cleared active/stale local task state.")
    exit(0)

case "--render-preview":
    guard args.count >= 2 else {
        printUsage()
        exit(2)
    }
    exit(runRenderPreview(outputDir: args[1]))

case "--check-ax":
    let trusted = AntigravitySidebarAXScanner.isAccessibilityTrusted()
    print("accessibility_trusted=\(trusted ? "true" : "false")")
    exit(trusted ? 0 : 1)

case "--help", "-h":
    printUsage()
    exit(0)

default:
    fputs("Unknown argument: \(args[0])\n", stderr)
    printUsage()
    exit(2)
}
