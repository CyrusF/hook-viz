import AppKit
import Foundation

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = destination.appendingPathComponent("HookViz.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        NSColor(calibratedRed: 0.90, green: 0.94, blue: 0.90, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 55, y: 55, width: 914, height: 914), xRadius: 210, yRadius: 210).fill()
        let shield = NSBezierPath()
        shield.move(to: NSPoint(x: 512, y: 795)); shield.line(to: NSPoint(x: 755, y: 691)); shield.line(to: NSPoint(x: 755, y: 474))
        shield.curve(to: NSPoint(x: 512, y: 220), controlPoint1: NSPoint(x: 755, y: 354), controlPoint2: NSPoint(x: 625, y: 264))
        shield.curve(to: NSPoint(x: 269, y: 474), controlPoint1: NSPoint(x: 399, y: 264), controlPoint2: NSPoint(x: 269, y: 354))
        shield.line(to: NSPoint(x: 269, y: 691)); shield.close()
        NSColor(calibratedRed: 0.16, green: 0.40, blue: 0.32, alpha: 1).setFill(); shield.fill()
        NSColor.white.withAlphaComponent(0.92).setStroke()
        let hook = NSBezierPath(); hook.move(to: NSPoint(x: 575, y: 678)); hook.line(to: NSPoint(x: 575, y: 443))
        hook.curve(to: NSPoint(x: 438, y: 443), controlPoint1: NSPoint(x: 575, y: 355), controlPoint2: NSPoint(x: 438, y: 355))
        hook.lineWidth = 49; hook.lineCapStyle = .round; hook.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", destination.appendingPathComponent("HookViz.icns").path]
try task.run(); task.waitUntilExit()
guard task.terminationStatus == 0 else { exit(task.terminationStatus) }
try FileManager.default.removeItem(at: iconset)
