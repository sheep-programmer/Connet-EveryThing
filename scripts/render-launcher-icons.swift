// Code-native companion to app/assets/branding/cet-mark.svg.
// Usage: swift scripts/render-launcher-icons.swift app/macos/Runner/Assets.xcassets/AppIcon.appiconset
import AppKit
import Foundation

let target = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app/macos/Runner/Assets.xcassets/AppIcon.appiconset"
try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
for size in [16, 32, 64, 128, 256, 512, 1024] {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: image)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let canvas = context.cgContext
    canvas.scaleBy(x: CGFloat(size) / 108, y: CGFloat(size) / 108)
    canvas.setAllowsAntialiasing(true)
    let square = NSBezierPath(roundedRect: NSRect(x: 8, y: 8, width: 92, height: 92), xRadius: 22, yRadius: 22)
    NSGradient(starting: NSColor(srgbRed: 0.09, green: 0.20, blue: 0.29, alpha: 1),
               ending: NSColor(srgbRed: 0.035, green: 0.055, blue: 0.086, alpha: 1))!.draw(in: square, angle: -45)
    NSColor(srgbRed: 0.16, green: 0.26, blue: 0.33, alpha: 1).setStroke()
    square.lineWidth = 0.8; square.stroke()
    let blue = NSColor(srgbRed: 0.224, green: 0.741, blue: 0.949, alpha: 1)
    blue.setStroke()
    let wire = NSBezierPath()
    for (i, p) in [NSPoint(x: 73, y: 36), NSPoint(x: 54, y: 25), NSPoint(x: 35, y: 36),
                   NSPoint(x: 35, y: 72), NSPoint(x: 54, y: 83), NSPoint(x: 73, y: 72)].enumerated() {
        if i == 0 { wire.move(to: p) } else { wire.line(to: p) }
    }
    wire.lineWidth = size <= 32 ? 6 : 5
    wire.lineCapStyle = .round; wire.lineJoinStyle = .round; wire.stroke()
    blue.setFill()
    for (x, y, r) in [(73.0, 36.0, 6.0), (73, 72, 6), (35, 36, 4.5), (35, 72, 4.5)] {
        NSBezierPath(ovalIn: NSRect(x: x-r, y: y-r, width: r*2, height: r*2)).fill()
    }
    NSColor(srgbRed: 0.85, green: 0.96, blue: 1, alpha: 1).setFill()
    for y in [36.0, 72.0] { NSBezierPath(ovalIn: NSRect(x: 71, y: y-2, width: 4, height: 4)).fill() }
    NSColor(srgbRed: 0.925, green: 0.98, blue: 1, alpha: 1).setStroke()
    let prompt = NSBezierPath()
    prompt.move(to: NSPoint(x: 53, y: 44)); prompt.line(to: NSPoint(x: 64, y: 54)); prompt.line(to: NSPoint(x: 53, y: 64))
    prompt.lineWidth = 4; prompt.lineCapStyle = .round; prompt.lineJoinStyle = .round; prompt.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let file = URL(fileURLWithPath: target).appendingPathComponent("app_icon_\(size).png")
    try image.representation(using: .png, properties: [:])!.write(to: file)
}
print("Rendered 7 CET launcher sizes.")
