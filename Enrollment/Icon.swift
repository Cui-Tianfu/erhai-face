import AppKit

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: Int) -> CGColor {
    CGColor(
        colorSpace: rgb,
        components: [CGFloat(hex >> 16) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, 1])!
}

/// The eyes + smile from our icon. The HUD and app icon use it in pale glowing
/// cyan, while the light preview well uses a deeper azure so it stays legible.
func drawSmile(_ c: CGContext, ink: Int, glow: Int, glowAlpha: CGFloat) {
    c.saveGState()
    c.setLineCap(.round)
    c.setShadow(offset: CGSize(width: 0, height: 0), blur: 18, color: color(glow).copy(alpha: glowAlpha))
    c.setStrokeColor(color(ink))
    c.setLineWidth(59)
    for x in [430, 594] {
        c.move(to: CGPoint(x: x, y: 590))
        c.addLine(to: CGPoint(x: x, y: 482))
        c.strokePath()
    }
    c.setLineWidth(53)
    c.move(to: CGPoint(x: 388, y: 432))
    c.addQuadCurve(to: CGPoint(x: 636, y: 432), control: CGPoint(x: 512, y: 326))
    c.strokePath()
    c.restoreGState()
}

/// The one unified mark: original-style blue scan brackets with the glowing eyes
/// and smile. Used in the HUD and in the Dock / Focus app icon.
func drawMark(_ c: CGContext) {
    c.setLineCap(.round)
    for x in [-1, 1] {
        for y in [-1, 1] {
            c.saveGState()
            c.translateBy(x: 512, y: 512)
            c.scaleBy(x: CGFloat(x), y: CGFloat(y))
            c.move(to: CGPoint(x: 139, y: 272))
            c.addLine(to: CGPoint(x: 194, y: 272))
            c.addArc(tangent1End: CGPoint(x: 272, y: 272), tangent2End: CGPoint(x: 272, y: 139), radius: 78)
            c.addLine(to: CGPoint(x: 272, y: 139))
            c.setLineWidth(62)
            c.setStrokeColor(color(0x1a9bff))
            c.strokePath()
            c.restoreGState()
        }
    }
    drawSmile(c, ink: 0x9ee4ff, glow: 0x4ac8ff, glowAlpha: 0.64)
}

/// Transparent HUD mark: brackets + glowing eyes/smile only, no face oval or tile.
func renderMark(_ size: Int) -> CGImage {
    let c = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8,
        bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    drawMark(c)
    return c.makeImage()!
}

/// App/Dock icon: the same dark rounded island as the HUD carrying the same mark.
func render(_ size: Int) -> CGImage {
    let c = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8,
        bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)

    func gradient(_ path: CGPath, _ top: Int, _ bottom: Int) {
        c.saveGState()
        c.addPath(path)
        c.clip()
        let bounds = path.boundingBoxOfPath
        let g = CGGradient(colorsSpace: rgb, colors: [color(top), color(bottom)] as CFArray, locations: nil)!
        c.drawLinearGradient(
            g, start: CGPoint(x: 512, y: bounds.maxY),
            end: CGPoint(x: 512, y: bounds.minY), options: [])
        c.restoreGState()
    }

    let tile = NSBezierPath()
    tile.appendRoundedRect(CGRect(x: 100, y: 100, width: 824, height: 824), xRadius: 205, yRadius: 205)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: color(0x0a2a6a).copy(alpha: 0.28))
    c.addPath(tile.cgPath)
    c.setFillColor(color(0x000000))
    c.fillPath()
    c.restoreGState()
    gradient(tile.cgPath, 0x080b12, 0x000000)

    c.saveGState()
    c.addPath(tile.cgPath)
    c.setStrokeColor(color(0xffffff).copy(alpha: 0.10)!)
    c.setLineWidth(7)
    c.strokePath()
    c.restoreGState()

    c.saveGState()
    c.translateBy(x: 102, y: 102)
    c.scaleBy(x: 820.0 / 1024.0, y: 820.0 / 1024.0)
    drawMark(c)
    c.restoreGState()
    return c.makeImage()!
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        let bmp = NSBitmapImageRep(cgImage: render(points * scale))
        try bmp.representation(using: .png, properties: [:])!.write(
            to: URL(fileURLWithPath: "build/AppIcon.iconset/" + name))
    }
}

let mark = NSBitmapImageRep(cgImage: renderMark(512))
try mark.representation(using: .png, properties: [:])!.write(
    to: URL(fileURLWithPath: "Resources/hud-mark.png"))
