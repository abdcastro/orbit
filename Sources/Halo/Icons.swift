import SwiftUI

/// An action icon: an SF Symbol, or one of Halo's own drawings (names starting with "halo.").
struct HaloIcon: View {
    let name: String
    let size: CGFloat

    var body: some View {
        switch name {
        case "halo.compress":
            CompressArrowsShape(weight: 0.085)
                .stroke(style: StrokeStyle(lineWidth: size * 0.1, lineCap: .round, lineJoin: .round))
                .frame(width: size * 1.15, height: size * 1.15)
        case "halo.audiocrop":
            AudioCropIcon(size: size * 1.2)
        case "halo.merge":
            MergeSquaresIcon(size: size * 1.2)
        case "halo.unzip":
            UnzipIcon(size: size)
        default:
            Image(systemName: name)
                .font(.system(size: size, weight: .semibold))
        }
    }
}

/// Four arrows pointing in at a rounded square.
struct CompressArrowsShape: Shape {
    var weight: CGFloat
    func path(in r: CGRect) -> Path {
        let s = min(r.width, r.height)
        let o = CGPoint(x: r.midX - s / 2, y: r.midY - s / 2)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: o.x + x * s, y: o.y + y * s) }
        var path = Path()
        path.addRoundedRect(in: CGRect(origin: p(0.35, 0.35), size: CGSize(width: s * 0.3, height: s * 0.3)),
                            cornerSize: CGSize(width: s * 0.075, height: s * 0.075))
        let tip: CGFloat = 0.25, tail: CGFloat = 0.03, head: CGFloat = 0.09
        // top, bottom, left, right
        path.move(to: p(0.5, tail)); path.addLine(to: p(0.5, tip))
        path.move(to: p(0.5 - head, tip - head)); path.addLine(to: p(0.5, tip)); path.addLine(to: p(0.5 + head, tip - head))
        path.move(to: p(0.5, 1 - tail)); path.addLine(to: p(0.5, 1 - tip))
        path.move(to: p(0.5 - head, 1 - tip + head)); path.addLine(to: p(0.5, 1 - tip)); path.addLine(to: p(0.5 + head, 1 - tip + head))
        path.move(to: p(tail, 0.5)); path.addLine(to: p(tip, 0.5))
        path.move(to: p(tip - head, 0.5 - head)); path.addLine(to: p(tip, 0.5)); path.addLine(to: p(tip - head, 0.5 + head))
        path.move(to: p(1 - tail, 0.5)); path.addLine(to: p(1 - tip, 0.5))
        path.move(to: p(1 - tip + head, 0.5 - head)); path.addLine(to: p(1 - tip, 0.5)); path.addLine(to: p(1 - tip + head, 0.5 + head))
        return path
    }
}

/// A waveform inside a clip box with a trim handle on each side.
struct AudioCropIcon: View {
    let size: CGFloat
    var body: some View {
        Canvas { ctx, sz in
            let s = min(sz.width, sz.height)
            let o = CGPoint(x: (sz.width - s) / 2, y: (sz.height - s) / 2)
            func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: o.x + x * s, y: o.y + y * s, width: w * s, height: h * s)
            }
            let shading = GraphicsContext.Shading.foreground
            // Box
            ctx.stroke(Path(roundedRect: r(0.16, 0.24, 0.68, 0.52), cornerRadius: s * 0.05),
                       with: shading, lineWidth: s * 0.065)
            // Handles
            ctx.fill(Path(roundedRect: r(0.06, 0.14, 0.13, 0.72), cornerRadius: s * 0.05), with: shading)
            ctx.fill(Path(roundedRect: r(0.81, 0.14, 0.13, 0.72), cornerRadius: s * 0.05), with: shading)
            // Waveform
            let heights: [CGFloat] = [0.12, 0.26, 0.34, 0.2, 0.12]
            for (i, h) in heights.enumerated() {
                let x = 0.325 + CGFloat(i) * 0.0875
                var line = Path()
                line.move(to: CGPoint(x: o.x + x * s, y: o.y + (0.5 - h / 2) * s))
                line.addLine(to: CGPoint(x: o.x + x * s, y: o.y + (0.5 + h / 2) * s))
                ctx.stroke(line, with: shading, style: StrokeStyle(lineWidth: s * 0.055, lineCap: .round))
            }
        }
        .frame(width: size, height: size)
    }
}

/// Two overlapping squares, each with an arrow pointing in toward the shared middle.
struct MergeSquaresIcon: View {
    let size: CGFloat
    var body: some View {
        Canvas { ctx, sz in
            let s = min(sz.width, sz.height)
            let o = CGPoint(x: (sz.width - s) / 2, y: (sz.height - s) / 2)
            func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: o.x + x * s, y: o.y + y * s, width: w * s, height: h * s)
            }
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: o.x + x * s, y: o.y + y * s) }
            let shading = GraphicsContext.Shading.foreground
            let side: CGFloat = 0.6, radius = s * 0.12
            let a = r(0.03, 0.03, side, side), b = r(0.37, 0.37, side, side)
            ctx.fill(Path(roundedRect: a, cornerRadius: radius), with: shading)
            ctx.fill(Path(roundedRect: b, cornerRadius: radius), with: shading)
            // Overlap: cut out, then outlined, so the middle reads as the merged page.
            let overlap = a.intersection(b)
            ctx.blendMode = .destinationOut
            ctx.fill(Path(roundedRect: overlap.insetBy(dx: -s * 0.04, dy: -s * 0.04), cornerRadius: radius * 0.75),
                     with: .color(.black))
            // Arrows, cut out of each square, pointing at the middle.
            let arrow = StrokeStyle(lineWidth: s * 0.075, lineCap: .round, lineJoin: .round)
            for (from, to, d) in [(p(0.12, 0.12), p(0.28, 0.28), CGFloat(1)), (p(0.88, 0.88), p(0.72, 0.72), -1)] {
                var line = Path()
                line.move(to: from); line.addLine(to: to)
                line.move(to: CGPoint(x: to.x - d * s * 0.12, y: to.y))
                line.addLine(to: to)
                line.addLine(to: CGPoint(x: to.x, y: to.y - d * s * 0.12))
                ctx.stroke(line, with: .color(.black), style: arrow)
            }
            ctx.blendMode = .normal
            ctx.stroke(Path(roundedRect: overlap, cornerRadius: radius * 0.5), with: shading, lineWidth: s * 0.045)
        }
        .frame(width: size, height: size)
    }
}

/// The zipped-document symbol with an arrow lifting out of its corner.
struct UnzipIcon: View {
    let size: CGFloat
    var body: some View {
        ZStack {
            Image(systemName: "doc.zipper")
                .font(.system(size: size, weight: .semibold))
                .mask {
                    Rectangle()
                        .overlay {
                            Circle().frame(width: size * 0.78, height: size * 0.78)
                                .offset(x: size * 0.34, y: size * 0.3)
                                .blendMode(.destinationOut)
                        }
                        .compositingGroup()
                }
            Image(systemName: "arrow.up")
                .font(.system(size: size * 0.5, weight: .heavy))
                .offset(x: size * 0.34, y: size * 0.3)
        }
        .frame(width: size * 1.2, height: size * 1.2)
    }
}
