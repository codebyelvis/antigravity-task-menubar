import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum SidebarRowOverlayRenderer {
    public static let minWidthForPill: CGFloat = 195.0
    public static let minWidthForDurationPill: CGFloat = 220.0

    public static func pillText(for session: ResolvedSession, width: CGFloat, now: TimeInterval) -> String? {
        guard width >= minWidthForPill else { return nil }
        let elapsed: String?
        if session.timingConfidence == .exact, let start = session.phaseStartedAt ?? (session.startedAt > 0 ? session.startedAt : nil), start <= now {
            elapsed = TextSanitizer.formatCompactDuration(now - start)
        } else {
            elapsed = nil
        }

        switch session.displayPhase {
        case .waiting:
            if width >= minWidthForDurationPill, let e = elapsed {
                return "! \(e)"
            }
            return "!"
        case .background:
            if width >= minWidthForDurationPill, let e = elapsed {
                return ">_ \(e)"
            }
            return ">_"
        case .running:
            if let e = elapsed {
                return "● \(e)"
            }
            return "●"
        case .idle:
            return nil
        }
    }

    public static func draw(
        size: CGSize,
        session: ResolvedSession,
        pulseOn: Bool,
        now: TimeInterval,
        titleRightEdgeLocalX: CGFloat? = nil
    ) {
        let bounds = CGRect(origin: .zero, size: size)
        let phase = session.displayPhase
        guard phase != .idle else { return }

        let emerald = NSColor(srgbRed: 0.063, green: 0.780, blue: 0.525, alpha: 1.0)
        let skyCyan = NSColor(srgbRed: 0.055, green: 0.647, blue: 0.914, alpha: 1.0)
        let orangeRed = NSColor(srgbRed: 0.965, green: 0.360, blue: 0.130, alpha: 1.0)

        let accent: NSColor
        let fillAlpha: CGFloat
        let strokeAlpha: CGFloat
        let lineWidth: CGFloat
        let isDashed: Bool

        switch phase {
        case .waiting:
            accent = orangeRed
            fillAlpha = 0.16
            strokeAlpha = pulseOn ? 0.95 : 0.72
            lineWidth = 2.0
            isDashed = false
        case .background:
            accent = skyCyan
            fillAlpha = 0.09
            strokeAlpha = 0.85
            lineWidth = 1.6
            isDashed = true
        case .running, .idle:
            accent = emerald
            fillAlpha = 0.09
            strokeAlpha = 0.82
            lineWidth = 1.6
            isDashed = false
        }

        // Translucent tint + crisp border around the sidebar row (dashed for background >_ tasks)
        let insetRect = bounds.insetBy(dx: 1.0, dy: 1.0)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 7.0, yRadius: 7.0)
        accent.withAlphaComponent(fillAlpha).setFill()
        path.fill()
        if isDashed {
            let pattern: [CGFloat] = [5.0, 3.0]
            path.setLineDash(pattern, count: pattern.count, phase: 0)
        }
        accent.withAlphaComponent(strokeAlpha).setStroke()
        path.lineWidth = lineWidth
        path.stroke()

        // Left accent bar for instant peripheral scanning (always visible even in B-grade narrow rows)
        let barW: CGFloat = (phase == .waiting) ? 3.5 : 3.0
        let barRect = CGRect(
            x: insetRect.minX + 1.5,
            y: insetRect.minY + 4.0,
            width: barW,
            height: max(6.0, insetRect.height - 8.0)
        )
        accent.setFill()
        NSBezierPath(roundedRect: barRect, xRadius: barW / 2.0, yRadius: barW / 2.0).fill()

        // B-grade safe mode: omit right pill on narrow rows or when known title frame would be overlapped.
        // No 10px gradient fade mask — we never blur over Issue numbers or title text.
        guard let badgeText = pillText(for: session, width: size.width, now: now) else {
            return
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let textSize = (badgeText as NSString).size(withAttributes: attrs)
        let pillW = ceil(textSize.width) + 10.0
        let pillH = min(19.0, max(16.0, size.height - 8.0))
        let pillX = max(insetRect.minX + 10.0, insetRect.maxX - pillW - 4.0)
        let pillY = floor((size.height - pillH) / 2.0)

        if let titleRight = titleRightEdgeLocalX, titleRight + 6.0 > pillX {
            // Known title occupies the trailing slot -> stay in clean B-grade border + left-bar mode.
            return
        }

        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: pillRect.insetBy(dx: -1.0, dy: -0.5), xRadius: (pillH + 1.0) / 2.0, yRadius: (pillH + 1.0) / 2.0).fill()

        accent.setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2.0, yRadius: pillH / 2.0).fill()

        let textRect = CGRect(
            x: pillRect.minX + floor((pillW - textSize.width) / 2.0),
            y: pillRect.minY + floor((pillH - textSize.height) / 2.0) - 0.5,
            width: ceil(textSize.width) + 1.0,
            height: ceil(textSize.height)
        )
        (badgeText as NSString).draw(in: textRect, withAttributes: attrs)
    }

    public static func renderPNGData(
        session: ResolvedSession,
        size: CGSize = CGSize(width: 240, height: 33),
        pulseOn: Bool = true,
        now: TimeInterval = 1015,
        titleRightEdgeLocalX: CGFloat? = nil
    ) -> Data? {
        let scale: CGFloat = 2.0
        let pixelW = Int(ceil(size.width * scale))
        let pixelH = Int(ceil(size.height * scale))
        guard pixelW > 0, pixelH > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.clear(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        ctx.translateBy(x: 0, y: CGFloat(pixelH))
        ctx.scaleBy(x: scale, y: -scale)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        let prev = NSGraphicsContext.current
        NSGraphicsContext.current = nsCtx
        defer { NSGraphicsContext.current = prev }
        draw(
            size: size,
            session: session,
            pulseOn: pulseOn,
            now: now,
            titleRightEdgeLocalX: titleRightEdgeLocalX
        )
        nsCtx.flushGraphics()

        guard let img = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

public struct AXWindowIdentity: Sendable, Equatable {
    public var title: String
    public var frame: CGRect

    public init(title: String, frame: CGRect) {
        self.title = title
        self.frame = frame
    }
}

public struct AXScanResult: Sendable {
    public var generation: UInt64
    public var pid: pid_t
    public var windowIdentity: AXWindowIdentity?
    public var capturedAtMonotonic: TimeInterval
    public var rows: [SidebarRowAnchor]
}

private final class ClickThroughRowPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class RowOverlayView: NSView {
    override var isFlipped: Bool { true }
    var session: ResolvedSession?
    var titleRightEdgeLocalX: CGFloat?
    var pulseOn: Bool = false

    override func draw(_ dirtyRect: NSRect) {
        guard let session else { return }
        SidebarRowOverlayRenderer.draw(
            size: bounds.size,
            session: session,
            pulseOn: pulseOn,
            now: Date().timeIntervalSince1970,
            titleRightEdgeLocalX: titleRightEdgeLocalX
        )
    }
}

/// Strictly read-only macOS Accessibility API scanner for Antigravity sidebar rows.
/// Zero writes to target app, zero CDP, zero network.
public enum AntigravitySidebarAXScanner {
    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public static func scanVisibleSidebarRows(
        pid: pid_t,
        generation: UInt64,
        maxWallSeconds: Double = 0.40
    ) -> AXScanResult {
        let startMono = ProcessInfo.processInfo.systemUptime
        guard AXIsProcessTrusted(), pid > 0 else {
            return AXScanResult(
                generation: generation,
                pid: pid,
                windowIdentity: nil,
                capturedAtMonotonic: startMono,
                rows: []
            )
        }

        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.15)

        guard let targetWin = selectTargetWindow(axApp: axApp),
              let winFrame = readCGFrame(targetWin),
              winFrame.width >= 400, winFrame.height >= 300 else {
            return AXScanResult(
                generation: generation,
                pid: pid,
                windowIdentity: nil,
                capturedAtMonotonic: startMono,
                rows: []
            )
        }

        var titleRef: CFTypeRef?
        let winTitle: String
        if AXUIElementCopyAttributeValue(targetWin, kAXTitleAttribute as CFString, &titleRef) == .success,
           let s = titleRef as? String {
            winTitle = s
        } else {
            winTitle = ""
        }
        let identity = AXWindowIdentity(title: winTitle, frame: winFrame)

        let sidebarMaxX = winFrame.minX + min(360.0, winFrame.width * 0.42)
        let visibleMinY = winFrame.minY + 54.0
        let visibleMaxY = winFrame.maxY - 12.0

        var results: [SidebarRowAnchor] = []
        var visited = 0
        let maxVisited = 2200
        let deadline = startMono + maxWallSeconds

        func walk(_ el: AXUIElement, depth: Int) {
            if visited >= maxVisited || depth > 34 || ProcessInfo.processInfo.systemUptime >= deadline {
                return
            }
            visited += 1

            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
            let role = (roleRef as? String) ?? ""

            // Prune right-hand conversation pane subtrees early for low CPU.
            if depth >= 10, let frame = readCGFrame(el), frame.width > 0 {
                if frame.minX > sidebarMaxX + 24.0 {
                    return
                }
            }

            if role == "AXLink" {
                if let frame = readCGFrame(el),
                   frame.minX >= winFrame.minX,
                   frame.maxX <= sidebarMaxX + 20.0,
                   frame.width >= 100.0,
                   frame.height >= 18.0,
                   frame.height <= 46.0,
                   frame.minY >= visibleMinY,
                   frame.maxY <= visibleMaxY {
                    let extracted = extractRowTitleAndFrame(el, rowFrame: frame)
                    if !extracted.title.isEmpty {
                        results.append(SidebarRowAnchor(
                            title: extracted.title,
                            cgFrame: frame,
                            titleFrame: extracted.titleFrame
                        ))
                    }
                    return
                }
            }

            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else {
                return
            }
            for child in children {
                walk(child, depth: depth + 1)
            }
        }

        walk(targetWin, depth: 0)
        return AXScanResult(
            generation: generation,
            pid: pid,
            windowIdentity: identity,
            capturedAtMonotonic: ProcessInfo.processInfo.systemUptime,
            rows: results
        )
    }

    private static func selectTargetWindow(axApp: AXUIElement) -> AXUIElement? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &winRef) == .success,
               let win = winRef,
               CFGetTypeID(win) == AXUIElementGetTypeID() {
                let el = win as! AXUIElement
                if let f = readCGFrame(el), f.width >= 400, f.height >= 300 {
                    return el
                }
            }
        }
        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let wins = winsRef as? [AXUIElement] {
            return wins.first(where: { el in
                guard let f = readCGFrame(el) else { return false }
                return f.width >= 400 && f.height >= 300
            })
        }
        return nil
    }

    private static func readCGFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func extractRowTitleAndFrame(_ el: AXUIElement, rowFrame: CGRect) -> (title: String, titleFrame: CGRect?) {
        var bestTitle = ""
        for attr in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
               let str = ref as? String {
                let cleaned = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    bestTitle = cleaned
                    break
                }
            }
        }

        var titleFrame: CGRect?
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                var valRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(child, kAXValueAttribute as CFString, &valRef) == .success,
                   let str = valRef as? String {
                    let cleaned = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        if bestTitle.isEmpty {
                            bestTitle = cleaned
                        }
                        if let cf = readCGFrame(child),
                           cf.width > 10,
                           cf.maxX <= rowFrame.maxX + 4.0 {
                            titleFrame = cf
                            break
                        }
                    }
                }
            }
        }
        return (bestTitle, titleFrame)
    }
}

