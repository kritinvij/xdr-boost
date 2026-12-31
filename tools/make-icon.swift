// Draws the app icon into an .iconset folder for iconutil.
// The icon is drawn from code, so the repo carries no binary image and
// upstream merges never conflict on one.
//
// Usage: make-icon <output.iconset>

import AppKit

guard CommandLine.arguments.count == 2 else {
    fputs("usage: make-icon <output.iconset>\n", stderr)
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

// A superellipse is closer to the macOS icon shape than a rounded rect
func squircle(in rect: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let steps = 360
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + a * copysign(pow(abs(c), 2 / n), c)
        let y = rect.midY + b * copysign(pow(abs(s), 2 / n), s)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

// All coordinates are on Apple's 1024-point icon grid: an 824-point body
// centered with a 100-point margin for the shadow
func drawIcon(_ ctx: CGContext) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(in: body)
    let center = CGPoint(x: 512, y: 512)

    // Drop shadow under the body
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.35))
    ctx.addPath(shape)
    ctx.setFillColor(color(0x0B0D26))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()

    // Night-blue background, lighter at the top
    let background = CGGradient(colorsSpace: space,
                                colors: [color(0x343A8C), color(0x0B0D26)] as CFArray,
                                locations: [0, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Warm glow around the sun
    let glow = CGGradient(colorsSpace: space,
                          colors: [color(0xFFC83D, 0.60), color(0xFFC83D, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 400, options: [])

    // Eight rays
    ctx.setLineCap(.round)
    ctx.setLineWidth(58)
    ctx.setStrokeColor(color(0xFFD54A))
    for i in 0..<8 {
        let angle = CGFloat(i) * .pi / 4
        let inner: CGFloat = 225, outer: CGFloat = 320
        ctx.move(to: CGPoint(x: center.x + inner * cos(angle), y: center.y + inner * sin(angle)))
        ctx.addLine(to: CGPoint(x: center.x + outer * cos(angle), y: center.y + outer * sin(angle)))
    }
    ctx.strokePath()

    // Sun disc, white-hot in the middle
    let disc = CGGradient(colorsSpace: space,
                          colors: [color(0xFFFFFF), color(0xFFF3C4), color(0xFFD54A)] as CFArray,
                          locations: [0, 0.45, 1])!
    ctx.addEllipse(in: CGRect(x: center.x - 160, y: center.y - 160, width: 320, height: 320))
    ctx.clip()
    ctx.drawRadialGradient(disc, startCenter: center, startRadius: 0, endCenter: center, endRadius: 160, options: [])
    ctx.restoreGState()
}

func writePNG(pixels: Int, to url: URL) throws {
    guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw NSError(domain: "make-icon", code: 1)
    }
    // Draw each size from the vector shapes so small sizes stay sharp
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    drawIcon(ctx)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

for points in [16, 32, 128, 256, 512] {
    try writePNG(pixels: points, to: outDir.appendingPathComponent("icon_\(points)x\(points).png"))
    try writePNG(pixels: points * 2, to: outDir.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
