import AppKit
import CoreGraphics

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app"
let size = 1024

func drawIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else { img.unlockFocus(); return img }
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))

    // Soft outer shadow + rounded-square icon tile (Apple-like margin)
    let tile = CGRect(x: 72, y: 72, width: 880, height: 880)
    let radius: CGFloat = 196
    let path = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: NSColor.black.withAlphaComponent(0.32).cgColor)
    NSColor(calibratedRed: 0.13, green: 0.25, blue: 0.86, alpha: 1).setFill()
    path.fill()
    ctx.restoreGState()

    // Main gradient
    ctx.saveGState()
    path.addClip()
    let colors = [
        NSColor(calibratedRed: 0.22, green: 0.48, blue: 1.00, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.16, green: 0.27, blue: 0.86, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.20, green: 0.14, blue: 0.58, alpha: 1).cgColor
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 170, y: 900), end: CGPoint(x: 850, y: 110), options: [])

    // Top-left highlight glow
    let glowColors = [NSColor.white.withAlphaComponent(0.28).cgColor, NSColor.white.withAlphaComponent(0.0).cgColor] as CFArray
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glowColors, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 330, y: 840), startRadius: 0, endCenter: CGPoint(x: 330, y: 840), endRadius: 520, options: [])

    // Decorative concentric signal rings
    let center = CGPoint(x: 512, y: 512)
    for (i, r) in [280.0, 360.0, 440.0].enumerated() {
        ctx.setStrokeColor(NSColor.white.withAlphaComponent([0.075, 0.055, 0.035][i]).cgColor)
        ctx.setLineWidth(10)
        ctx.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    }
    ctx.restoreGState()

    // Inner border highlight
    let border = NSBezierPath(roundedRect: tile.insetBy(dx: 5, dy: 5), xRadius: radius - 5, yRadius: radius - 5)
    NSColor.white.withAlphaComponent(0.22).setStroke()
    border.lineWidth = 5
    border.stroke()

    // Symbol: antenna with radio waves
    let config = NSImage.SymbolConfiguration(pointSize: 430, weight: .semibold)
    if let symbol = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: "btether")?.withSymbolConfiguration(config) {
        let tinted = NSImage(size: symbol.size)
        tinted.lockFocus()
        NSColor.white.set()
        let rect = NSRect(origin: .zero, size: symbol.size)
        symbol.draw(in: rect)
        rect.fill(using: .sourceAtop)
        tinted.unlockFocus()
        let s = symbol.size
        let scale = min(560.0 / s.width, 500.0 / s.height)
        let w = s.width * scale, h = s.height * scale
        let target = NSRect(x: center.x - w / 2, y: center.y - h / 2 - 8, width: w, height: h)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        tinted.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0)
        ctx.restoreGState()
    }

    img.unlockFocus()
    return img
}

let image = drawIcon()
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: size, height: size)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
NSGraphicsContext.restoreGraphicsState()
let png = rep.representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: "\(outDir)/icon-preview.png"))
print("wrote \(outDir)/icon-preview.png")
