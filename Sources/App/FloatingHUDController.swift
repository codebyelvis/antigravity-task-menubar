import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct HUDGeometryLayout: Sendable {
    public var headerRect: CGRect
    public var collapseButtonRect: CGRect
    public var closeButtonRect: CGRect
    public var rowRects: [CGRect]
    public var visibleRows: [ResolvedSession]
    public var hiddenCount: Int
}

public enum FloatingHUDRenderer {
    private static let scale: CGFloat = 2.0

    public static func computeLayout(size: CGSize, summary: MonitorSummary, collapsed: Bool) -> HUDGeometryLayout {
        let headerRect = CGRect(x: 0, y: 0, width: size.width, height: HUDMetrics.headerHeight)
        let closeRect = CGRect(x: size.width - 26, y: 9, width: 18, height: 20)
        let collapseRect = CGRect(x: size.width - 48, y: 9, width: 18, height: 20)

        if collapsed {
            return HUDGeometryLayout(
                headerRect: headerRect,
                collapseButtonRect: collapseRect,
                closeButtonRect: closeRect,
                rowRects: [],
                visibleRows: [],
                hiddenCount: 0
            )
        }

        let (rows, hiddenCount) = HUDLayoutCalculator.visibleSessions(from: summary)
        var rects: [CGRect] = []
        rects.reserveCapacity(rows.count)
        var y = HUDMetrics.headerHeight
        for _ in rows {
            rects.append(CGRect(x: 10, y: y, width: size.width - 20, height: HUDMetrics.rowHeight))
            y += HUDMetrics.rowHeight + HUDMetrics.rowSpacing
        }

        return HUDGeometryLayout(
            headerRect: headerRect,
            collapseButtonRect: collapseRect,
            closeButtonRect: closeRect,
            rowRects: rects,
            visibleRows: rows,
            hiddenCount: hiddenCount
        )
    }

