import AppKit

/// Developer check (`--check-layout <dir> <files…>`): lays the menu out at every position on a
/// simulated screen, reports overlaps and off-screen bubbles, and draws the corners offscreen.
/// Nothing is shown and nothing is captured.
@MainActor
enum LayoutCheck {
    static func model(_ url: URL, at c: CGPoint, in bounds: CGRect, split: Bool) -> RadialModel {
        let (category, rings) = ActionCatalog.rings(for: url)
        let t = ActionCatalog.cornerActions(for: [url])
        return RadialModel(category: category, rings: rings, corners: t.bubbles, children: t.children,
                           center: c, bounds: bounds, allowSplit: split)
    }

    static func run(outDir: URL, files: [URL]) {
        let bounds = CGRect(x: 0, y: 33, width: 1512, height: 870)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for url in files {
            var off = 0, overlap = 0, worse = 0, total = 0, offBefore = 0, overlapBefore = 0
            var maxBefore: CGFloat = 0, maxAfter: CGFloat = 0, rowsSeen: [Int: Int] = [:], slowest = 0.0
            func problems(_ m: RadialModel, _ c: CGPoint) -> (Int, Int) {
                var o = 0, v = 0
                func pt(_ p: RadialModel.Placed) -> CGPoint { CGPoint(x: c.x + p.offset.x, y: c.y + p.offset.y) }
                for (i, p) in m.placed.enumerated() {
                    let a = pt(p), half = p.size / 2
                    if !bounds.contains(CGRect(x: a.x - half, y: a.y - half, width: p.size, height: p.size)) { o += 1 }
                    for q in m.placed[(i + 1)...] {
                        // A "•••" and its hidden choices never show together.
                        if p.parent == q.id || q.parent == p.id { continue }
                        let b = pt(q)
                        if hypot(a.x - b.x, a.y - b.y) < (p.size + q.size) / 2 { v += 1 }
                    }
                }
                return (o, v)
            }
            for x in stride(from: bounds.minX + 30, through: bounds.maxX - 30, by: 24) {
                for y in stride(from: bounds.minY + 30, through: bounds.maxY - 30, by: 24) {
                    let c = CGPoint(x: x, y: y)
                    let before = model(url, at: c, in: bounds, split: false)
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let after = model(url, at: c, in: bounds, split: true)
                    slowest = max(slowest, CFAbsoluteTimeGetCurrent() - t0)
                    total += 1
                    let pa = problems(after, c), pb = problems(before, c)
                    if pa.0 > 0 { off += 1 }; if pa.1 > 0 { overlap += 1 }
                    if pb.0 > 0 { offBefore += 1 }; if pb.1 > 0 { overlapBefore += 1 }
                    if after.outerRadius > before.outerRadius + 0.5 { worse += 1 }
                    maxBefore = max(maxBefore, before.outerRadius); maxAfter = max(maxAfter, after.outerRadius)
                    rowsSeen[after.arcs.count, default: 0] += 1
                }
            }
            print(url.lastPathComponent, "positions", total, "| off-screen", off, "(one-arc:", offBefore, ") overlaps", overlap,
                  "(one-arc:", overlapBefore, ") bigger", worse, "| max radius", Int(maxBefore), "→", Int(maxAfter),
                  "| rings", rowsSeen.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "),
                  "| slowest ms", String(format: "%.1f", slowest * 1000))
            let spots: [(String, CGPoint)] = [("tr", CGPoint(x: 1430, y: 80)), ("tl", CGPoint(x: 80, y: 100)),
                                              ("br", CGPoint(x: 1430, y: 840)), ("left", CGPoint(x: 70, y: 460))]
            for (name, c) in spots {
                for split in [false, true] {
                    let m = model(url, at: c, in: bounds, split: split)
                    print("  ", name, split ? "after" : "before", "rings", m.arcs.map { Int($0.radius) })
                    if let png = draw(m, c, bounds) {
                        try? png.write(to: outDir.appendingPathComponent("\(url.pathExtension)-\(name)-\(split ? "after" : "before").png"))
                    }
                }
            }
        }
    }

    private static func draw(_ m: RadialModel, _ c: CGPoint, _ bounds: CGRect) -> Data? {
        let img = NSImage(size: NSSize(width: bounds.maxX, height: bounds.maxY), flipped: true) { r in
            NSColor.black.setFill(); r.fill()
            NSColor.darkGray.setStroke(); NSBezierPath(rect: bounds).stroke()
            NSColor.lightGray.setFill(); NSBezierPath(rect: CGRect(x: c.x - 24, y: c.y - 24, width: 48, height: 48)).fill()
            for a in m.arcs {
                let p = CGMutablePath()
                p.addArc(center: c, radius: a.radius, startAngle: a.start, endAngle: a.end, clockwise: false)
                let ctx = NSGraphicsContext.current!.cgContext
                ctx.addPath(p); ctx.setLineWidth(12); ctx.setStrokeColor(NSColor(white: 0.25, alpha: 1).cgColor); ctx.strokePath()
            }
            for p in m.placed {
                let o = CGRect(x: c.x + p.offset.x - p.size / 2, y: c.y + p.offset.y - p.size / 2, width: p.size, height: p.size)
                (p.parent != nil ? NSColor.systemBrown : p.ring == 99 ? NSColor.systemBlue : NSColor(white: 0.3, alpha: 1)).setFill()
                NSBezierPath(ovalIn: o).fill()
                let t = NSAttributedString(string: p.action.title.isEmpty ? p.action.id : p.action.title,
                                           attributes: [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.white])
                t.draw(at: CGPoint(x: o.midX - t.size().width / 2, y: o.midY - t.size().height / 2))
            }
            return true
        }
        return img.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?.representation(using: .png, properties: [:])
    }
}
