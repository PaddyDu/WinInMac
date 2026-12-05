import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum DockIconComposer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private enum PresetVisualKind {
        case notepad
        case commandPrompt
        case powershell
        case explorer
        case calculator

        init?(appKey: String) {
            let normalized = appKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch normalized {
            case "notepad.exe", "alias-notepad":
                self = .notepad
            case "cmd.exe", "alias-cmd":
                self = .commandPrompt
            case "powershell.exe", "pwsh.exe", "alias-powershell":
                self = .powershell
            case "explorer.exe", "alias-explorer":
                self = .explorer
            case "calc.exe", "calculator.exe", "win32calc.exe", "alias-calc":
                self = .calculator
            default:
                return nil
            }
        }
    }

    @MainActor private static var cachedFallbackSymbols: [String: CGImage] = [:]

    @MainActor
    public static func preRenderFallbackSymbol(named symbolName: String, pointSize: CGFloat = 140) -> CGImage? {
        let key = "\(symbolName)#\(Int(pointSize.rounded()))"
        if let existing = cachedFallbackSymbols[key] {
            return existing
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        guard let nsSymbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        let tinted = NSImage(size: nsSymbol.size, flipped: false) { rect in
            nsSymbol.draw(in: rect)
            NSColor(calibratedRed: 0.08, green: 0.42, blue: 0.85, alpha: 1.0).set()
            rect.fill(using: .sourceAtop)
            return true
        }
        guard let cgSymbol = tinted.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        cachedFallbackSymbols[key] = cgSymbol
        return cgSymbol
    }

    public static func composeAppIconCGImage(
        windowsIcon: CGImage?,
        appKey: String = "",
        fallbackSymbolName: String,
        preRenderedFallbackSymbol: CGImage? = nil,
        size: Int = 512
    ) -> CGImage? {
        let clampedSize = max(64, size)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: clampedSize,
            height: clampedSize,
            bitsPerComponent: 8,
            bytesPerRow: clampedSize * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        let fSize = CGFloat(clampedSize)
        ctx.clear(CGRect(x: 0, y: 0, width: fSize, height: fSize))

        // Standard macOS squircle grid: 100px padding on 1024px canvas (~9.766% inset -> 412x412 on 512px)
        let inset = fSize * 0.09765625
        let tileRect = CGRect(x: inset, y: inset, width: fSize - inset * 2, height: fSize - inset * 2)
        let cornerRadius = tileRect.width * 0.2237
        let tilePath = CGPath(roundedRect: tileRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        let preset = PresetVisualKind(appKey: appKey)
        let usePresetVector: Bool = {
            guard preset != nil else { return false }
            guard let windowsIcon else { return true }
            return windowsIcon.width <= 32 && windowsIcon.height <= 32
        }()

        let preparedWindowsIcon: CGImage? = usePresetVector ? nil : windowsIcon.flatMap { trimTransparentBounds(of: $0) }
        let isDarkTile: Bool = {
            if let preset {
                return preset == .commandPrompt
            }
            if let preparedWindowsIcon {
                return averageOpaqueLuminance(of: preparedWindowsIcon) > 0.78
            }
            return false
        }()

        // Soft native macOS Dock drop shadow
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -fSize * 0.015),
            blur: fSize * 0.025,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28)
        )
        ctx.setFillColor(
            isDarkTile
                ? CGColor(red: 0.11, green: 0.13, blue: 0.17, alpha: 1.0)
                : CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)
        )
        ctx.addPath(tilePath)
        ctx.fillPath()
        ctx.restoreGState()

        // Tile background fill clipped to squircle
        ctx.saveGState()
        ctx.addPath(tilePath)
        ctx.clip()

        drawTileBackdrop(in: ctx, tileRect: tileRect, preset: preset, isDarkTile: isDarkTile, colorSpace: colorSpace)

        if usePresetVector, let preset {
            drawPresetArt(preset, in: ctx, tileRect: tileRect, colorSpace: colorSpace)
        } else if let preparedWindowsIcon {
            drawEnhancedWindowsIcon(preparedWindowsIcon, in: ctx, tileRect: tileRect, canvasSize: fSize)
        } else {
            drawFallbackSymbol(
                named: fallbackSymbolName,
                preRendered: preRenderedFallbackSymbol,
                in: ctx,
                tileRect: tileRect
            )
        }

        // Top inner specular highlight for tactile glass depth
        let highlightColors = [
            CGColor(red: 1, green: 1, blue: 1, alpha: isDarkTile ? 0.10 : 0.45),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
        ] as CFArray
        if let sheen = CGGradient(colorsSpace: colorSpace, colors: highlightColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                sheen,
                start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
                end: CGPoint(x: tileRect.midX, y: tileRect.maxY - tileRect.height * 0.22),
                options: []
            )
        }

        // Restrained Parallels-inspired Windows 4-pane badge kept cleanly INSIDE the squircle
        drawWindowsCornerBadge(in: ctx, tileRect: tileRect, canvasSize: fSize, colorSpace: colorSpace)

        ctx.restoreGState()

        // Hairline tile rim
        ctx.saveGState()
        ctx.setStrokeColor(
            isDarkTile
                ? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
                : CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.11)
        )
        ctx.setLineWidth(max(1.0, fSize * 0.0035))
        ctx.addPath(tilePath)
        ctx.strokePath()
        ctx.restoreGState()

        return ctx.makeImage()
    }

    public static func encodePNG(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return data as Data
    }

    public static func encodeICNS(from image: CGImage) -> Data? {
        let chunkSpecs: [(type: String, size: Int)] = [
            ("ic09", 512),
            ("ic08", 256),
            ("ic07", 128),
            ("icp5", 32),
            ("icp4", 16)
        ]

        var chunks = Data()
        for spec in chunkSpecs {
            guard let resized = resizedImage(image, side: spec.size),
                  let pngData = encodePNG(from: resized) else {
                continue
            }
            guard let typeData = spec.type.data(using: .ascii), typeData.count == 4 else {
                continue
            }
            let chunkLen = UInt32(8 + pngData.count)
            chunks.append(typeData)
            appendBigEndianUInt32(chunkLen, to: &chunks)
            chunks.append(pngData)
        }

        guard !chunks.isEmpty else { return nil }
        var icns = Data("icns".utf8)
        appendBigEndianUInt32(UInt32(8 + chunks.count), to: &icns)
        icns.append(chunks)
        return icns
    }

    // MARK: - Tile Backdrop & Corner Badge

    private static func drawTileBackdrop(
        in ctx: CGContext,
        tileRect: CGRect,
        preset: PresetVisualKind?,
        isDarkTile: Bool,
        colorSpace: CGColorSpace
    ) {
        let colors: [CGColor]
        switch preset {
        case .notepad:
            colors = [
                CGColor(red: 0.99, green: 0.995, blue: 1.0, alpha: 1.0),
                CGColor(red: 0.91, green: 0.945, blue: 0.985, alpha: 1.0)
            ]
        case .commandPrompt:
            colors = [
                CGColor(red: 0.145, green: 0.165, blue: 0.205, alpha: 1.0),
                CGColor(red: 0.075, green: 0.088, blue: 0.115, alpha: 1.0)
            ]
        case .powershell:
            colors = [
                CGColor(red: 0.17, green: 0.48, blue: 0.89, alpha: 1.0),
                CGColor(red: 0.08, green: 0.28, blue: 0.64, alpha: 1.0)
            ]
        case .explorer:
            colors = [
                CGColor(red: 0.995, green: 0.99, blue: 0.975, alpha: 1.0),
                CGColor(red: 0.955, green: 0.935, blue: 0.90, alpha: 1.0)
            ]
        case .calculator:
            colors = [
                CGColor(red: 0.985, green: 0.99, blue: 0.995, alpha: 1.0),
                CGColor(red: 0.91, green: 0.925, blue: 0.95, alpha: 1.0)
            ]
        case nil:
            if isDarkTile {
                colors = [
                    CGColor(red: 0.14, green: 0.17, blue: 0.23, alpha: 1.0),
                    CGColor(red: 0.075, green: 0.095, blue: 0.135, alpha: 1.0)
                ]
            } else {
                colors = [
                    CGColor(red: 0.995, green: 0.998, blue: 1.0, alpha: 1.0),
                    CGColor(red: 0.925, green: 0.942, blue: 0.968, alpha: 1.0)
                ]
            }
        }

        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
                end: CGPoint(x: tileRect.midX, y: tileRect.minY),
                options: []
            )
        }
    }

    private static func drawWindowsCornerBadge(
        in ctx: CGContext,
        tileRect: CGRect,
        canvasSize: CGFloat,
        colorSpace: CGColorSpace
    ) {
        let badgeSize = tileRect.width * 0.23
        let edgeMargin = tileRect.width * 0.06
        let badgeRect = CGRect(
            x: tileRect.maxX - badgeSize - edgeMargin,
            y: tileRect.minY + edgeMargin,
            width: badgeSize,
            height: badgeSize
        )
        let badgeRadius = badgeSize * 0.28
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: badgeRadius, cornerHeight: badgeRadius, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -canvasSize * 0.005),
            blur: canvasSize * 0.014,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.24)
        )
        ctx.setFillColor(CGColor(red: 0.08, green: 0.44, blue: 0.88, alpha: 1.0))
        ctx.addPath(badgePath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(badgePath)
        ctx.clip()
        let badgeColors = [
            CGColor(red: 0.14, green: 0.54, blue: 0.97, alpha: 1.0),
            CGColor(red: 0.06, green: 0.35, blue: 0.79, alpha: 1.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: badgeColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: badgeRect.midX, y: badgeRect.maxY),
                end: CGPoint(x: badgeRect.midX, y: badgeRect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.90))
        ctx.setLineWidth(max(1.5, canvasSize * 0.006))
        ctx.addPath(badgePath)
        ctx.strokePath()
        ctx.restoreGState()

        let pad = badgeSize * 0.245
        let gap = badgeSize * 0.075
        let inner = badgeRect.insetBy(dx: pad, dy: pad)
        let paneW = (inner.width - gap) / 2
        let paneH = (inner.height - gap) / 2
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.97))
        let panes = [
            CGRect(x: inner.minX, y: inner.minY + paneH + gap, width: paneW, height: paneH),
            CGRect(x: inner.minX + paneW + gap, y: inner.minY + paneH + gap, width: paneW, height: paneH),
            CGRect(x: inner.minX, y: inner.minY, width: paneW, height: paneH),
            CGRect(x: inner.minX + paneW + gap, y: inner.minY, width: paneW, height: paneH)
        ]
        for pane in panes {
            let p = CGPath(roundedRect: pane, cornerWidth: paneW * 0.15, cornerHeight: paneW * 0.15, transform: nil)
            ctx.addPath(p)
            ctx.fillPath()
        }
    }

    // MARK: - Curated Fluent Preset Artworks (512x512 Retina Vector)

    private static func drawPresetArt(
        _ preset: PresetVisualKind,
        in ctx: CGContext,
        tileRect: CGRect,
        colorSpace: CGColorSpace
    ) {
        switch preset {
        case .notepad:
            drawNotepadArt(in: ctx, tileRect: tileRect, colorSpace: colorSpace)
        case .commandPrompt:
            drawTerminalArt(in: ctx, tileRect: tileRect, isPowerShell: false, colorSpace: colorSpace)
        case .powershell:
            drawTerminalArt(in: ctx, tileRect: tileRect, isPowerShell: true, colorSpace: colorSpace)
        case .explorer:
            drawExplorerArt(in: ctx, tileRect: tileRect, colorSpace: colorSpace)
        case .calculator:
            drawCalculatorArt(in: ctx, tileRect: tileRect, colorSpace: colorSpace)
        }
    }

    private static func drawNotepadArt(in ctx: CGContext, tileRect: CGRect, colorSpace: CGColorSpace) {
        let w = tileRect.width * 0.54
        let h = tileRect.height * 0.64
        let padRect = CGRect(
            x: tileRect.midX - w / 2 - tileRect.width * 0.015,
            y: tileRect.midY - h / 2 + tileRect.height * 0.015,
            width: w,
            height: h
        )
        let radius = w * 0.12
        let padPath = CGPath(roundedRect: padRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Back page shadow & white notepad sheet
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -tileRect.height * 0.018),
            blur: tileRect.width * 0.04,
            color: CGColor(red: 0.06, green: 0.18, blue: 0.34, alpha: 0.18)
        )
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.addPath(padPath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(padPath)
        ctx.clip()

        let sheetGrad = [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
            CGColor(red: 0.94, green: 0.965, blue: 0.995, alpha: 1.0)
        ] as CFArray
        if let g = CGGradient(colorsSpace: colorSpace, colors: sheetGrad, locations: [0, 1]) {
            ctx.drawLinearGradient(
                g,
                start: CGPoint(x: padRect.midX, y: padRect.maxY),
                end: CGPoint(x: padRect.midX, y: padRect.minY),
                options: []
            )
        }

        // Teal-blue Fluent Notepad header band
        let headerH = padRect.height * 0.24
        let headerRect = CGRect(x: padRect.minX, y: padRect.maxY - headerH, width: padRect.width, height: headerH)
        let headerGrad = [
            CGColor(red: 0.24, green: 0.72, blue: 0.95, alpha: 1.0),
            CGColor(red: 0.09, green: 0.50, blue: 0.82, alpha: 1.0)
        ] as CFArray
        if let hg = CGGradient(colorsSpace: colorSpace, colors: headerGrad, locations: [0, 1]) {
            ctx.saveGState()
            ctx.clip(to: headerRect)
            ctx.drawLinearGradient(
                hg,
                start: CGPoint(x: headerRect.midX, y: headerRect.maxY),
                end: CGPoint(x: headerRect.midX, y: headerRect.minY),
                options: []
            )
            ctx.restoreGState()
        }

        // Ruled text lines
        let lineX = padRect.minX + padRect.width * 0.15
        let fullLineW = padRect.width * 0.70
        let lineH = max(2.0, padRect.height * 0.036)
        let lineFractions: [CGFloat] = [1.0, 0.86, 0.94, 0.62]
        let firstLineY = headerRect.minY - padRect.height * 0.15
        let lineSpacing = padRect.height * 0.145
        for (idx, frac) in lineFractions.enumerated() {
            let ly = firstLineY - CGFloat(idx) * lineSpacing
            let lRect = CGRect(x: lineX, y: ly, width: fullLineW * frac, height: lineH)
            let lPath = CGPath(roundedRect: lRect, cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil)
            ctx.setFillColor(
                idx == 0
                    ? CGColor(red: 0.12, green: 0.52, blue: 0.84, alpha: 0.78)
                    : CGColor(red: 0.58, green: 0.68, blue: 0.80, alpha: 0.55)
            )
            ctx.addPath(lPath)
            ctx.fillPath()
        }
        ctx.restoreGState()

        // Crisp sheet outline
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 0.10, green: 0.36, blue: 0.62, alpha: 0.16))
        ctx.setLineWidth(max(1.0, tileRect.width * 0.004))
        ctx.addPath(padPath)
        ctx.strokePath()
        ctx.restoreGState()

        // Spiral binding rings along the top edge
        let ringCount = 5
        let ringSpan = padRect.width * 0.72
        let ringStartX = padRect.midX - ringSpan / 2
        let ringStep = ringSpan / CGFloat(ringCount - 1)
        let ringW = padRect.width * 0.055
        let ringH = padRect.height * 0.125
        for i in 0..<ringCount {
            let rx = ringStartX + CGFloat(i) * ringStep - ringW / 2
            let ry = padRect.maxY - ringH * 0.52
            let rRect = CGRect(x: rx, y: ry, width: ringW, height: ringH)
            let rPath = CGPath(roundedRect: rRect, cornerWidth: ringW / 2, cornerHeight: ringW / 2, transform: nil)
            ctx.setFillColor(CGColor(red: 0.11, green: 0.41, blue: 0.69, alpha: 1.0))
            ctx.addPath(rPath)
            ctx.fillPath()

            let innerHighlight = rRect.insetBy(dx: ringW * 0.25, dy: ringW * 0.25)
            let hlPath = CGPath(roundedRect: innerHighlight, cornerWidth: innerHighlight.width / 2, cornerHeight: innerHighlight.width / 2, transform: nil)
            ctx.setFillColor(CGColor(red: 0.84, green: 0.93, blue: 1.0, alpha: 0.95))
            ctx.addPath(hlPath)
            ctx.fillPath()
        }
    }

    private static func drawTerminalArt(
        in ctx: CGContext,
        tileRect: CGRect,
        isPowerShell: Bool,
        colorSpace: CGColorSpace
    ) {
        // Subtle inner terminal window header strip for authentic prompt identity
        let headerH = tileRect.height * 0.115
        let headerRect = CGRect(
            x: tileRect.minX,
            y: tileRect.maxY - headerH,
            width: tileRect.width,
            height: headerH
        )
        ctx.saveGState()
        ctx.setFillColor(
            isPowerShell
                ? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.12)
                : CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.07)
        )
        ctx.fill(headerRect)
        ctx.restoreGState()

        let strokeW = tileRect.width * 0.068
        let centerX = tileRect.midX - tileRect.width * 0.02
        let centerY = tileRect.midY - tileRect.height * 0.015

        // Bold geometric '>' chevron
        let chevW = tileRect.width * 0.18
        let chevH = tileRect.height * 0.165
        let chevLeft = centerX - tileRect.width * 0.23

        ctx.saveGState()
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -tileRect.height * 0.01),
            blur: tileRect.width * 0.025,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
        )
        ctx.setStrokeColor(
            isPowerShell
                ? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98)
                : CGColor(red: 0.94, green: 0.96, blue: 1.0, alpha: 0.98)
        )
        ctx.move(to: CGPoint(x: chevLeft, y: centerY + chevH))
        ctx.addLine(to: CGPoint(x: chevLeft + chevW, y: centerY))
        ctx.addLine(to: CGPoint(x: chevLeft, y: centerY - chevH))
        ctx.strokePath()

        // Bold '_' cursor bar
        let barLeft = centerX + tileRect.width * 0.025
        let barRight = centerX + tileRect.width * 0.245
        let barY = centerY - chevH * 0.92
        ctx.setStrokeColor(
            isPowerShell
                ? CGColor(red: 0.72, green: 0.89, blue: 1.0, alpha: 0.98)
                : CGColor(red: 0.34, green: 0.84, blue: 0.59, alpha: 1.0)
        )
        ctx.move(to: CGPoint(x: barLeft, y: barY))
        ctx.addLine(to: CGPoint(x: barRight, y: barY))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawExplorerArt(in ctx: CGContext, tileRect: CGRect, colorSpace: CGColorSpace) {
        let folderW = tileRect.width * 0.66
        let folderH = tileRect.height * 0.50
        let originX = tileRect.midX - folderW / 2
        let originY = tileRect.midY - folderH / 2 + tileRect.height * 0.015

        // Back folder tab silhouette
        let backRect = CGRect(x: originX, y: originY + folderH * 0.14, width: folderW, height: folderH * 0.86)
        let backPath = CGMutablePath()
        let r = folderW * 0.08
        let tabW = folderW * 0.42
        let tabH = folderH * 0.18
        backPath.move(to: CGPoint(x: originX + r, y: backRect.minY))
        backPath.addLine(to: CGPoint(x: originX + folderW - r, y: backRect.minY))
        backPath.addQuadCurve(to: CGPoint(x: originX + folderW, y: backRect.minY + r), control: CGPoint(x: originX + folderW, y: backRect.minY))
        backPath.addLine(to: CGPoint(x: originX + folderW, y: backRect.maxY - tabH - r))
        backPath.addQuadCurve(to: CGPoint(x: originX + folderW - r, y: backRect.maxY - tabH), control: CGPoint(x: originX + folderW, y: backRect.maxY - tabH))
        backPath.addLine(to: CGPoint(x: originX + tabW + tabH * 0.45, y: backRect.maxY - tabH))
        backPath.addLine(to: CGPoint(x: originX + tabW - tabH * 0.25, y: backRect.maxY))
        backPath.addLine(to: CGPoint(x: originX + r, y: backRect.maxY))
        backPath.addQuadCurve(to: CGPoint(x: originX, y: backRect.maxY - r), control: CGPoint(x: originX, y: backRect.maxY))
        backPath.closeSubpath()

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -tileRect.height * 0.018),
            blur: tileRect.width * 0.036,
            color: CGColor(red: 0.45, green: 0.28, blue: 0.02, alpha: 0.22)
        )
        ctx.setFillColor(CGColor(red: 0.89, green: 0.62, blue: 0.10, alpha: 1.0))
        ctx.addPath(backPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Front golden Fluent folder flap
        let frontRect = CGRect(x: originX, y: originY, width: folderW, height: folderH * 0.76)
        let frontPath = CGPath(roundedRect: frontRect, cornerWidth: r, cornerHeight: r, transform: nil)

        ctx.saveGState()
        ctx.addPath(frontPath)
        ctx.clip()
        let folderColors = [
            CGColor(red: 1.0, green: 0.86, blue: 0.34, alpha: 1.0),
            CGColor(red: 0.96, green: 0.69, blue: 0.12, alpha: 1.0)
        ] as CFArray
        if let fg = CGGradient(colorsSpace: colorSpace, colors: folderColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                fg,
                start: CGPoint(x: frontRect.midX, y: frontRect.maxY),
                end: CGPoint(x: frontRect.midX, y: frontRect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        // Signature Windows 11 Explorer blue clasp strap at bottom-center
        let claspW = folderW * 0.28
        let claspH = frontRect.height * 0.24
        let claspRect = CGRect(x: frontRect.midX - claspW / 2, y: frontRect.minY, width: claspW, height: claspH)
        let claspPath = CGPath(roundedRect: claspRect, cornerWidth: claspH * 0.25, cornerHeight: claspH * 0.25, transform: nil)
        ctx.setFillColor(CGColor(red: 0.09, green: 0.45, blue: 0.90, alpha: 1.0))
        ctx.addPath(claspPath)
        ctx.fillPath()
    }

    private static func drawCalculatorArt(in ctx: CGContext, tileRect: CGRect, colorSpace: CGColorSpace) {
        let calcW = tileRect.width * 0.52
        let calcH = tileRect.height * 0.64
        let calcRect = CGRect(
            x: tileRect.midX - calcW / 2 - tileRect.width * 0.015,
            y: tileRect.midY - calcH / 2 + tileRect.height * 0.015,
            width: calcW,
            height: calcH
        )
        let radius = calcW * 0.15
        let bodyPath = CGPath(roundedRect: calcRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -tileRect.height * 0.018),
            blur: tileRect.width * 0.036,
            color: CGColor(red: 0.08, green: 0.12, blue: 0.22, alpha: 0.18)
        )
        ctx.setFillColor(CGColor(red: 0.98, green: 0.99, blue: 1.0, alpha: 1.0))
        ctx.addPath(bodyPath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 0.12, green: 0.20, blue: 0.34, alpha: 0.16))
        ctx.setLineWidth(max(1.0, tileRect.width * 0.004))
        ctx.addPath(bodyPath)
        ctx.strokePath()
        ctx.restoreGState()

        let innerPad = calcW * 0.12
        let lcdH = calcH * 0.24
        let lcdRect = CGRect(
            x: calcRect.minX + innerPad,
            y: calcRect.maxY - innerPad - lcdH,
            width: calcW - innerPad * 2,
            height: lcdH
        )
        let lcdPath = CGPath(roundedRect: lcdRect, cornerWidth: radius * 0.45, cornerHeight: radius * 0.45, transform: nil)
        ctx.setFillColor(CGColor(red: 0.12, green: 0.16, blue: 0.23, alpha: 1.0))
        ctx.addPath(lcdPath)
        ctx.fillPath()

        // 3x3 key grid with cobalt accent '=' key on bottom-right
        let gridTop = lcdRect.minY - calcH * 0.075
        let gridBottom = calcRect.minY + innerPad
        let gridW = calcW - innerPad * 2
        let gridH = gridTop - gridBottom
        let gap = calcW * 0.065
        let keyW = (gridW - gap * 2) / 3
        let keyH = (gridH - gap * 2) / 3

        for row in 0..<3 {
            for col in 0..<3 {
                let kx = calcRect.minX + innerPad + CGFloat(col) * (keyW + gap)
                let ky = gridTop - keyH - CGFloat(row) * (keyH + gap)
                let kRect = CGRect(x: kx, y: ky, width: keyW, height: keyH)
                let kPath = CGPath(roundedRect: kRect, cornerWidth: keyW * 0.28, cornerHeight: keyW * 0.28, transform: nil)
                if row == 2 && col == 2 {
                    ctx.setFillColor(CGColor(red: 0.09, green: 0.47, blue: 0.92, alpha: 1.0))
                } else {
                    ctx.setFillColor(CGColor(red: 0.85, green: 0.88, blue: 0.93, alpha: 1.0))
                }
                ctx.addPath(kPath)
                ctx.fillPath()
            }
        }
        _ = colorSpace
    }

    // MARK: - Enhanced Real Windows Icon Pipeline

    private static func drawEnhancedWindowsIcon(
        _ image: CGImage,
        in ctx: CGContext,
        tileRect: CGRect,
        canvasSize: CGFloat
    ) {
        let maxDrawDim = tileRect.width * 0.68
        let aspect = image.height > 0 ? CGFloat(image.width) / CGFloat(image.height) : 1.0
        let drawW = aspect >= 1 ? maxDrawDim : maxDrawDim * aspect
        let drawH = aspect >= 1 ? maxDrawDim / max(aspect, 0.01) : maxDrawDim
        let drawRect = CGRect(
            x: tileRect.midX - drawW / 2 - tileRect.width * 0.015,
            y: tileRect.midY - drawH / 2 + tileRect.height * 0.02,
            width: drawW,
            height: drawH
        )

        let sourceForDrawing = upscaleIfNeeded(image, targetMaxPixelDimension: Int(ceil(max(drawW, drawH))))
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.setShadow(
            offset: CGSize(width: 0, height: -canvasSize * 0.009),
            blur: canvasSize * 0.02,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.16)
        )
        ctx.draw(sourceForDrawing, in: drawRect)
        ctx.restoreGState()
    }

    private static func upscaleIfNeeded(_ image: CGImage, targetMaxPixelDimension: Int) -> CGImage {
        let currentMax = max(image.width, image.height)
        guard currentMax > 0, currentMax < targetMaxPixelDimension else {
            return image
        }
        let scale = CGFloat(targetMaxPixelDimension) / CGFloat(currentMax)
        let ciImage = CIImage(cgImage: image)
        guard let lanczos = CIFilter(name: "CILanczosScaleTransform") else {
            return image
        }
        lanczos.setValue(ciImage, forKey: kCIInputImageKey)
        lanczos.setValue(scale, forKey: kCIInputScaleKey)
        lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
        guard var output = lanczos.outputImage else {
            return image
        }

        if let unsharp = CIFilter(name: "CIUnsharpMask") {
            unsharp.setValue(output, forKey: kCIInputImageKey)
            unsharp.setValue(1.1, forKey: kCIInputRadiusKey)
            unsharp.setValue(0.42, forKey: kCIInputIntensityKey)
            if let sharpened = unsharp.outputImage {
                output = sharpened.cropped(to: output.extent)
            }
        }

        return ciContext.createCGImage(output, from: output.extent) ?? image
    }

    private static func trimTransparentBounds(of image: CGImage) -> CGImage {
        let w = image.width
        let h = image.height
        guard w > 4, h > 4 else { return image }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let rendered = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress,
                  let probeCtx = CGContext(
                    data: ptr,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            probeCtx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return image }

        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let alpha = bytes[(y * w + x) * 4 + 3]
                if alpha > 8 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return image }

        let cropRect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        if Int(cropRect.width) == w && Int(cropRect.height) == h {
            return image
        }
        return image.cropping(to: cropRect) ?? image
    }

    private static func averageOpaqueLuminance(of image: CGImage) -> Double {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return 0.5 }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let rendered = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return 0.5 }

        var sum = 0.0
        var count = 0
        for idx in stride(from: 0, to: bytes.count, by: 4) {
            let a = bytes[idx + 3]
            guard a > 24 else { continue }
            let alphaNorm = Double(a) / 255.0
            let r = min(1.0, (Double(bytes[idx]) / 255.0) / alphaNorm)
            let g = min(1.0, (Double(bytes[idx + 1]) / 255.0) / alphaNorm)
            let b = min(1.0, (Double(bytes[idx + 2]) / 255.0) / alphaNorm)
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            count += 1
        }
        return count > 0 ? sum / Double(count) : 0.5
    }

    private static func drawFallbackSymbol(
        named symbolName: String,
        preRendered: CGImage?,
        in ctx: CGContext,
        tileRect: CGRect
    ) {
        let cgSymbol: CGImage?
        if let preRendered {
            cgSymbol = preRendered
        } else if Thread.isMainThread {
            cgSymbol = MainActor.assumeIsolated {
                preRenderFallbackSymbol(named: symbolName, pointSize: tileRect.width * 0.34)
            }
        } else {
            cgSymbol = nil
        }

        guard let cgSymbol else {
            let boxSize = tileRect.width * 0.38
            let boxRect = CGRect(
                x: tileRect.midX - boxSize / 2,
                y: tileRect.midY - boxSize / 2,
                width: boxSize,
                height: boxSize
            )
            let boxPath = CGPath(roundedRect: boxRect, cornerWidth: boxSize * 0.22, cornerHeight: boxSize * 0.22, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(CGColor(red: 0.08, green: 0.42, blue: 0.85, alpha: 0.90))
            ctx.addPath(boxPath)
            ctx.fillPath()
            ctx.restoreGState()
            return
        }
        let aspect = cgSymbol.height > 0 ? CGFloat(cgSymbol.width) / CGFloat(cgSymbol.height) : 1.0
        let targetH = tileRect.height * 0.42
        let targetW = min(tileRect.width * 0.56, targetH * aspect)
        let drawRect = CGRect(
            x: tileRect.midX - targetW / 2 - tileRect.width * 0.015,
            y: tileRect.midY - targetH / 2 + tileRect.height * 0.02,
            width: targetW,
            height: targetH
        )
        ctx.draw(cgSymbol, in: drawRect)
    }

    private static func resizedImage(_ image: CGImage, side: Int) -> CGImage? {
        if image.width == side && image.height == side {
            return image
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return ctx.makeImage()
    }

    private static func appendBigEndianUInt32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}