    public static func draw(
        size: CGSize,
        summary: MonitorSummary,
        collapsed: Bool,
        pulseOn: Bool,
        hoveredRowIndex: Int?,
        now: TimeInterval
    ) {
        let layout = computeLayout(size: size, summary: summary, collapsed: collapsed)
        let bounds = CGRect(origin: .zero, size: size)
        let hasWaiting = summary.waitingCount > 0

        let emerald = NSColor(srgbRed: 0.063, green: 0.780, blue: 0.525, alpha: 1.0)
        let skyCyan = NSColor(srgbRed: 0.055, green: 0.647, blue: 0.914, alpha: 1.0)
        let orangeRed = NSColor(srgbRed: 0.965, green: 0.360, blue: 0.130, alpha: 1.0)
        let panelBg = NSColor(srgbRed: 0.098, green: 0.106, blue: 0.128, alpha: 0.96)
        let onlyBg = (summary.waitingCount == 0 && summary.foregroundRunningCount == 0 && summary.backgroundCount > 0)
        let borderColor = hasWaiting
            ? orangeRed.withAlphaComponent(pulseOn ? 0.92 : 0.72)
            : (onlyBg ? skyCyan.withAlphaComponent(0.82) : emerald.withAlphaComponent(0.80))

        // Outer rounded panel
        let radius: CGFloat = 12.0
        let outerPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
        panelBg.setFill()
        outerPath.fill()
        borderColor.setStroke()
        outerPath.lineWidth = 1.5
        outerPath.stroke()

        // Top vivid pill badges (max 2 pills: waiting + active total; sky-cyan when only background >_ tasks)
        var cursorX: CGFloat = 10.0
        let pillY: CGFloat = 8.0
        if summary.waitingCount > 0 {
            let label = collapsed ? "! \(summary.waitingCount)" : "! \(summary.waitingCount) 待确认"
            cursorX += drawPill(text: label, origin: CGPoint(x: cursorX, y: pillY), fill: orangeRed) + 6.0
        }
        if summary.runningCount > 0 {
            let pillFill = onlyBg ? skyCyan : emerald
            let label: String
            if collapsed {
                label = onlyBg ? ">_ \(summary.runningCount)" : "● \(summary.runningCount)"
            } else if onlyBg {
                label = ">_ \(summary.runningCount) 后台"
            } else if summary.backgroundCount > 0 {
                label = "● \(summary.foregroundRunningCount) · 后台 \(summary.backgroundCount)"
            } else {
                label = "● \(summary.runningCount) 运行中"
            }
            cursorX += drawPill(text: label, origin: CGPoint(x: cursorX, y: pillY), fill: pillFill) + 6.0
        }

        // Right-side collapse & close controls
        drawControlGlyph(collapsed ? "+" : "−", in: layout.collapseButtonRect)
        drawControlGlyph("×", in: layout.closeButtonRect)

        guard !collapsed else { return }

        // Subtle separator under header
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSBezierPath(rect: CGRect(x: 10, y: HUDMetrics.headerHeight - 3, width: size.width - 20, height: 0.75)).fill()

        // Task cards
        for (idx, session) in layout.visibleRows.enumerated() {
            let rect = layout.rowRects[idx]
            let isWaiting = (session.displayPhase == .waiting)
            let isBg = (session.displayPhase == .background)
            let isHovered = (hoveredRowIndex == idx)

            let fillAlpha: CGFloat = isHovered ? (isWaiting ? 0.28 : 0.24) : (isWaiting ? 0.17 : 0.12)
            let strokeAlpha: CGFloat = isHovered ? 0.80 : (isWaiting ? 0.55 : 0.36)
            let baseTint = isWaiting ? orangeRed : (isBg ? skyCyan : emerald)

            let rowPath = NSBezierPath(roundedRect: rect, xRadius: 8.0, yRadius: 8.0)
            baseTint.withAlphaComponent(fillAlpha).setFill()
            rowPath.fill()
            if isBg {
                let pattern: [CGFloat] = [4.0, 2.5]
                rowPath.setLineDash(pattern, count: pattern.count, phase: 0)
            }
            baseTint.withAlphaComponent(strokeAlpha).setStroke()
            rowPath.lineWidth = 1.0
            rowPath.stroke()

            // Crisp status dot on left of card
            baseTint.setFill()
            NSBezierPath(ovalIn: CGRect(x: rect.minX + 8, y: rect.minY + 9, width: 7, height: 7)).fill()

            let titleStr = "[\(session.projectName)] \(session.displayTitle)"
            drawTruncatedText(
                titleStr,
                in: CGRect(x: rect.minX + 20, y: rect.minY + 4, width: rect.width - 28, height: 17),
                font: .systemFont(ofSize: 11.5, weight: .semibold),
                color: .white
            )

            let elapsedText: String
            if session.timingConfidence == .exact, let ps = session.phaseStartedAt, ps <= now {
                elapsedText = TextSanitizer.formatCompactDuration(now - ps)
            } else if session.timingConfidence == .observed, let ps = session.phaseStartedAt, ps <= now {
                elapsedText = "已观测 \(TextSanitizer.formatCompactDuration(now - ps))"
            } else {
                elapsedText = TextSanitizer.formatCompactDuration(now - session.startedAt)
            }
            let detailText = session.detail.isEmpty ? session.displayPhase.rawValue : session.detail
            let subStr = "\(session.source.label) · \(detailText) · \(elapsedText)"
            let subColor = isWaiting
                ? NSColor(srgbRed: 1.0, green: 0.74, blue: 0.52, alpha: 1.0)
                : (isBg
                    ? NSColor(srgbRed: 0.56, green: 0.85, blue: 0.99, alpha: 1.0)
                    : NSColor(srgbRed: 0.58, green: 0.94, blue: 0.79, alpha: 1.0))
            drawTruncatedText(
                subStr,
                in: CGRect(x: rect.minX + 20, y: rect.minY + 22, width: rect.width - 28, height: 15),
                font: .systemFont(ofSize: 10.5, weight: .regular),
                color: subColor
            )
        }

        if layout.hiddenCount > 0 {
            let footerY = size.height - HUDMetrics.overflowFooterHeight - 4
            drawTruncatedText(
                "还有 \(layout.hiddenCount) 个活跃任务 · 点击顶栏查看全部",
                in: CGRect(x: 12, y: footerY, width: size.width - 24, height: 16),
                font: .systemFont(ofSize: 10.5, weight: .medium),
                color: NSColor(srgbRed: 0.62, green: 0.65, blue: 0.71, alpha: 1.0)
            )
        }
    }

