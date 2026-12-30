import AppKit
import Darwin
import Foundation

@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private let store: StateStore
    private let coordinator: StateCoordinator
    private let statusItem: NSStatusItem
    private let menu: NSMenu
    private let hudController: FloatingHUDController
    private let rowOverlayController: SidebarRowOverlayController

    private var config: MonitorConfig
    private var latestSummary: MonitorSummary
    private var hasEligibleAppSessions: Bool = false
    private var needsIdleConfirmationRecheck: Bool = false
    private var pulseOn: Bool = false
    private var tickTimer: Timer?
    private var coalesceWorkItem: DispatchWorkItem?
    private var dirWatchSources: [DispatchSourceFileSystemObject] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lastBadgeSpec: BadgeRenderSpec?

    // Anti-starvation refresh state (MainActor-only)
    private var isRefreshing: Bool = false
    private var stateDirty: Bool = true
    private var forceDBNextRefresh: Bool = true
    private var firstDirtyMonotonic: TimeInterval = 0
    private var lastRefreshMonotonic: TimeInterval = 0
    private var lastMinuteBucket: Int = 0
    private var lastActiveLabelHash: String = ""

    public init(store: StateStore) {
        self.store = store
        self.coordinator = StateCoordinator(store: store)
        self.config = store.loadConfig()
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.menu = NSMenu()
        self.hudController = FloatingHUDController()
        self.rowOverlayController = SidebarRowOverlayController()
        self.latestSummary = MonitorSummary(
            generatedAt: Date().timeIntervalSince1970,
            waitingSessions: [],
            runningSessions: [],
            recentCompletedSessions: []
        )
        super.init()

        try? store.ensureDirectories()
        self.menu.delegate = self
        self.statusItem.menu = self.menu

        hudController.onToggleCollapse = { [weak self] in
            self?.handleToggleHUDCollapse()
        }
        hudController.onSessionClick = { [weak self] session in
            self?.focusSession(session)
        }
        hudController.onUserDragged = { [weak self] origin in
            guard let self else { return }
            self.config.hudDockMode = .customPosition
            self.config.hudCustomX = Double(origin.x)
            self.config.hudCustomY = Double(origin.y)
            try? self.store.saveConfig(self.config)
        }

        rowOverlayController.onScanUpdated = { [weak self] in
            self?.renderUI(forceBadge: false)
        }

        requestStateRefresh(forceFreshDB: true, immediate: true)
        setupDirectoryWatchers()
        setupWorkspaceObservers()
        startTimer()
    }

    public func stop() {
        coalesceWorkItem?.cancel()
        coalesceWorkItem = nil
        rowOverlayController.invalidateAndHide()
        hudController.hide()
        tickTimer?.invalidate()
        tickTimer = nil
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        tearDownDirectoryWatchers()
    }

    private func isAntigravityFrontmost() -> (isFront: Bool, pid: pid_t?) {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let name = front.localizedName,
              name == "Antigravity" || name == "Antigravity IDE" else {
            return (false, nil)
        }
        return (true, front.processIdentifier)
    }

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let noteName = note.name
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let agy = self.isAntigravityFrontmost()
                    if noteName == NSWorkspace.activeSpaceDidChangeNotification
                        || noteName == NSWorkspace.didHideApplicationNotification
                        || !agy.isFront {
                        self.rowOverlayController.invalidateAndHide()
                        self.hudController.hide()
                    }
                    if noteName == NSWorkspace.didActivateApplicationNotification && agy.isFront {
                        self.requestStateRefresh(forceFreshDB: true, immediate: true)
                        self.rowOverlayController.scheduleScanIfNeeded(
                            hasEligibleAppSessions: self.hasEligibleAppSessions,
                            config: self.config,
                            frontmostPid: agy.pid,
                            force: true
                        )
                    }
                }
            }
            workspaceObservers.append(obs)
        }
    }

    private func startTimer() {
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleTick()
            }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        self.tickTimer = timer
    }

    private func handleTick() {
        let mono = ProcessInfo.processInfo.systemUptime
        let hasActive = latestSummary.totalActiveCount > 0 || latestSummary.cliCount > 0

        if needsIdleConfirmationRecheck {
            requestStateRefresh(forceFreshDB: true, immediate: true)
            return
        }

        if hasActive {
            let refreshInterval = 2.0
            if (mono - lastRefreshMonotonic) >= refreshInterval {
                requestStateRefresh(forceFreshDB: false, immediate: true)
            }

            if latestSummary.waitingCount > 0 {
                pulseOn.toggle()
                renderUI(forceBadge: false)
            } else {
                // Only redraw running/background overlays when compact duration text changes (e.g. seconds/minute tick).
                let labelKey = currentCompactLabelKey()
                if labelKey != lastActiveLabelHash {
                    lastActiveLabelHash = labelKey
                    renderUI(forceBadge: false)
                }
            }

            let agy = isAntigravityFrontmost()
            if agy.isFront {
                rowOverlayController.scheduleScanIfNeeded(
                    hasEligibleAppSessions: hasEligibleAppSessions,
                    config: config,
                    frontmostPid: agy.pid,
                    force: false
                )
            }

            let minuteBucket = Int(Date().timeIntervalSince1970) / 60
            if minuteBucket != lastMinuteBucket {
                lastMinuteBucket = minuteBucket
                coordinator.pruneOldIdleFilesAsync()
            }
        } else {
            // Completely idle: check SQLite every 5s to discover SQLite-only sessions with near-0% CPU.
            if stateDirty || (mono - lastRefreshMonotonic) >= 5.0 {
                requestStateRefresh(forceFreshDB: false, immediate: true)
            }
        }
    }

    private func currentCompactLabelKey() -> String {
        let now = Date().timeIntervalSince1970
        let parts = (latestSummary.waitingSessions + latestSummary.runningSessions).map { s in
            let text = SidebarRowOverlayRenderer.pillText(for: s, width: 240, now: now) ?? ""
            return "\(s.conversationId):\(s.displayPhase.rawValue):\(text)"
        }
        return parts.joined(separator: "|")
    }

    private func tearDownDirectoryWatchers() {
        for src in dirWatchSources {
            src.cancel()
        }
        dirWatchSources.removeAll()
    }

    private func setupDirectoryWatchers() {
        tearDownDirectoryWatchers()
        for url in [store.rootURL, store.sessionsURL] {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: DispatchQueue.main
            )
            source.setEventHandler { [weak self] in
                let flags = source.data
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if flags.contains(.rename) || flags.contains(.delete) {
                        self.setupDirectoryWatchers()
                    }
                    self.scheduleCoalescedRefresh(forceFreshDB: true)
                }
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            dirWatchSources.append(source)
        }
    }

    /// Anti-starvation event coalescing: 80ms leading, 250ms trailing, 500ms ceiling.
    private func scheduleCoalescedRefresh(forceFreshDB: Bool) {
        let mono = ProcessInfo.processInfo.systemUptime
        stateDirty = true
        if forceFreshDB {
            forceDBNextRefresh = true
        }
        if firstDirtyMonotonic == 0 {
            firstDirtyMonotonic = mono
            coalesceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.requestStateRefresh(forceFreshDB: false, immediate: true)
                }
            }
            coalesceWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: item)
            return
        }

        let elapsed = mono - firstDirtyMonotonic
        if elapsed >= 0.50 {
            coalesceWorkItem?.cancel()
            coalesceWorkItem = nil
            requestStateRefresh(forceFreshDB: false, immediate: true)
            return
        }

        coalesceWorkItem?.cancel()
        let remaining = min(0.25, max(0.02, 0.50 - elapsed))
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.requestStateRefresh(forceFreshDB: false, immediate: true)
            }
        }
        coalesceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: item)
    }

    private func requestStateRefresh(forceFreshDB: Bool, immediate: Bool) {
        if forceFreshDB {
            forceDBNextRefresh = true
        }
        if !immediate {
            scheduleCoalescedRefresh(forceFreshDB: forceFreshDB)
            return
        }
        guard !isRefreshing else {
            stateDirty = true
            return
        }

        coalesceWorkItem?.cancel()
        coalesceWorkItem = nil
        firstDirtyMonotonic = 0
        stateDirty = false
        let useFreshDB = forceDBNextRefresh
        forceDBNextRefresh = false
        isRefreshing = true
        lastRefreshMonotonic = ProcessInfo.processInfo.systemUptime

        let cfg = config
        coordinator.refreshAsync(config: cfg, forceFreshDB: useFreshDB) { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRefreshing = false
                let prevKey = self.activeIdentityKey(self.latestSummary)
                self.latestSummary = snap.summary
                self.hasEligibleAppSessions = snap.hasEligibleAppSessions
                self.needsIdleConfirmationRecheck = snap.needsIdleConfirmationRecheck
                let nextKey = self.activeIdentityKey(snap.summary)
                let changed = (prevKey != nextKey)

                self.lastActiveLabelHash = self.currentCompactLabelKey()
                self.renderUI(forceBadge: changed)

                let agy = self.isAntigravityFrontmost()
                if agy.isFront && snap.hasEligibleAppSessions && changed {
                    self.rowOverlayController.scheduleScanIfNeeded(
                        hasEligibleAppSessions: true,
                        config: self.config,
                        frontmostPid: agy.pid,
                        force: true
                    )
                } else if !snap.hasEligibleAppSessions {
                    self.rowOverlayController.invalidateAndHide()
                }

                if self.stateDirty {
                    self.scheduleCoalescedRefresh(forceFreshDB: false)
                }
            }
        }
    }

    private func activeIdentityKey(_ summary: MonitorSummary) -> String {
        let items = (summary.waitingSessions + summary.runningSessions + summary.cliSessions).map {
            "\($0.conversationId):\($0.displayPhase.rawValue):\($0.waitingSignature)"
        }
        return items.joined(separator: ",")
    }

    private func renderUI(forceBadge: Bool) {
        let summary = latestSummary
        let agy = isAntigravityFrontmost()
        updateStatusButton(summary: summary, force: forceBadge)
        let fallbackSummary = rowOverlayController.applyOverlays(
            summary: summary,
            config: config,
            isAntigravityFrontmost: agy.isFront,
            frontmostPid: agy.pid,
            pulseOn: pulseOn
        )
        hudController.update(
            summary: fallbackSummary,
            config: config,
            pulseOn: summary.waitingCount > 0 ? pulseOn : false,
            isAntigravityFrontmost: agy.isFront,
            globalActiveCount: summary.totalActiveCount,
            globalWaitingKeys: summary.globalWaitingKeys,
            sharedFocusedWindowCGFrame: rowOverlayController.lastFocusedWindowCGFrame
        )
    }

    private func updateStatusButton(summary: MonitorSummary, force: Bool) {
        guard let button = statusItem.button else { return }
        let spec = BadgeRenderSpec(
            runningCount: summary.runningCount,
            waitingCount: summary.waitingCount,
            backgroundCount: summary.backgroundCount,
            style: config.badgeStyle,
            pulseOn: summary.waitingCount > 0 ? pulseOn : false
        )
        if force || lastBadgeSpec != spec {
            lastBadgeSpec = spec
            if let img = BadgeRenderer.renderNSImage(spec) {
                button.image = img
                button.title = ""
            } else {
                button.image = nil
                button.title = "AGY \(summary.runningCount)/\(summary.waitingCount)"
            }
        }

        if summary.totalActiveCount == 0 && summary.cliCount == 0 {
            button.toolTip = "AGY 任务监控 · 当前无活跃后台任务"
        } else {
            var tip = "待确认 \(summary.waitingCount) · 主回合 \(summary.foregroundRunningCount) · 后台 \(summary.backgroundCount)"
            if summary.cliCount > 0 {
                tip += " · CLI \(summary.cliCount)"
            }
            button.toolTip = tip
        }
    }

    // MARK: - NSMenuDelegate

    public func menuWillOpen(_ menu: NSMenu) {
        requestStateRefresh(forceFreshDB: true, immediate: true)
        rebuildMenu(summary: latestSummary)
    }

    private func rebuildMenu(summary: MonitorSummary) {
        menu.removeAllItems()
        let now = Date().timeIntervalSince1970

        let headerTitle: String
        if summary.totalActiveCount == 0 && summary.cliCount == 0 {
            headerTitle = "AGY 任务监控 · 当前全部空闲"
        } else {
            var h = "AGY · 活跃 \(summary.totalActiveCount)（待确认 \(summary.waitingCount) · 主回合 \(summary.foregroundRunningCount) · 后台 \(summary.backgroundCount)）"
            if summary.cliCount > 0 {
                h += " · CLI \(summary.cliCount)"
            }
            headerTitle = h
        }
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        if !summary.waitingSessions.isEmpty {
            let section = NSMenuItem(title: "🟠 待确认 / 等待操作（\(summary.waitingCount)）", action: nil, keyEquivalent: "")
            section.isEnabled = false
            menu.addItem(section)
            for s in summary.waitingSessions {
                addSessionItem(s, icon: "🟠", now: now)
            }
            menu.addItem(NSMenuItem.separator())
        }

        let fgSessions = summary.foregroundRunningSessions
        if !fgSessions.isEmpty {
            let section = NSMenuItem(title: "🟢 主回合运行中（\(fgSessions.count)）", action: nil, keyEquivalent: "")
            section.isEnabled = false
            menu.addItem(section)
            for s in fgSessions {
                addSessionItem(s, icon: "🟢", now: now)
            }
            menu.addItem(NSMenuItem.separator())
        }

        if !summary.backgroundSessions.isEmpty {
            let section = NSMenuItem(title: "🔵 后台任务推进中 · >_（\(summary.backgroundCount)）", action: nil, keyEquivalent: "")
            section.isEnabled = false
            menu.addItem(section)
            for s in summary.backgroundSessions {
                addSessionItem(s, icon: "🔵", now: now)
            }
            menu.addItem(NSMenuItem.separator())
        }

        if !summary.cliSessions.isEmpty {
            let section = NSMenuItem(title: "⚪ CLI / 独立终端任务（\(summary.cliCount)）", action: nil, keyEquivalent: "")
            section.isEnabled = false
            menu.addItem(section)
            for s in summary.cliSessions {
                addSessionItem(s, icon: "⚪", now: now)
            }
            menu.addItem(NSMenuItem.separator())
        }

        if !summary.recentCompletedSessions.isEmpty {
            let section = NSMenuItem(title: "✅ 最近完成（15分钟内）", action: nil, keyEquivalent: "")
            section.isEnabled = false
            menu.addItem(section)
            for s in summary.recentCompletedSessions {
                addSessionItem(s, icon: "✅", now: now)
            }
            menu.addItem(NSMenuItem.separator())
        }

        let openAgy = NSMenuItem(title: "切换到 Antigravity", action: #selector(handleOpenAntigravity), keyEquivalent: "")
        openAgy.target = self
        menu.addItem(openAgy)

        let rowOverlayTrusted = AntigravitySidebarAXScanner.isAccessibilityTrusted()
        let rowOverlayTitle: String
        if !config.rowOverlayEnabled {
            rowOverlayTitle = "任务行级贴片高亮：已关闭（点击开启）"
        } else if rowOverlayTrusted {
            rowOverlayTitle = "✓ 任务行级贴片高亮：已开启（自动吸附对应行）"
        } else {
            rowOverlayTitle = "⚠️ 任务行级贴片高亮：待授辅助功能权限（点击打开设置）"
        }
        let rowOverlayItem = NSMenuItem(
            title: rowOverlayTitle,
            action: rowOverlayTrusted || !config.rowOverlayEnabled ? #selector(handleToggleRowOverlay) : #selector(handleOpenAccessibilitySettings),
            keyEquivalent: ""
        )
        rowOverlayItem.target = self
        menu.addItem(rowOverlayItem)

        let hudToggleTitle = config.hudEnabled
            ? "左侧栏兜底浮条：已开启（点击关闭）"
            : "左侧栏兜底浮条：已关闭（点击开启）"
        let hudToggle = NSMenuItem(title: hudToggleTitle, action: #selector(handleToggleHUDEnabled), keyEquivalent: "")
        hudToggle.target = self
        menu.addItem(hudToggle)

        let cliHudTitle = config.showCliInHUD
            ? "✓ 左下角浮条显示 CLI 任务"
            : "左下角浮条显示 CLI 任务（默认折叠到菜单）"
        let cliHudItem = NSMenuItem(title: cliHudTitle, action: #selector(handleToggleShowCLIInHUD), keyEquivalent: "")
        cliHudItem.target = self
        menu.addItem(cliHudItem)

        let hudCollapseTitle = config.hudCollapsed
            ? "浮条展开：切换为任务列表"
            : "浮条折叠：切换为单行胶囊"
        let hudCollapse = NSMenuItem(title: hudCollapseTitle, action: #selector(handleToggleHUDCollapse), keyEquivalent: "")
        hudCollapse.target = self
        menu.addItem(hudCollapse)

        let hudDockTitle = config.hudDockMode == .followAntigravity
            ? "✓ 自动吸附 Antigravity 左侧栏"
            : "恢复自动吸附 Antigravity 左侧栏"
        let hudDock = NSMenuItem(title: hudDockTitle, action: #selector(handleResetHUDDock), keyEquivalent: "")
        hudDock.target = self
        menu.addItem(hudDock)

        let styleLabel = config.badgeStyle == .pill
            ? "切换徽标样式：当前「高饱和胶囊」"
            : "切换徽标样式：当前「紧凑数字」"
        let toggleStyle = NSMenuItem(title: styleLabel, action: #selector(handleToggleStyle), keyEquivalent: "")
        toggleStyle.target = self
        menu.addItem(toggleStyle)

        let clearItem = NSMenuItem(title: "清空活跃/过期状态", action: #selector(handleClearStale), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出 AGY 任务监控", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func addSessionItem(_ session: ResolvedSession, icon: String, now: TimeInterval) {
        let elapsed: String
        if session.displayPhase == .idle, let done = session.finishedAt {
            elapsed = "\(TextSanitizer.formatDuration(now - done))前"
        } else if session.timingConfidence == .exact, let ps = session.phaseStartedAt, ps <= now {
            elapsed = TextSanitizer.formatDuration(now - ps)
        } else if session.timingConfidence == .observed, let ps = session.phaseStartedAt, ps <= now {
            elapsed = "已观测 \(TextSanitizer.formatDuration(now - ps))"
        } else {
            elapsed = "进行中"
        }

        let title = "\(icon) [\(session.projectName)] \(session.displayTitle)"
        let sub = "    \(session.source.label) · \(session.detail.isEmpty ? session.displayPhase.rawValue : session.detail) · \(elapsed)"

        let item = NSMenuItem(title: title, action: #selector(handleSessionClicked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = session
        item.toolTip = "点击切换到 Antigravity 并复制会话标题"

        let attr = NSMutableAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]
        )
        attr.append(NSAttributedString(
            string: "\n" + sub,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        ))
        item.attributedTitle = attr
        menu.addItem(item)
    }

    @objc private func handleSessionClicked(_ sender: NSMenuItem) {
        if let session = sender.representedObject as? ResolvedSession {
            focusSession(session)
        } else {
            activateApp(for: .app)
        }
    }

    private func focusSession(_ session: ResolvedSession) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(session.displayTitle, forType: .string)
        activateApp(for: session.source)
    }

    @objc private func handleToggleRowOverlay() {
        config.rowOverlayEnabled.toggle()
        if !config.rowOverlayEnabled {
            rowOverlayController.invalidateAndHide()
        }
        try? store.saveConfig(config)
        renderUI(forceBadge: true)
    }

    @objc private func handleOpenAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func handleToggleHUDEnabled() {
        config.hudEnabled.toggle()
        if config.hudEnabled {
            hudController.resetDismissAndShow()
        }
        try? store.saveConfig(config)
        renderUI(forceBadge: true)
    }

    @objc private func handleToggleShowCLIInHUD() {
        config.showCliInHUD.toggle()
        try? store.saveConfig(config)
        renderUI(forceBadge: true)
    }

    @objc private func handleToggleHUDCollapse() {
        config.hudCollapsed.toggle()
        try? store.saveConfig(config)
        renderUI(forceBadge: true)
    }

    @objc private func handleResetHUDDock() {
        config.hudDockMode = .followAntigravity
        config.hudCustomX = nil
        config.hudCustomY = nil
        hudController.resetDismissAndShow()
        try? store.saveConfig(config)
        renderUI(forceBadge: true)
    }

    @objc private func handleOpenAntigravity() {
        activateApp(for: .app)
    }

    @objc private func handleToggleStyle() {
        config.badgeStyle = (config.badgeStyle == .pill) ? .compact : .pill
        try? store.saveConfig(config)
        renderUI(forceBadge: true)
    }

    @objc private func handleClearStale() {
        coordinator.clearAllActiveAndStaleAsync(config: config) { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestSummary = snap.summary
                self.hasEligibleAppSessions = snap.hasEligibleAppSessions
                self.needsIdleConfirmationRecheck = false
                self.renderUI(forceBadge: true)
            }
        }
    }

    @objc private func handleQuit() {
        stop()
        NSApplication.shared.terminate(nil)
    }

    private func activateApp(for source: SessionSource) {
        let candidates: [String]
        switch source {
        case .ide:
            candidates = ["/Applications/Antigravity IDE.app", "/Applications/Antigravity.app"]
        default:
            candidates = ["/Applications/Antigravity.app", "/Applications/Antigravity IDE.app"]
        }
        let fm = FileManager.default
        for path in candidates where fm.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            return
        }
    }
}