@MainActor
public final class SidebarRowOverlayController {
    private let axQueue = DispatchQueue(label: "com.elvis.agy-task-menubar.ax", qos: .utility)
    private var pool: [(panel: ClickThroughRowPanel, view: RowOverlayView)] = []

    private var contextGeneration: UInt64 = 0
    private var isScanning: Bool = false
    private var pendingRescan: Bool = false
    private var lastScanCompletedMonotonic: TimeInterval = 0
    private var lastValidRows: [SidebarRowAnchor] = []
    private var lastValidWindowIdentity: AXWindowIdentity?
    private var lastValidPid: pid_t = 0
    private var lastValidAtMonotonic: TimeInterval = 0

    public private(set) var lastFocusedWindowCGFrame: CGRect?
    public var onScanUpdated: (() -> Void)?

    public init() {}

    public func hideAll() {
        for item in pool {
            if item.panel.isVisible {
                item.panel.orderOut(nil)
            }
        }
    }

    public func invalidateAndHide() {
        contextGeneration &+= 1
        lastValidRows = []
        lastValidWindowIdentity = nil
        lastValidPid = 0
        lastValidAtMonotonic = 0
        lastFocusedWindowCGFrame = nil
        hideAll()
    }

    /// Requests a background AX scan if eligible and not throttled. Never blocks MainActor.
    public func scheduleScanIfNeeded(
        hasEligibleAppSessions: Bool,
        config: MonitorConfig,
        frontmostPid: pid_t?,
        force: Bool = false
    ) {
        guard config.rowOverlayEnabled,
              hasEligibleAppSessions,
              let pid = frontmostPid, pid > 0,
              AntigravitySidebarAXScanner.isAccessibilityTrusted() else {
            return
        }

        let mono = ProcessInfo.processInfo.systemUptime
        if isScanning {
            pendingRescan = true
            return
        }
        if !force && lastScanCompletedMonotonic > 0 && (mono - lastScanCompletedMonotonic) < 1.5 {
            return
        }

        if pid != lastValidPid && lastValidPid != 0 {
            invalidateAndHide()
        }

        isScanning = true
        pendingRescan = false
        let gen = contextGeneration
        let targetPid = pid

        axQueue.async { [weak self] in
            let result = AntigravitySidebarAXScanner.scanVisibleSidebarRows(
                pid: targetPid,
                generation: gen
            )
            Task { @MainActor [weak self] in
                self?.handleScanResult(result)
            }
        }
    }

