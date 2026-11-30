import AppKit
import SwiftUI

// The Astraea Orbit mark: nine white beads on a ring seen in perspective. Beads near the
// viewer (bottom right) are larger and rounder; far ones (top left) smaller and flatter.
// One geometry feeds the app icon, the permissions window, the menu bar icon and the logo files.

enum OrbitGeometry {
    struct Bead {
        let center: CGPoint
        let size: CGSize
        let angle: CGFloat
    }

    /// The nine beads, measured from the drawn logo (centre, full width and height, tilt in
    /// degrees; y down). Near beads (bottom right) are large and round, far ones (top left)
    /// small and flat.
    static let beads: [Bead] = [
        (222.9, 334.0, 111.2, 70.1, -34.4),
        (331.8, 236.3, 101.3, 58.8, -26.0),
        (482.6, 190.5, 111.6, 66.7, -11.3),
        (645.4, 221.6, 131.4, 87.4, 0.1),
        (753.0, 346.4, 158.5, 122.2, 9.4),
        (705.1, 534.6, 183.1, 158.4, 2.4),
        (484.1, 655.9, 181.4, 167.4, -17.7),
        (266.4, 608.7, 154.8, 133.6, -47.4),
        (183.5, 471.2, 130.0, 96.6, -44.1),
    ].map { Bead(center: CGPoint(x: $0.0, y: $0.1), size: CGSize(width: $0.2, height: $0.3),
                 angle: $0.4 * .pi / 180) }

    static func path() -> CGPath {
        let p = CGMutablePath()
        for b in beads {
            let t = CGAffineTransform(translationX: b.center.x, y: b.center.y).rotated(by: b.angle)
            p.addEllipse(in: CGRect(x: -b.size.width / 2, y: -b.size.height / 2,
                                    width: b.size.width, height: b.size.height), transform: t)
        }
        return p
    }

    static let mark = path()
    static let bounds = mark.boundingBoxOfPath

    /// Maps the mark into `rect`, centred and as large as fits.
    static func transform(into rect: CGRect) -> CGAffineTransform {
        let k = min(rect.width / bounds.width, rect.height / bounds.height)
        return CGAffineTransform(translationX: rect.midX - bounds.midX * k, y: rect.midY - bounds.midY * k)
            .scaledBy(x: k, y: k)
    }

    static func mark(in rect: CGRect) -> CGPath {
        var m = transform(into: rect)
        return mark.copy(using: &m)!
    }
}

/// The mark as a SwiftUI shape (white on black in the permissions window).
struct OrbitMark: View {
    var body: some View {
        OrbitShape().fill(Color.white)
            .aspectRatio(OrbitGeometry.bounds.width / OrbitGeometry.bounds.height, contentMode: .fit)
            .accessibilityLabel("Astraea Orbit")
    }
}

private struct OrbitShape: Shape {
    func path(in rect: CGRect) -> Path { Path(OrbitGeometry.mark(in: rect)) }
}

// MARK: - App icon, menu bar icon, logo files

enum LogoArt {
    /// White beads on a black tile.
    static func iconPNG(_ px: Int) -> Data {
        let s = CGFloat(px)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.translateBy(x: 0, y: s); ctx.scaleBy(x: 1, y: -1)

        let inset = s * 0.1
        let rect = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
        let squircle = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.225, cornerHeight: rect.width * 0.225, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.4).cgColor)
        ctx.addPath(squircle); ctx.setFillColor(.black); ctx.fillPath()
        ctx.restoreGState()

        let pad = rect.width * (px <= 32 ? 0.1 : 0.15)
        ctx.addPath(OrbitGeometry.mark(in: rect.insetBy(dx: pad, dy: pad)))
        ctx.setFillColor(.white); ctx.fillPath()

        // A fine edge so the black tile still reads on a dark Dock.
        ctx.addPath(squircle)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.setLineWidth(max(1, s * 0.004))
        ctx.strokePath()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    /// Writes a full .iconset (16…1024 px).
    static func writeIconset(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            try iconPNG(base).write(to: dir.appendingPathComponent("icon_\(base)x\(base).png"))
            try iconPNG(base * 2).write(to: dir.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
        }
    }

    /// The menu bar icon: the beads in one colour, as a template image.
    static func menuBarImage() -> NSImage {
        let img = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { r in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.addPath(OrbitGeometry.mark(in: r.insetBy(dx: 0.5, dy: 0.5)))
            ctx.setFillColor(.black); ctx.fillPath()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Astraea Orbit"
        return img
    }

    /// Writes SVG and PNG versions (white on black, black on white, and both on transparent)
    /// plus the 1024 px app icon.
    static func exportMono(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let b = OrbitGeometry.bounds
        let w: CGFloat = 1000, h = (w * b.height / b.width).rounded()
        let pad: CGFloat = 110
        let mark = OrbitGeometry.mark(in: CGRect(x: 0, y: 0, width: w, height: h).insetBy(dx: pad, dy: pad * h / w))

        var d = ""
        func f(_ v: CGFloat) -> String { String(format: "%.2f", v) }
        mark.applyWithBlock { e in
            let p = e.pointee.points
            switch e.pointee.type {
            case .moveToPoint: d += "M\(f(p[0].x)) \(f(p[0].y))"
            case .addLineToPoint: d += "L\(f(p[0].x)) \(f(p[0].y))"
            case .addQuadCurveToPoint: d += "Q\(f(p[0].x)) \(f(p[0].y)) \(f(p[1].x)) \(f(p[1].y))"
            case .addCurveToPoint: d += "C\(f(p[0].x)) \(f(p[0].y)) \(f(p[1].x)) \(f(p[1].y)) \(f(p[2].x)) \(f(p[2].y))"
            case .closeSubpath: d += "Z"
            @unknown default: break
            }
        }
        let variants: [(name: String, white: Bool, paper: Bool)] = [
            ("orbit-logo-white-on-black", true, true),
            ("orbit-logo-black-on-white", false, true),
            ("orbit-logo-white", true, false),
            ("orbit-logo-black", false, false),
        ]
        for v in variants {
            let ink = v.white ? "#FFFFFF" : "#000000", paper = v.white ? "#000000" : "#FFFFFF"
            let bg = v.paper ? "<rect width=\"100%\" height=\"100%\" fill=\"\(paper)\"/>" : ""
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 \(Int(w)) \(Int(h))" width="\(Int(w))" height="\(Int(h))">\
            <title>Astraea Orbit</title>\(bg)<path fill="\(ink)" d="\(d)"/></svg>
            """
            try svg.write(to: dir.appendingPathComponent(v.name + ".svg"), atomically: true, encoding: .utf8)

            let scale: CGFloat = 2
            let pw = Int(w * scale), ph = Int(h * scale)
            guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            ctx.translateBy(x: 0, y: CGFloat(ph)); ctx.scaleBy(x: scale, y: -scale)
            if v.paper {
                ctx.setFillColor(v.white ? .black : .white)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            }
            ctx.addPath(mark)
            ctx.setFillColor(v.white ? .white : .black)
            ctx.fillPath()
            if let img = ctx.makeImage() {
                try NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent(v.name + ".png"))
            }
        }
        try iconPNG(1024).write(to: dir.appendingPathComponent("orbit-app-icon-1024.png"))
    }
}
