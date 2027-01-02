import AppKit

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int) -> CGColor {
    CGColor(
        colorSpace: rgb,
        components: [CGFloat(hex >> 16) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, 1])!
}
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
    tile.appendRoundedRect(CGRect(x: 100, y: 100, width: 824, height: 824), xRadius: 195, yRadius: 195)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: color(0x172e50).copy(alpha: 0.25))
    c.addPath(tile.cgPath)
    c.setFillColor(color(0xffffff))
    c.fillPath()
    c.restoreGState()
    gradient(tile.cgPath, 0xffffff, 0xdceaff)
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
            c.setLineWidth(size <= 32 ? 67 : 55)
            c.setStrokeColor(color(0x0675f6))
            c.strokePath()
            c.restoreGState()
        }
    }
    let head = CGMutablePath()
    head.move(to: CGPoint(x: 512, y: 727))
    head.addCurve(
        to: CGPoint(x: 689, y: 530), control1: CGPoint(x: 640, y: 727), control2: CGPoint(x: 696, y: 652))
    head.addCurve(
        to: CGPoint(x: 512, y: 297), control1: CGPoint(x: 684, y: 394), control2: CGPoint(x: 606, y: 297))
    head.addCurve(
        to: CGPoint(x: 335, y: 530), control1: CGPoint(x: 418, y: 297), control2: CGPoint(x: 340, y: 394))
    head.addCurve(
        to: CGPoint(x: 512, y: 727), control1: CGPoint(x: 328, y: 652), control2: CGPoint(x: 384, y: 727))
    gradient(head, 0x37baff, 0x0753e4)
    c.setStrokeColor(color(0xffffff))
    c.setLineWidth(size <= 32 ? 47 : 35)
    for x in [444, 580] {
        c.move(to: CGPoint(x: x, y: 574))
        c.addLine(to: CGPoint(x: x, y: 538))
        c.strokePath()
    }
    c.move(to: CGPoint(x: 449, y: 452))
    c.addQuadCurve(to: CGPoint(x: 575, y: 452), control: CGPoint(x: 512, y: 386))
    c.strokePath()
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
