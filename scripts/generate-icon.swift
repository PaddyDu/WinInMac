import AppKit
import CoreGraphics
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS squircle inset (~9.7% margin for 1024px standard icon grid)
    let margin = s * 0.095
    let cardRect = CGRect(x: margin, y: margin, width: s - margin * 2, height: s - margin * 2)
    let cornerRadius = cardRect.width * 0.2237
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Deep graphite-slate background gradient
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let bgColors = [
        CGColor(red: 0.11, green: 0.14, blue: 0.20, alpha: 1.0),
        CGColor(red: 0.06, green: 0.08, blue: 0.12, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: cardRect.midX, y: cardRect.maxY),
            end: CGPoint(x: cardRect.midX, y: cardRect.minY),
            options: []
        )
    }

    // Subtle crisp inner highlight at top edge
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.addPath(cardPath)
    ctx.strokePath()

    // Outer Mac display frame (representing native macOS host window)
    let hostRect = CGRect(
        x: cardRect.minX + cardRect.width * 0.14,
        y: cardRect.minY + cardRect.height * 0.18,
        width: cardRect.width * 0.72,
        height: cardRect.height * 0.58
    )
    let hostRadius = cardRect.width * 0.075
    let hostPath = CGPath(roundedRect: hostRect, cornerWidth: hostRadius, cornerHeight: hostRadius, transform: nil)
    ctx.setFillColor(CGColor(red: 0.16, green: 0.21, blue: 0.30, alpha: 1.0))
    ctx.addPath(hostPath)
    ctx.fillPath()

    ctx.setStrokeColor(CGColor(red: 0.45, green: 0.58, blue: 0.78, alpha: 0.45))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.addPath(hostPath)
    ctx.strokePath()

    // Inner bright indigo-cyan 2x2 geometric workspace panes (original geometric bridge emblem)
    let gridInsetX = hostRect.width * 0.16
    let gridInsetY = hostRect.height * 0.18
    let gridRect = hostRect.insetBy(dx: gridInsetX, dy: gridInsetY)
    let gap = gridRect.width * 0.09
    let paneW = (gridRect.width - gap) / 2.0
    let paneH = (gridRect.height - gap) / 2.0
    let paneR = max(1.0, paneW * 0.18)

    let paneColors: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (0.36, 0.72, 0.98, 1.0), // Top-left
        (0.24, 0.56, 0.94, 1.0), // Top-right
        (0.24, 0.56, 0.94, 0.85), // Bottom-left
        (0.46, 0.82, 0.98, 1.0)  // Bottom-right
    ]

    let rects = [
        CGRect(x: gridRect.minX, y: gridRect.minY + paneH + gap, width: paneW, height: paneH),
        CGRect(x: gridRect.minX + paneW + gap, y: gridRect.minY + paneH + gap, width: paneW, height: paneH),
        CGRect(x: gridRect.minX, y: gridRect.minY, width: paneW, height: paneH),
        CGRect(x: gridRect.minX + paneW + gap, y: gridRect.minY, width: paneW, height: paneH)
    ]

    for (i, r) in rects.enumerated() {
        let c = paneColors[i]
        ctx.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: c.3))
        let p = CGPath(roundedRect: r, cornerWidth: paneR, cornerHeight: paneR, transform: nil)
        ctx.addPath(p)
        ctx.fillPath()
    }

    // Minimal Mac display stand / dock bar at bottom
    let standW = cardRect.width * 0.30
    let standH = cardRect.height * 0.042
    let standRect = CGRect(
        x: cardRect.midX - standW / 2.0,
        y: cardRect.minY + cardRect.height * 0.105,
        width: standW,
        height: standH
    )
    let standPath = CGPath(roundedRect: standRect, cornerWidth: standH / 2.0, cornerHeight: standH / 2.0, transform: nil)
    ctx.setFillColor(CGColor(red: 0.65, green: 0.74, blue: 0.88, alpha: 0.80))
    ctx.addPath(standPath)
    ctx.fillPath()

    ctx.restoreGState()

    guard let image = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in specs {
    if let data = renderIcon(size: px) {
        try data.write(to: outDir.appendingPathComponent(filename))
    }
}
print("Generated \(specs.count) icon assets.")