    public static func renderCGImage(
        summary: MonitorSummary,
        collapsed: Bool,
        pulseOn: Bool = true,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> (image: CGImage, pointSize: CGSize)? {
        let size = HUDLayoutCalculator.panelSize(for: summary, collapsed: collapsed)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(ceil(size.width * scale))),
            pixelsHigh: max(1, Int(ceil(size.height * scale))),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = size

        NSGraphicsContext.saveGraphicsState()
        guard let gctx = NSGraphicsContext(bitmapImageRep: rep) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        let cg = gctx.cgContext
        cg.translateBy(x: 0, y: size.height)
        cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)

        draw(size: size, summary: summary, collapsed: collapsed, pulseOn: pulseOn, hoveredRowIndex: nil, now: now)

        NSGraphicsContext.restoreGraphicsState()
        guard let img = rep.cgImage else { return nil }
        return (img, size)
    }

    public static func renderPNGData(
        summary: MonitorSummary,
        collapsed: Bool,
        pulseOn: Bool = true,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Data? {
        guard let rendered = renderCGImage(summary: summary, collapsed: collapsed, pulseOn: pulseOn, now: now) else {
            return nil
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, rendered.image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func drawPill(text: String, origin: CGPoint, fill: NSColor) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .bold)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let w = ceil(textSize.width) + 14.0
        let h: CGFloat = 20.0
        let rect = CGRect(x: origin.x, y: origin.y, width: w, height: h)
        let path = NSBezierPath(roundedRect: rect, xRadius: h / 2.0, yRadius: h / 2.0)
        fill.setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.32).setStroke()
        path.lineWidth = 1.0
        path.stroke()

        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        NSAttributedString(string: text, attributes: attrs)
            .draw(at: CGPoint(x: rect.minX + 7.0, y: rect.minY + (h - textSize.height) / 2.0 - 0.5))
        return w
    }

    private static func drawControlGlyph(_ glyph: String, in rect: CGRect) {
        let font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(srgbRed: 0.72, green: 0.75, blue: 0.80, alpha: 0.9),
            .paragraphStyle: p,
        ]
        NSAttributedString(string: glyph, attributes: attrs).draw(in: rect)
    }

    private static func drawTruncatedText(_ text: String, in rect: CGRect, font: NSFont, color: NSColor) {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: p,
        ]
        NSAttributedString(string: text, attributes: attrs).draw(in: rect)
    }
}

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class FloatingHUDView: NSView {
    override var isFlipped: Bool { true }

    var summary: MonitorSummary = MonitorSummary(
        generatedAt: 0,
        waitingSessions: [],
        runningSessions: [],
        recentCompletedSessions: []
    )
    var globalWaitingKeys: Set<String> = []
    var collapsed: Bool = false
    var pulseOn: Bool = false
    var hoveredRowIndex: Int? = nil
    var isDraggingWindow: Bool = false

    var onToggleCollapse: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onSessionClick: ((ResolvedSession) -> Void)?
    var onUserDragged: ((CGPoint) -> Void)?

    private var dragStartMouse: CGPoint?
    private var dragStartOrigin: CGPoint?
    private var trackingArea: NSTrackingArea?

    func cancelDrag() {
        isDraggingWindow = false
        dragStartMouse = nil
        dragStartOrigin = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func draw(_ dirtyRect: NSRect) {
        FloatingHUDRenderer.draw(
            size: bounds.size,
            summary: summary,
            collapsed: collapsed,
            pulseOn: pulseOn,
            hoveredRowIndex: hoveredRowIndex,
            now: Date().timeIntervalSince1970
        )
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let layout = FloatingHUDRenderer.computeLayout(size: bounds.size, summary: summary, collapsed: collapsed)
        let newHover = layout.rowRects.firstIndex(where: { $0.contains(pt) })
        if newHover != hoveredRowIndex {
            hoveredRowIndex = newHover
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredRowIndex != nil {
            hoveredRowIndex = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let layout = FloatingHUDRenderer.computeLayout(size: bounds.size, summary: summary, collapsed: collapsed)

        if layout.collapseButtonRect.contains(pt) {
            onToggleCollapse?()
            return
        }
        if layout.closeButtonRect.contains(pt) {
            onDismiss?()
            return
        }
        if let rowIdx = layout.rowRects.firstIndex(where: { $0.contains(pt) }),
           rowIdx < layout.visibleRows.count {
            onSessionClick?(layout.visibleRows[rowIdx])
            return
        }

        // Start dragging from header or panel border
        if let win = self.window {
            isDraggingWindow = true
            dragStartMouse = NSEvent.mouseLocation
            dragStartOrigin = win.frame.origin
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingWindow,
              let startMouse = dragStartMouse,
              let startOrigin = dragStartOrigin,
              let win = self.window else {
            return
        }
        let current = NSEvent.mouseLocation
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y
        win.setFrameOrigin(CGPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingWindow else { return }
        isDraggingWindow = false
        defer {
            dragStartMouse = nil
            dragStartOrigin = nil
        }
        guard let startOrigin = dragStartOrigin, let win = self.window else { return }
        let finalOrigin = win.frame.origin
        let moved = abs(finalOrigin.x - startOrigin.x) + abs(finalOrigin.y - startOrigin.y)
        if moved > 3.0 {
            onUserDragged?(finalOrigin)
        }
    }
}

@MainActor
public final class FloatingHUDController {
    private let panel: NonActivatingHUDPanel
    private let contentView: FloatingHUDView
    private var dismissState = HUDDismissState()

    public var onToggleCollapse: (() -> Void)?
    public var onSessionClick: ((ResolvedSession) -> Void)?
    public var onUserDragged: ((CGPoint) -> Void)?

    public init() {
        let initialRect = CGRect(x: 20, y: 80, width: HUDMetrics.expandedWidth, height: HUDMetrics.headerHeight)
        self.panel = NonActivatingHUDPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.contentView = FloatingHUDView(frame: CGRect(origin: .zero, size: initialRect.size))

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.contentView = contentView

        contentView.onToggleCollapse = { [weak self] in
            self?.onToggleCollapse?()
        }
        contentView.onSessionClick = { [weak self] session in
            self?.onSessionClick?(session)
        }
        contentView.onUserDragged = { [weak self] origin in
            self?.onUserDragged?(origin)
        }
        contentView.onDismiss = { [weak self] in
            guard let self else { return }
            self.contentView.cancelDrag()
            self.dismissState.dismiss(
                currentSummary: self.contentView.summary,
                globalWaitingKeys: self.contentView.globalWaitingKeys
            )
            self.panel.orderOut(nil)
        }
    }

    public func resetDismissAndShow() {
        dismissState.reset()
    }

    public func hide() {
        contentView.cancelDrag()
        panel.orderOut(nil)
    }

    public func update(
        summary: MonitorSummary,
        config: MonitorConfig,
        pulseOn: Bool,
        isAntigravityFrontmost: Bool = true,
        globalActiveCount: Int? = nil,
        globalWaitingKeys: Set<String>? = nil,
        sharedFocusedWindowCGFrame: CGRect? = nil
    ) {
        contentView.summary = summary
        contentView.globalWaitingKeys = globalWaitingKeys ?? summary.globalWaitingKeys
        contentView.collapsed = config.hudCollapsed
        contentView.pulseOn = pulseOn

        let visible = dismissState.shouldShow(
            summary: summary,
            hudEnabled: config.hudEnabled,
            isAntigravityFrontmost: isAntigravityFrontmost,
            globalActiveCount: globalActiveCount,
            globalWaitingKeys: globalWaitingKeys
        )
        guard visible else {
            contentView.cancelDrag()
            if panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }

        let agyCGFrame = config.hudDockMode == .followAntigravity
            ? (sharedFocusedWindowCGFrame ?? Self.findAntigravityMainWindowCGFrame())
            : nil
        let preferredWidth: CGFloat = agyCGFrame.map { min(HUDMetrics.expandedWidth, max(220.0, min(300.0, $0.width * 0.24))) }
            ?? HUDMetrics.expandedWidth
        let targetSize = HUDLayoutCalculator.panelSize(
            for: summary,
            collapsed: config.hudCollapsed,
            preferredWidth: preferredWidth
        )

        if !contentView.isDraggingWindow {
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080.0
            let customPoint: CGPoint? = (config.hudCustomX != nil && config.hudCustomY != nil)
                ? CGPoint(x: config.hudCustomX!, y: config.hudCustomY!)
                : nil

            let screenFrame = Self.chooseVisibleScreenFrame(
                agyCGFrame: agyCGFrame,
                primaryHeight: primaryHeight,
                customOrigin: config.hudDockMode == .customPosition ? customPoint : nil
            )
            let targetOrigin = HUDLayoutCalculator.computeOrigin(
                hudSize: targetSize,
                agyWindowCGFrame: agyCGFrame,
                primaryScreenHeight: primaryHeight,
                visibleScreenFrame: screenFrame,
                dockMode: config.hudDockMode,
                customOrigin: customPoint
            )

            let currentFrame = panel.frame
            let delta = abs(currentFrame.origin.x - targetOrigin.x)
                + abs(currentFrame.origin.y - targetOrigin.y)
                + abs(currentFrame.size.width - targetSize.width)
                + abs(currentFrame.size.height - targetSize.height)
            if delta >= 1.0 {
                panel.setFrame(CGRect(origin: targetOrigin, size: targetSize), display: true)
                contentView.frame = CGRect(origin: .zero, size: targetSize)
            }
        }

        contentView.needsDisplay = true
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    /// Reads Antigravity main window bounds via CoreGraphics window list (requires zero macOS permissions).
    private static func findAntigravityMainWindowCGFrame() -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in list {
            let owner = ((w[kCGWindowOwnerName as String] as? String) ?? "").lowercased()
            let layer = (w[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0, owner == "antigravity" || owner == "antigravity ide" else {
                continue
            }
            if let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: boundsDict),
               rect.width >= 400, rect.height >= 300 {
                return rect
            }
        }
        return nil
    }

    private static func chooseVisibleScreenFrame(
        agyCGFrame: CGRect?,
        primaryHeight: CGFloat,
        customOrigin: CGPoint?
    ) -> CGRect {
        let screens = NSScreen.screens
        if let cg = agyCGFrame {
            let appKitWin = HUDLayoutCalculator.cgRectToAppKitRect(cg, primaryScreenHeight: primaryHeight)
            let anchor = CGPoint(x: appKitWin.minX + 40, y: appKitWin.minY + 40)
            if let matched = screens.first(where: { $0.frame.contains(anchor) }) {
                return matched.visibleFrame
            }
        }
        if let pt = customOrigin,
           let matched = screens.first(where: { $0.frame.contains(pt) }) {
            return matched.visibleFrame
        }
        return (NSScreen.main ?? screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}
