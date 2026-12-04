// Draws the background of the DMG window: ./make-dmg.sh compiles it with Sources/Halo/Logo.swift.
//   background <output.tiff>
// The window is 640 × 400 points. Orbit sits at (160, 190) and Applications at (480, 190); make-dmg.sh
// places the icons there. The TIFF holds a 1x and a 2x picture.
import AppKit

let W: CGFloat = 640, H: CGFloat = 400
let app = CGPoint(x: 160, y: 190), apps = CGPoint(x: 480, y: 190)

func draw(scale: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)
    NSGraphicsContext.saveGraphicsState()
    let g = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = g
    let ctx = g.cgContext
    ctx.translateBy(x: 0, y: H); ctx.scaleBy(x: 1, y: -1)   // y down, like Finder's icon positions

    // Black, with a faint glow behind the two icons.
    ctx.setFillColor(.black); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [CGColor(gray: 1, alpha: 0.07), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 1])!
    for c in [app, apps] {
        ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: 120, options: [])
    }

    // The arrow: beads on a shallow arc from Orbit to Applications, growing and brightening as they go,
    // like the near side of the logo's ring.
    let from = CGPoint(x: 250, y: 196), to = CGPoint(x: 380, y: 196), lift: CGFloat = 18, n = 7
    for i in 0..<n {
        let t = CGFloat(i) / CGFloat(n - 1)
        let p = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y - lift * 4 * t * (1 - t))
        let w = 5 + 7 * t, h = w * (0.62 + 0.3 * t)
        let slope = atan2(-lift * 4 * (1 - 2 * t), to.x - from.x)
        ctx.saveGState()
        ctx.translateBy(x: p.x, y: p.y); ctx.rotate(by: slope)
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.22 + 0.7 * t))
        ctx.fillEllipse(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        ctx.restoreGState()
    }
    // A fine arrowhead after the last bead.
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.92)); ctx.setLineWidth(1.6); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: 394, y: 187)); ctx.addLine(to: CGPoint(x: 403, y: 196)); ctx.addLine(to: CGPoint(x: 394, y: 205))
    ctx.strokePath()

    // The caption.
    let style = NSMutableParagraphStyle(); style.alignment = .center
    let caption = NSAttributedString(string: "Drag Orbit into Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        .foregroundColor: NSColor(white: 1, alpha: 0.55), .paragraphStyle: style, .kern: 0.2])
    ctx.saveGState(); ctx.translateBy(x: 0, y: H); ctx.scaleBy(x: 1, y: -1)   // text wants y up
    caption.draw(in: NSRect(x: 0, y: H - 352, width: W, height: 20))
    ctx.restoreGState()

    // The mark, small, above everything.
    ctx.addPath(OrbitGeometry.mark(in: CGRect(x: W / 2 - 15, y: 44, width: 30, height: 24)))
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.9)); ctx.fillPath()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let tiff = NSBitmapImageRep.tiffRepresentationOfImageReps(in: [draw(scale: 1), draw(scale: 2)], using: .lzw, factor: 0)!
try tiff.write(to: out)
if CommandLine.arguments.count > 2 {   // a PNG of the 2x picture, for previews
    try draw(scale: 2).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
}
