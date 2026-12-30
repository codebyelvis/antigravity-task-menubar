import CoreGraphics
import Foundation

public struct HUDDismissState: Sendable, Equatable {
    public var isDismissed: Bool
    public var dismissedWaitingKeys: Set<String>

    public init(isDismissed: Bool = false, dismissedWaitingKeys: Set<String> = []) {
        self.isDismissed = isDismissed
        self.dismissedWaitingKeys = dismissedWaitingKeys
    }

    public mutating func dismiss(currentSummary: MonitorSummary, globalWaitingKeys: Set<String>? = nil) {
        self.isDismissed = true
        self.dismissedWaitingKeys = globalWaitingKeys ?? currentSummary.globalWaitingKeys
    }

    public mutating func reset() {
        self.isDismissed = false
        self.dismissedWaitingKeys = []
    }

    /// Reconciles dismiss state against GLOBAL active/waiting state (NOT reduced HUD fallback summary),
    /// preventing dismissed HUDs from popping back up simply because rows scrolled into/out of view.
    /// - Automatically resets dismiss flag only once global active tasks reach 0.
    /// - Automatically wakes up immediately when any new waiting key (`conversationId|waitingSignature`) appears.
    /// - Hides when Antigravity is not frontmost or when reduced HUD summary is empty without altering dismiss state.
    public mutating func shouldShow(
        summary: MonitorSummary,
        hudEnabled: Bool,
        isAntigravityFrontmost: Bool = true,
        globalActiveCount: Int? = nil,
        globalWaitingKeys: Set<String>? = nil
    ) -> Bool {
        guard hudEnabled else { return false }
        let effectiveGlobalActive = globalActiveCount ?? summary.totalActiveCount
        let effectiveWaitingKeys = globalWaitingKeys ?? summary.globalWaitingKeys

        if effectiveGlobalActive == 0 {
            reset()
            return false
        }
        if isDismissed {
            let hasNewWaiting = !effectiveWaitingKeys.subtracting(dismissedWaitingKeys).isEmpty
            if hasNewWaiting {
                reset()
                return isAntigravityFrontmost && summary.totalActiveCount > 0
            }
            dismissedWaitingKeys.formIntersection(effectiveWaitingKeys)
            return false
        }
        guard summary.totalActiveCount > 0 else {
            return false
        }
        return isAntigravityFrontmost
    }
}

public struct HUDMetrics: Sendable, Equatable {
    public static let expandedWidth: CGFloat = 272.0
    public static let headerHeight: CGFloat = 38.0
    public static let rowHeight: CGFloat = 42.0
    public static let rowSpacing: CGFloat = 6.0
    public static let bottomPadding: CGFloat = 10.0
    public static let overflowFooterHeight: CGFloat = 20.0
    public static let maxVisibleRows: Int = 5
    public static let sidebarInsetX: CGFloat = 10.0
    public static let sidebarInsetBottom: CGFloat = 14.0
}

public enum HUDLayoutCalculator {
    /// Converts a CoreGraphics global window rect (top-left origin on primary display, Y down)
    /// into AppKit global screen coordinates (bottom-left origin on primary display, Y up).
    public static func cgRectToAppKitRect(_ cgRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let appKitY = primaryScreenHeight - (cgRect.origin.y + cgRect.size.height)
        return CGRect(x: cgRect.origin.x, y: appKitY, width: cgRect.size.width, height: cgRect.size.height)
    }

    /// Computes ordered visible sessions for HUD display: waiting first, then running, capped at maxVisibleRows.
    public static func visibleSessions(
        from summary: MonitorSummary,
        maxRows: Int = HUDMetrics.maxVisibleRows
    ) -> (rows: [ResolvedSession], hiddenCount: Int) {
        let all = summary.waitingSessions + summary.runningSessions
        if all.count <= maxRows {
            return (all, 0)
        }
        return (Array(all.prefix(maxRows)), all.count - maxRows)
    }

    /// Computes deterministic panel size for expanded vs collapsed HUD modes.
    public static func panelSize(for summary: MonitorSummary, collapsed: Bool, preferredWidth: CGFloat = HUDMetrics.expandedWidth) -> CGSize {
        let clampedW = min(HUDMetrics.expandedWidth, max(216.0, preferredWidth))
        if collapsed {
            let hasBoth = summary.waitingCount > 0 && summary.runningCount > 0
            let w: CGFloat = hasBoth ? min(clampedW, 216.0) : 148.0
            return CGSize(width: w, height: HUDMetrics.headerHeight)
        }
        let (rows, hiddenCount) = visibleSessions(from: summary)
        guard !rows.isEmpty else {
            return CGSize(width: clampedW, height: HUDMetrics.headerHeight)
        }
        var h = HUDMetrics.headerHeight
            + CGFloat(rows.count) * HUDMetrics.rowHeight
            + CGFloat(max(0, rows.count - 1)) * HUDMetrics.rowSpacing
            + HUDMetrics.bottomPadding
        if hiddenCount > 0 {
            h += HUDMetrics.overflowFooterHeight
        }
        return CGSize(width: clampedW, height: ceil(h))
    }

    /// Computes the docked AppKit bottom-left origin for the floating HUD, clamped inside `visibleScreenFrame`.
    public static func computeOrigin(
        hudSize: CGSize,
        agyWindowCGFrame: CGRect?,
        primaryScreenHeight: CGFloat,
        visibleScreenFrame: CGRect,
        dockMode: HUDDockMode,
        customOrigin: CGPoint?
    ) -> CGPoint {
        let desired: CGPoint
        if dockMode == .customPosition, let custom = customOrigin {
            desired = custom
        } else if let cgWin = agyWindowCGFrame {
            let appKitWin = cgRectToAppKitRect(cgWin, primaryScreenHeight: primaryScreenHeight)
            desired = CGPoint(
                x: appKitWin.minX + HUDMetrics.sidebarInsetX,
                y: appKitWin.minY + HUDMetrics.sidebarInsetBottom
            )
        } else {
            desired = CGPoint(
                x: visibleScreenFrame.minX + 16.0,
                y: visibleScreenFrame.minY + 18.0
            )
        }
        return clamp(origin: desired, size: hudSize, inside: visibleScreenFrame)
    }

    public static func clamp(origin: CGPoint, size: CGSize, inside bounds: CGRect) -> CGPoint {
        let minX = bounds.minX + 6.0
        let maxX = max(minX, bounds.maxX - size.width - 6.0)
        let minY = bounds.minY + 6.0
        let maxY = max(minY, bounds.maxY - size.height - 6.0)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }
}
