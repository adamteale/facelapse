// Draws scripts/AppIcon.icns: swift scripts/make_icon.swift
import AppKit

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let plate = NSBezierPath(
        roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s),
        xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(starting: NSColor(srgbRed: 0.99, green: 0.72, blue: 0.42, alpha: 1),
               ending: NSColor(srgbRed: 0.86, green: 0.33, blue: 0.38, alpha: 1))!
        .draw(in: plate, angle: -70)
    plate.addClip()
    // The same face three times, growing and coming forward.
    for (x, r, alpha) in [(330.0, 120.0, 0.35), (450.0, 165.0, 0.6), (610.0, 215.0, 1.0)] {
        let c = NSPoint(x: x * s, y: 530 * s), r = r * s
        NSColor(white: 1, alpha: alpha).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - r * 0.86, y: c.y - r, width: r * 1.72, height: r * 2)).fill()
        guard alpha == 1 else { continue }
        let ink = NSColor(srgbRed: 0.45, green: 0.14, blue: 0.24, alpha: 1)
        ink.setFill()
        for dx in [-0.34, 0.34] {
            NSBezierPath(ovalIn: NSRect(
                x: c.x + dx * r - 0.09 * r, y: c.y + 0.08 * r, width: 0.18 * r, height: 0.24 * r)).fill()
        }
        let smile = NSBezierPath()
        smile.appendArc(withCenter: NSPoint(x: c.x, y: c.y - 0.12 * r), radius: 0.4 * r,
                        startAngle: 205, endAngle: 335)
        smile.lineWidth = 0.09 * r
        smile.lineCapStyle = .round
        ink.setStroke()
        smile.stroke()
    }
    return rep.representation(using: .png, properties: [:])!
}

let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "scripts/AppIcon.icns"]
try p.run()
p.waitUntilExit()
exit(p.terminationStatus)
