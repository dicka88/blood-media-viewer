// Draws the app icon. Regenerate with: swift icon.swift && iconutil -c icns AppIcon.iconset
import AppKit

let canvas = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}
func gradient(_ path: CGPath, _ top: UInt32, _ bottom: UInt32) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let g = CGGradient(colorsSpace: space, colors: [rgb(top), rgb(bottom)] as CFArray, locations: [0, 1])!
    let box = path.boundingBox
    ctx.drawLinearGradient(g, start: CGPoint(x: box.midX, y: box.maxY), end: CGPoint(x: box.midX, y: box.minY), options: [])
    ctx.restoreGState()
}
func shadowed(_ path: CGPath, _ blur: CGFloat, _ drop: CGFloat, _ alpha: CGFloat, _ fill: CGColor) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -drop), blur: blur, color: rgb(0x000000, alpha))
    ctx.addPath(path)
    ctx.setFillColor(fill)
    ctx.fillPath()
    ctx.restoreGState()
}

// The macOS icon grid: an 824pt rounded square centred on a 1024pt canvas.
let base = rounded(CGRect(x: 100, y: 100, width: 824, height: 824), 186)
shadowed(base, 28, 14, 0.30, rgb(0x2b2f8f))
gradient(base, 0x5aa9ff, 0x3b2fb8)

// A tilted print behind the main one.
ctx.saveGState()
ctx.translateBy(x: 512, y: 512)
ctx.rotate(by: 0.16)
shadowed(rounded(CGRect(x: -268, y: -212, width: 536, height: 424), 44), 30, 14, 0.25, rgb(0xffffff, 0.55))
ctx.restoreGState()

let card = CGRect(x: 222, y: 278, width: 560, height: 440)
shadowed(rounded(card, 46), 44, 22, 0.35, rgb(0xffffff))
let photo = card.insetBy(dx: 30, dy: 30)
let window = rounded(photo, 22)
gradient(window, 0xbfe6ff, 0xfff1d6)
ctx.saveGState()
ctx.addPath(window)
ctx.clip()
ctx.setFillColor(rgb(0xffb020))
ctx.fillEllipse(in: CGRect(x: photo.minX + 66, y: photo.maxY - 150, width: 96, height: 96))
func hill(_ points: [CGPoint], _ color: UInt32) {
    ctx.beginPath()
    ctx.addLines(between: points)
    ctx.closePath()
    ctx.setFillColor(rgb(color))
    ctx.fillPath()
}
let floor = photo.minY
hill([CGPoint(x: photo.minX, y: floor), CGPoint(x: 420, y: floor + 230), CGPoint(x: 600, y: floor)], 0x2fbf87)
hill([CGPoint(x: 400, y: floor), CGPoint(x: 600, y: floor + 300), CGPoint(x: photo.maxX + 40, y: floor)], 0x14956a)
ctx.restoreGState()

// The play badge says video too.
let badge = CGPath(ellipseIn: CGRect(x: 632, y: 196, width: 212, height: 212), transform: nil)
shadowed(badge, 30, 14, 0.35, rgb(0xff4d5e))
gradient(badge, 0xff6b78, 0xe8283c)
ctx.beginPath()
ctx.addLines(between: [CGPoint(x: 712, y: 358), CGPoint(x: 712, y: 246), CGPoint(x: 806, y: 302)])
ctx.closePath()
ctx.setFillColor(rgb(0xffffff))
ctx.fillPath()

let full = NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: canvas, height: canvas))
let dir = URL(fileURLWithPath: "AppIcon.iconset")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        full.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
    }
}
