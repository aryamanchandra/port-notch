// Draws AppIcon.icns: swift Resources/make-icon.swift
import AppKit

func draw(_ size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = NSAffineTransform()
    scale.scale(by: size / 1024)
    scale.concat()

    // Everything below is drawn on a 412-point tile, y down.
    let tile = NSAffineTransform()
    tile.translateX(by: 100, yBy: 924)
    tile.scaleX(by: 2, yBy: -2)
    tile.concat()

    let background = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 412, height: 412), xRadius: 93, yRadius: 93)
    NSGradient(starting: NSColor(srgbRed: 0.29, green: 0.30, blue: 0.34, alpha: 1),
               ending: NSColor(srgbRed: 0.09, green: 0.094, blue: 0.11, alpha: 1))!.draw(in: background, angle: 90)

    let notch = NSBezierPath()
    notch.move(to: NSPoint(x: 0, y: 96))
    notch.curve(to: NSPoint(x: 40, y: 130), controlPoint1: NSPoint(x: 0, y: 122), controlPoint2: NSPoint(x: 14, y: 130))
    notch.line(to: NSPoint(x: 132, y: 130))
    notch.curve(to: NSPoint(x: 178, y: 176), controlPoint1: NSPoint(x: 162, y: 130), controlPoint2: NSPoint(x: 178, y: 146))
    notch.line(to: NSPoint(x: 178, y: 236))
    notch.curve(to: NSPoint(x: 132, y: 282), controlPoint1: NSPoint(x: 178, y: 266), controlPoint2: NSPoint(x: 162, y: 282))
    notch.line(to: NSPoint(x: 40, y: 282))
    notch.curve(to: NSPoint(x: 0, y: 316), controlPoint1: NSPoint(x: 14, y: 282), controlPoint2: NSPoint(x: 0, y: 290))
    notch.close()
    NSColor.black.setFill()
    notch.fill()

    func pill(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ color: NSColor) {
        color.setFill()
        let radius = min(width, height) / 2
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: height), xRadius: radius, yRadius: radius).fill()
    }
    pill(112, 168, 22, 76, NSColor(srgbRed: 1, green: 0.62, blue: 0.04, alpha: 1))
    pill(226, 158, 112, 20, .white)
    pill(226, 196, 84, 20, .white.withAlphaComponent(0.6))
    pill(226, 234, 100, 20, .white.withAlphaComponent(0.35))
    return rep.representation(using: .png, properties: [:])!
}

let here = URL(filePath: #filePath).deletingLastPathComponent()
let set = FileManager.default.temporaryDirectory.appending(path: "AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try draw(CGFloat(points)).write(to: set.appending(path: "icon_\(points)x\(points).png"))
    try draw(CGFloat(points * 2)).write(to: set.appending(path: "icon_\(points)x\(points)@2x.png"))
}
let tool = try Process.run(URL(filePath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", here.appending(path: "AppIcon.icns").path])
tool.waitUntilExit()
exit(tool.terminationStatus)
