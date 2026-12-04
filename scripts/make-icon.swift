// Draws Hoardscope's app icon and writes it as an .icns file.
// Usage: swift scripts/make-icon.swift Support/AppIcon.icns
//
// A lens over a hoard: bars sorted by size (like the app's rows, the biggest one "hot" orange),
// magnified where the lens passes over them. Drawn as vectors at every size, so small sizes stay sharp.
import AppKit

let output = CommandLine.arguments.dropFirst().first ?? "Support/AppIcon.icns"

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Bars, bottom edge y and width, on the 1024 grid (y grows upwards).
let bars: [(y: CGFloat, width: CGFloat, fill: CGColor)] = [
    (660, 560, color(0xF97316)),        // the biggest: hot
    (548, 440, color(0xFBBF24, 0.9)),
    (436, 330, color(0xCBD5E1, 0.75)),
    (324, 220, color(0x94A3B8, 0.6)),
]
let barX: CGFloat = 214, barHeight: CGFloat = 74

func drawBars(_ ctx: CGContext) {
    for bar in bars {
        let rect = CGRect(x: barX, y: bar.y, width: bar.width, height: barHeight)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 37, cornerHeight: 37, transform: nil))
        ctx.setFillColor(bar.fill)
        ctx.fillPath()
    }
}

func drawIcon(_ ctx: CGContext, pixels: Int) {
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)

    // Body: the macOS icon shape on the standard grid (824 pt square, 100 pt margins), with a shadow.
    let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 186, cornerHeight: 186, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.35))
    ctx.addPath(body)
    ctx.setFillColor(color(0x111A33))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    let background = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                colors: [color(0x2A3A72), color(0x0E1630)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    drawBars(ctx)

    // The lens: what it covers, magnified.
    let center = CGPoint(x: 610, y: 515), radius: CGFloat = 172
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    ctx.clip()
    ctx.setFillColor(color(0x1B2750))
    ctx.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: 1.4, y: 1.4)
    ctx.translateBy(x: -center.x, y: -center.y)
    drawBars(ctx)
    ctx.restoreGState()

    // Glass sheen, ring and handle.
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    ctx.clip()
    let sheen = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                           colors: [color(0xFFFFFF, 0.22), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: center.x - radius, y: center.y + radius),
                           end: CGPoint(x: center.x, y: center.y), options: [])
    ctx.restoreGState()

    ctx.setLineCap(.round)
    let angle = -CGFloat.pi / 4
    let handleStart = CGPoint(x: center.x + cos(angle) * (radius + 14), y: center.y + sin(angle) * (radius + 14))
    let handleEnd = CGPoint(x: handleStart.x + cos(angle) * 140, y: handleStart.y + sin(angle) * 140)
    ctx.setStrokeColor(color(0xE2E8F0))
    ctx.setLineWidth(74)
    ctx.move(to: handleStart)
    ctx.addLine(to: handleEnd)
    ctx.strokePath()

    ctx.setStrokeColor(color(0xF8FAFC))
    ctx.setLineWidth(42)
    ctx.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    ctx.strokePath()
    ctx.restoreGState()
}

func png(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    drawIcon(context.cgContext, pixels: pixels)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Hoardscope-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try png(pixels: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try png(pixels: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
if iconutil.terminationStatus != 0 { exit(1) }
// A preview PNG next to the .icns, for looking at the design.
try png(pixels: 1024).write(to: URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("png"))
print("wrote \(output)")
