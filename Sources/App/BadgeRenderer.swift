import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct BadgeRenderSpec: Sendable, Equatable {
    public var runningCount: Int
    public var waitingCount: Int
    public var backgroundCount: Int
    public var style: BadgeStyle
    public var pulseOn: Bool

    public init(
        runningCount: Int,
        waitingCount: Int,
        backgroundCount: Int = 0,
        style: BadgeStyle = .pill,
        pulseOn: Bool = false
    ) {
        self.runningCount = max(0, runningCount)
        self.waitingCount = max(0, waitingCount)
        self.backgroundCount = max(0, min(backgroundCount, self.runningCount))
        self.style = style
        self.pulseOn = pulseOn
    }

    public var isBackgroundOnly: Bool {
        runningCount > 0 && backgroundCount >= runningCount
    }
}

public enum BadgeRenderer {
    private static let barHeight: CGFloat = 22.0
    private static let scale: CGFloat = 2.0

    public static func renderCGImage(_ spec: BadgeRenderSpec) -> (image: CGImage, pointSize: CGSize)? {
        let isIdle = spec.runningCount == 0 && spec.waitingCount == 0
        if isIdle {
            return renderIdleIcon()
        }

        let compact = spec.style == .compact
        let pillHeight: CGFloat = compact ? 16.0 : 18.0
        let pillGap: CGFloat = 4.0
        let outerPadX: CGFloat = 2.0

        struct Segment {
            let isWaiting: Bool
            let text: String
            let width: CGFloat
        }

        let fontSize: CGFloat = compact ? 10.5 : 11.5
        let font = makeDigitFont(size: fontSize)

        var segments: [Segment] = []
        if spec.waitingCount > 0 {
            let label = "\(spec.waitingCount)"
            let textW = measureTextWidth(label, font: font)
            let w = (compact ? 17.0 : 21.0) + textW + (compact ? 5.0 : 7.0)
            segments.append(Segment(isWaiting: true, text: label, width: ceil(w)))
        }
        if spec.runningCount > 0 {
            let label = "\(spec.runningCount)"
            let textW = measureTextWidth(label, font: font)
            let w = (compact ? 17.0 : 21.0) + textW + (compact ? 5.0 : 7.0)
            segments.append(Segment(isWaiting: false, text: label, width: ceil(w)))
        }

        let totalSegmentsWidth = segments.reduce(CGFloat(0)) { $0 + $1.width }
            + CGFloat(max(0, segments.count - 1)) * pillGap
        let totalWidth = ceil(totalSegmentsWidth + outerPadX * 2)
        let pointSize = CGSize(width: totalWidth, height: barHeight)

        guard let ctx = makeBitmapContext(pointSize: pointSize) else {
            return nil
        }

        var cursorX = outerPadX
        let pillY = floor((barHeight - pillHeight) / 2.0)

        for seg in segments {
            let rect = CGRect(x: cursorX, y: pillY, width: seg.width, height: pillHeight)
            if seg.isWaiting {
                drawWaitingPill(ctx: ctx, rect: rect, text: seg.text, font: font, compact: compact, pulseOn: spec.pulseOn)
            } else {
                drawRunningPill(
                    ctx: ctx,
                    rect: rect,
                    text: seg.text,
                    font: font,
                    compact: compact,
                    pulseOn: spec.pulseOn,
                    backgroundOnly: spec.isBackgroundOnly
                )
            }
            cursorX += seg.width + pillGap
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        return (cgImage, pointSize)
    }

    public static func renderNSImage(_ spec: BadgeRenderSpec) -> NSImage? {
        guard let rendered = renderCGImage(spec) else { return nil }
        let image = NSImage(cgImage: rendered.image, size: rendered.pointSize)
        // Idle icon adapts automatically to dark/light menu bar; active pills stay vivid color!
        image.isTemplate = (spec.runningCount == 0 && spec.waitingCount == 0)
        return image
    }

    public static func renderPNGData(_ spec: BadgeRenderSpec) -> Data? {
        guard let rendered = renderCGImage(spec) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, rendered.image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func renderIdleIcon() -> (image: CGImage, pointSize: CGSize)? {
        let pointSize = CGSize(width: 22.0, height: barHeight)
        guard let ctx = makeBitmapContext(pointSize: pointSize) else { return nil }

        let center = CGPoint(x: pointSize.width / 2.0, y: pointSize.height / 2.0)
        let color = CGColor(red: 0.92, green: 0.92, blue: 0.94, alpha: 0.85)
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(1.5)

        // Subtle minimal ring + center dot for quiet idle presence
        let ringRect = CGRect(x: center.x - 6.0, y: center.y - 6.0, width: 12.0, height: 12.0)
        ctx.strokeEllipse(in: ringRect)

        let dotRect = CGRect(x: center.x - 2.0, y: center.y - 2.0, width: 4.0, height: 4.0)
        ctx.fillEllipse(in: dotRect)

        guard let img = ctx.makeImage() else { return nil }
        return (img, pointSize)
    }

    private static func drawRunningPill(
        ctx: CGContext,
        rect: CGRect,
        text: String,
        font: CTFont,
        compact: Bool,
        pulseOn: Bool,
        backgroundOnly: Bool
    ) {
        let radius = rect.height / 2.0
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Vivid Emerald (#10B981 -> #059669) for active foreground turns;
        // Vivid Sky-Cyan (#0EA5E9 -> #0284C7) when all running sessions are background tasks (>_).
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let colors: CFArray = backgroundOnly
            ? [
                CGColor(red: 0.055, green: 0.647, blue: 0.914, alpha: 1.0),
                CGColor(red: 0.008, green: 0.518, blue: 0.780, alpha: 1.0),
              ] as CFArray
            : [
                CGColor(red: 0.063, green: 0.780, blue: 0.525, alpha: 1.0),
                CGColor(red: 0.020, green: 0.588, blue: 0.412, alpha: 1.0),
              ] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        // Crisp border highlight for contrast on both light & dark menu bars
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: radius - 0.5, cornerHeight: radius - 0.5, transform: nil))
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.35))
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        // Left live indicator dot (+ subtle pulse halo)
        let dotCenterX = rect.minX + (compact ? 8.5 : 10.0)
        let dotCenterY = rect.midY
        if !compact && pulseOn {
            ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.38))
            ctx.fillEllipse(in: CGRect(x: dotCenterX - 5.0, y: dotCenterY - 5.0, width: 10.0, height: 10.0))
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        let dotR: CGFloat = compact ? 2.6 : 3.0
        ctx.fillEllipse(in: CGRect(x: dotCenterX - dotR, y: dotCenterY - dotR, width: dotR * 2, height: dotR * 2))

        // White bold count text
        let textStartX = rect.minX + (compact ? 14.5 : 17.0)
        drawWhiteText(ctx: ctx, text: text, font: font, x: textStartX, midY: rect.midY)
    }

    private static func drawWaitingPill(
        ctx: CGContext,
        rect: CGRect,
        text: String,
        font: CTFont,
        compact: Bool,
        pulseOn: Bool
    ) {
        let radius = rect.height / 2.0
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Vivid Alert Orange-Red gradient (#F97316 -> #DC2626) with subtle brightness shift on pulse
        let topR: CGFloat = pulseOn ? 1.000 : 0.976
        let topG: CGFloat = pulseOn ? 0.510 : 0.451
        let topB: CGFloat = pulseOn ? 0.120 : 0.086
        let botR: CGFloat = 0.886
        let botG: CGFloat = 0.220
        let botB: CGFloat = 0.110

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let colors = [
            CGColor(red: topR, green: topG, blue: topB, alpha: 1.0),
            CGColor(red: botR, green: botG, blue: botB, alpha: 1.0),
        ] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        // High-contrast crisp rim
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: radius - 0.5, cornerHeight: radius - 0.5, transform: nil))
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.45))
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        // Crisp geometric exclamation mark "!" on the left
        let markX = rect.minX + (compact ? 8.5 : 10.0)
        let midY = rect.midY
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        let stemRect = CGRect(x: markX - 1.15, y: midY - 0.5, width: 2.3, height: compact ? 5.0 : 5.8)
        let stemPath = CGPath(roundedRect: stemRect, cornerWidth: 1.1, cornerHeight: 1.1, transform: nil)
        ctx.addPath(stemPath)
        ctx.fillPath()
        let dotRect = CGRect(x: markX - 1.25, y: midY - (compact ? 4.2 : 4.6), width: 2.5, height: 2.5)
        ctx.fillEllipse(in: dotRect)

        // White bold count text
        let textStartX = rect.minX + (compact ? 14.5 : 17.0)
        drawWhiteText(ctx: ctx, text: text, font: font, x: textStartX, midY: rect.midY)
    }

    private static func makeBitmapContext(pointSize: CGSize) -> CGContext? {
        let pxW = max(1, Int(ceil(pointSize.width * scale)))
        let pxH = max(1, Int(ceil(pointSize.height * scale)))
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        return ctx
    }

    private static func makeDigitFont(size: CGFloat) -> CTFont {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .bold)
        return base as CTFont
    }

    private static func measureTextWidth(_ text: String, font: CTFont) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func drawWhiteText(ctx: CGContext, text: String, font: CTFont, x: CGFloat, midY: CGFloat) {
        let white = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: white,
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let baselineY = midY - (bounds.height / 2.0) - bounds.origin.y

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