    private func handleScanResult(_ result: AXScanResult) {
        isScanning = false
        lastScanCompletedMonotonic = ProcessInfo.processInfo.systemUptime

        // Commit guard: discard stale frames if context changed, app switched, or result expired.
        guard result.generation == contextGeneration else {
            if pendingRescan {
                pendingRescan = false
                onScanUpdated?()
            }
            return
        }

        let age = ProcessInfo.processInfo.systemUptime - result.capturedAtMonotonic
        guard age <= 1.5,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == result.pid,
              let name = front.localizedName,
              name == "Antigravity" || name == "Antigravity IDE" else {
            if pendingRescan {
                pendingRescan = false
                onScanUpdated?()
            }
            return
        }

        if let prevWin = lastValidWindowIdentity,
           let nextWin = result.windowIdentity,
           prevWin != nextWin {
            contextGeneration &+= 1
        }

        lastValidPid = result.pid
        lastValidWindowIdentity = result.windowIdentity
        lastValidRows = result.rows
        lastValidAtMonotonic = result.capturedAtMonotonic
        lastFocusedWindowCGFrame = result.windowIdentity?.frame

        onScanUpdated?()
    }

    /// Applies cached valid AX geometry against the LATEST summary on MainActor.
    /// Returns the reduced fallback summary for the corner HUD.
    public func applyOverlays(
        summary: MonitorSummary,
        config: MonitorConfig,
        isAntigravityFrontmost: Bool,
        frontmostPid: pid_t?,
        pulseOn: Bool
    ) -> MonitorSummary {
        let includeCLI = config.showCliInHUD
        let eligibleApp = (summary.waitingSessions + summary.runningSessions)
            .filter { !$0.isSubagent && $0.source != .cli }

        guard config.rowOverlayEnabled,
              isAntigravityFrontmost,
              let pid = frontmostPid,
              !eligibleApp.isEmpty else {
            hideAll()
            return SidebarOverlayMatcher.fallbackSummary(from: summary, unmatched: eligibleApp, includeCLI: includeCLI)
        }

        let mono = ProcessInfo.processInfo.systemUptime
        let geometryValid = (pid == lastValidPid)
            && !lastValidRows.isEmpty
            && (mono - lastValidAtMonotonic) <= 3.5

        guard geometryValid else {
            hideAll()
            return SidebarOverlayMatcher.fallbackSummary(from: summary, unmatched: eligibleApp, includeCLI: includeCLI)
        }

        let (matched, unmatched) = SidebarOverlayMatcher.match(summary: summary, rows: lastValidRows)
        guard !matched.isEmpty else {
            hideAll()
            return SidebarOverlayMatcher.fallbackSummary(from: summary, unmatched: unmatched, includeCLI: includeCLI)
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080.0
        ensurePoolCapacity(matched.count)

        for (idx, item) in matched.enumerated() {
            let slot = pool[idx]
            let expandedCG = item.rowCGFrame.insetBy(dx: -2.0, dy: -1.0)
            let appKitRect = HUDLayoutCalculator.cgRectToAppKitRect(expandedCG, primaryScreenHeight: primaryHeight)
            let titleRightLocal: CGFloat? = item.titleCGFrame.map { $0.maxX - expandedCG.minX }

            slot.view.session = item.session
            slot.view.titleRightEdgeLocalX = titleRightLocal
            slot.view.pulseOn = (item.session.displayPhase == .waiting) ? pulseOn : false

            let cur = slot.panel.frame
            let delta = abs(cur.origin.x - appKitRect.origin.x)
                + abs(cur.origin.y - appKitRect.origin.y)
                + abs(cur.size.width - appKitRect.size.width)
                + abs(cur.size.height - appKitRect.size.height)
            if delta >= 0.5 {
                slot.panel.setFrame(appKitRect, display: true)
                slot.view.frame = CGRect(origin: .zero, size: appKitRect.size)
            }
            slot.view.needsDisplay = true
            if !slot.panel.isVisible {
                slot.panel.orderFrontRegardless()
            }
        }

        if pool.count > matched.count {
            for idx in matched.count..<pool.count {
                if pool[idx].panel.isVisible {
                    pool[idx].panel.orderOut(nil)
                }
            }
        }

        return SidebarOverlayMatcher.fallbackSummary(from: summary, unmatched: unmatched, includeCLI: includeCLI)
    }

    private func ensurePoolCapacity(_ count: Int) {
        while pool.count < count {
            let rect = CGRect(x: 0, y: 0, width: 220, height: 32)
            let panel = ClickThroughRowPanel(
                contentRect: rect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.hidesOnDeactivate = false

            let view = RowOverlayView(frame: CGRect(origin: .zero, size: rect.size))
            panel.contentView = view
            pool.append((panel, view))
        }
    }
}
