import SwiftUI
import AppKit

// MARK: - Model

@MainActor
final class RadialModel: ObservableObject {
    struct Placed: Identifiable {
        let action: HaloAction
        let ring: Int
        let angle: Double
        let radius: CGFloat
        let order: Int
        let size: CGFloat
        /// Set on bubbles hidden inside another one (the video "•••"), revealed when it's clicked.
        var parent: String? = nil
        /// Where a revealed child slides out from (offset from the halo centre).
        var from: CGPoint? = nil
        var id: String { action.id }
        var offset: CGPoint { CGPoint(x: CGFloat(cos(angle)) * radius, y: CGFloat(sin(angle)) * radius) }
    }

    /// The glass track a ring's bubbles sit on: a full circle, or an arc when the file is near a screen edge.
    struct RingArc {
        let radius: CGFloat
        let start: Double
        let end: Double
        let isFull: Bool
    }

    let bubbleSize: CGFloat
    let mix = GlassMix.current
    let arcs: [RingArc]
    let placed: [Placed]
    let ringThickness: CGFloat = 12
    let glassSpacing: CGFloat = 16
    static let bubbleGap: CGFloat = 14

    @Published var ringReveal: [CGFloat]
    @Published var reveal: [String: CGFloat] = [:]
    @Published var hovered: String?
    @Published var selected: String?
    @Published var blur: CGFloat = 0
    @Published var opacity: Double = 1
    @Published var scale: CGFloat = 1

    var onChoose: ((HaloAction) -> Void)?
    var onCancel: (() -> Void)?
    private(set) var interactive = false
    private(set) var closing = false

    var ringRadii: [CGFloat] { arcs.map(\.radius) }
    var outerRadius: CGFloat { ringRadii.max() ?? 90 }
    /// Half the size of the square the halo needs.
    var extent: CGFloat { (placed.map { $0.radius + $0.size * 0.8 }.max() ?? outerRadius + bubbleSize * 0.8) + 30 }

    /// - Parameters:
    ///   - center: the file's position, in the overlay's top-left coordinates.
    ///   - bounds: the usable screen area, same coordinates.
    static let cornerSize: CGFloat = 44

    init(category: FileCategory, rings: [RingSpec], corners: [HaloAction] = [], children: [HaloAction] = [],
         center: CGPoint, bounds: CGRect, allowSplit: Bool = true) {
        let isActions = category == .folder || (rings.first?.actions.allSatisfy { $0.kind != .undo && !$0.isConvert } ?? false)
        let size: CGFloat = isActions ? 62 : 50
        bubbleSize = size
        let step = size + Self.bubbleGap   // arc length between neighbouring bubble centres
        // Keep whole bubbles (even hovered + lifted ones) on screen.
        let safe = bounds.insetBy(dx: size * 0.6 + 8, dy: size * 0.6 + 8)

        let rows = Self.layout(rings.map(\.actions), base: isActions ? 84 : 96, step: step,
                               gap: size + glassSpacing + 6, center: center, safe: safe, allowSplit: allowSplit)
        var list: [Placed] = []
        for (i, row) in rows.enumerated() {
            for (k, a) in row.actions.enumerated() {
                list.append(Placed(action: a, ring: i, angle: row.angles[k], radius: row.arc.radius, order: list.count, size: size))
            }
        }
        let arcs = rows.map(\.arc)
        let order = list.count
        if !corners.isEmpty, let outer = arcs.last?.radius {
            let mid = arcs.last.flatMap { $0.isFull ? nil : ($0.start + $0.end) / 2 }
            list += Self.placeCorners(corners, children: children, outer: outer, ringBubble: size, ringMid: mid,
                                      center: center, bounds: bounds, order: order + 2)
        }
        self.arcs = arcs
        placed = list
        ringReveal = Array(repeating: 0, count: arcs.count)
    }

    struct Row {
        let actions: [HaloAction]
        let angles: [Double]
        let arc: RingArc
    }

    /// Places each group of options on a ring around `center`. Where a screen edge cuts the rings,
    /// one group may be split over two rings (so one group → at most two rings, PDF and video → at
    /// most three) when that makes the whole menu clearly smaller than one long arc.
    static func layout(_ groups: [[HaloAction]], base: CGFloat, step: CGFloat, gap: CGFloat,
                       center: CGPoint, safe: CGRect, allowSplit: Bool) -> [Row] {
        var spans: [CGFloat: ClosedRange<Double>?] = [:]
        func span(_ r: CGFloat) -> ClosedRange<Double>? {
            if let s = spans[r] { return s }
            let s = visibleSpan(center: center, radius: r, in: safe)
            spans[r] = .some(s)
            return s
        }
        /// The smallest ring at or beyond `minRadius` that fits every option at normal spacing.
        func place(_ actions: [HaloAction], minRadius: CGFloat, index: Int) -> Row {
            let n = actions.count
            var r = max(minRadius, CGFloat(n) * step / (2 * .pi))
            while true {
                guard let s = span(r) else {
                    // Whole circle is on screen: the classic halo.
                    let unit = 2 * Double.pi / Double(max(n, 1))
                    let first = -Double.pi / 2 + (index % 2 == 1 ? unit / 2 : 0)
                    return Row(actions: actions, angles: (0..<n).map { first + unit * Double($0) },
                               arc: RingArc(radius: r, start: 0, end: 2 * .pi, isFull: true))
                }
                let width = s.upperBound - s.lowerBound
                if n <= 1 || Double(r) * width / Double(n - 1) >= Double(step) || r > 1400 {
                    // Spread the bubbles over the visible arc, but never sparser than a full circle would be.
                    let delta = n <= 1 ? 0 : min(width / Double(n - 1), 2 * .pi / Double(n))
                    let total = delta * Double(max(n - 1, 0))
                    let first = (s.lowerBound + s.upperBound) / 2 - total / 2
                    return Row(actions: actions, angles: (0..<n).map { first + delta * Double($0) },
                               arc: RingArc(radius: r, start: first, end: first + total, isFull: false))
                }
                r += 4 // grow only as much as needed to fit every option at normal spacing
            }
        }
        func build(_ chunks: [[HaloAction]]) -> [Row] {
            var rows: [Row] = []
            for c in chunks {
                rows.append(place(c, minRadius: rows.last.map { $0.arc.radius + gap } ?? base, index: rows.count))
            }
            return rows
        }
        /// How unevenly spaced the bubbles are from ring to ring (breaks ties between splits).
        func unevenness(_ rows: [Row]) -> CGFloat {
            let gaps = rows.filter { $0.angles.count > 1 }.map { $0.arc.radius * CGFloat($0.angles[1] - $0.angles[0]) }
            return (gaps.max() ?? 0) - (gaps.min() ?? 0)
        }

        let groups = groups.filter { !$0.isEmpty }
        let single = build(groups)
        guard allowSplit, single.contains(where: { !$0.arc.isFull }) else { return single }
        var best = single
        var bestCost = (single.last?.arc.radius ?? 0) - 24   // an extra ring has to earn its place
        for (g, group) in groups.enumerated() where group.count >= 5 {
            for cut in 2...(group.count - 2) {
                var chunks = groups
                chunks.replaceSubrange(g...g, with: [Array(group[..<cut]), Array(group[cut...])])
                let rows = build(chunks)
                let cost = (rows.last?.arc.radius ?? 0) + unevenness(rows) * 0.02
                if cost < bestCost { best = rows; bestCost = cost }
            }
        }
        return best
    }

    /// The tool bubbles just outside the halo: compress at the bottom-right, crop at the bottom-left.
    /// Near an edge the pair moves to whichever side still has room; in a corner they sit side by
    /// side along the curve of the ring, both the same distance from it. Video's "•••" carries two hidden children.
    static func placeCorners(_ corners: [HaloAction], children: [HaloAction], outer: CGFloat, ringBubble: CGFloat,
                             ringMid: Double? = nil, center: CGPoint, bounds: CGRect, order: Int) -> [Placed] {
        let cs = cornerSize
        let d = outer + ringBubble / 2 + cs / 2 + 24
        let stackStep = cs + 18 // centre spacing that keeps two resting bubbles from merging
        let safe = bounds.insetBy(dx: cs * 0.6 + 8, dy: cs * 0.6 + 8)
        func point(_ a: Double, _ r: CGFloat) -> CGPoint {
            CGPoint(x: center.x + r * CGFloat(cos(a)), y: center.y + r * CGFloat(sin(a)))
        }
        func fits(_ a: Double, _ r: CGFloat) -> Bool { safe.contains(point(a, r)) }
        let br = Double.pi / 4, bl = 3 * Double.pi / 4, tr = -Double.pi / 4, tl = -3 * Double.pi / 4

        var spots: [(angle: Double, radius: CGFloat)] = []
        if corners.count == 1 {
            let a = [br, bl, tr, tl].first { fits($0, d) }
                ?? visibleSpan(center: center, radius: d, in: safe).map { ($0.lowerBound + $0.upperBound) / 2 } ?? br
            spots = [(a, d)]
        } else {
            // (compress, crop): bottom pair, top pair, right side (file at the left edge), left side.
            let pairs: [(Double, Double)] = [(br, bl), (tr, tl), (br, tr), (tl, bl)]
            if let pair = pairs.first(where: { fits($0.0, d) && fits($0.1, d) }) {
                spots = [(pair.0, d), (pair.1, d)]
            } else {
                let half = Double(asin(stackStep / 2 / d))
                let spanMid = visibleSpan(center: center, radius: d, in: safe).map { ($0.lowerBound + $0.upperBound) / 2 }
                let a = ([ringMid, spanMid].compactMap { $0 } + [br, bl, tr, tl])
                    .first { fits($0 - half, d) && fits($0 + half, d) } ?? spanMid ?? br
                // Compress on the right, crop on the left, as everywhere else.
                spots = [(a - half, d), (a + half, d)].sorted { point($0.0, $0.1).x > point($1.0, $1.1).x }
            }
        }

        var out: [Placed] = []
        for (k, action) in corners.prefix(spots.count).enumerated() {
            let spot = spots[k]
            let p = Placed(action: action, ring: 99, angle: spot.angle, radius: spot.radius, order: order + k, size: cs)
            out.append(p)
            guard action.kind == .videoMore, children.count == 2 else { continue }
            // The two choices open beside the "•••": along the ring if there's room, else outward,
            // never on top of the other tool bubble.
            let delta = 2 * Double(asin(stackStep / 2 / spot.radius))
            let (sa, sr) = (spot.angle, spot.radius)
            let options: [[(Double, CGFloat)]] = [
                [(sa - delta, sr), (sa + delta, sr)], [(sa, sr), (sa + delta, sr)], [(sa, sr), (sa - delta, sr)],
                [(sa, sr), (sa, sr + stackStep)],
            ]
            let others = spots.indices.filter { $0 != k }.map { point(spots[$0].angle, spots[$0].radius) }
            let childSpots = options.first { option in
                option.allSatisfy { c in
                    let q = point(c.0, c.1)
                    return fits(c.0, c.1) && others.allSatisfy { hypot($0.x - q.x, $0.y - q.y) > stackStep - 1 }
                }
            } ?? options[3]
            for (j, child) in children.enumerated() {
                var c = Placed(action: child, ring: 99, angle: childSpots[j].0, radius: childSpots[j].1,
                               order: order + k + j, size: cs)
                c.parent = action.id
                c.from = p.offset
                out.append(c)
            }
        }
        return out
    }

    /// The largest run of angles (radians, may exceed 2π) at which a point on the circle is inside
    /// `safe`, or nil when the whole circle is.
    static func visibleSpan(center c: CGPoint, radius r: CGFloat, in safe: CGRect) -> ClosedRange<Double>? {
        let samples = 720
        let ok: [Bool] = (0..<samples).map { k in
            let a = 2 * Double.pi * Double(k) / Double(samples)
            return safe.contains(CGPoint(x: c.x + r * CGFloat(cos(a)), y: c.y + r * CGFloat(sin(a))))
        }
        if ok.allSatisfy({ $0 }) { return nil }
        guard ok.contains(true) else { return 0...0 }
        // Longest circular run of `true`, starting just after a `false`.
        let startFalse = ok.firstIndex(of: false)!
        var best = (start: 0, length: 0), runStart = -1, runLength = 0
        for j in 1...samples {
            let k = (startFalse + j) % samples
            if ok[k] {
                if runLength == 0 { runStart = startFalse + j }
                runLength += 1
                if runLength > best.length { best = (runStart, runLength) }
            } else { runLength = 0 }
        }
        let unit = 2 * Double.pi / Double(samples)
        return Double(best.start) * unit ... Double(best.start + best.length - 1) * unit
    }

    // MARK: Choreography

    func open() {
        for i in ringRadii.indices {
            withAnimation(.spring(response: 0.46, dampingFraction: 0.74).delay(Double(i) * 0.06)) {
                ringReveal[i] = 1
            }
        }
        for p in placed where p.parent == nil {
            withAnimation(.spring(response: 0.52, dampingFraction: 0.66).delay(0.04 + Double(p.order) * 0.018)) {
                reveal[p.id] = 1
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.interactive = true }
    }

    func hover(_ id: String, _ inside: Bool) {
        guard !closing else { return }
        if inside {
            guard hovered != id else { return }
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.62)) { hovered = id }
        } else if hovered == id {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.75)) { hovered = nil }
        }
    }

    @Published var expanded: String?

    /// Whether a bubble is currently showing (hidden children / an opened "•••" are not).
    func isVisible(_ p: Placed) -> Bool {
        if let parent = p.parent { return expanded == parent }
        return expanded != p.id
    }

    /// "•••" melts into its two choices.
    func expand(_ id: String) {
        guard expanded == nil else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        withAnimation(.spring(response: 0.42, dampingFraction: 0.68)) {
            expanded = id
            hovered = nil
            reveal[id] = 0
        }
        for (k, child) in placed.filter({ $0.parent == id }).enumerated() {
            withAnimation(.spring(response: 0.48, dampingFraction: 0.66).delay(0.03 + Double(k) * 0.04)) {
                reveal[child.id] = 1
            }
        }
    }

    /// Children slide out of their parent; an opened "•••" shrinks where it is.
    func origin(of p: Placed) -> CGPoint? {
        p.from ?? (expanded == p.id ? p.offset : nil)
    }

    func clearHover() {
        guard hovered != nil, selected == nil else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.75)) { hovered = nil }
    }

    /// Whether `p` (overlay coordinates) is on or just around a bubble's resting spot.
    func isNearBubble(_ p: CGPoint, center: CGPoint) -> Bool {
        placed.contains { b in
            guard isVisible(b) else { return false }
            let c = CGPoint(x: center.x + CGFloat(cos(b.angle)) * b.radius, y: center.y + CGFloat(sin(b.angle)) * b.radius)
            return hypot(p.x - c.x, p.y - c.y) <= b.size * 0.56 + 16
        }
    }

    func moveHover(_ delta: Int) {
        let shown = placed.filter(isVisible)
        guard !closing, !shown.isEmpty else { return }
        let idx = shown.firstIndex { $0.id == hovered } ?? (delta > 0 ? -1 : 0)
        let next = (idx + delta + shown.count) % shown.count
        hover(shown[next].id, true)
    }

    func chooseHovered() {
        if let h = hovered, let p = placed.first(where: { $0.id == h && isVisible($0) }) { choose(p.action) }
    }

    func choose(_ action: HaloAction) {
        guard interactive, !closing else { return }
        if action.kind == .videoMore { expand(action.id); return }
        closing = true
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        withAnimation(.spring(response: 0.26, dampingFraction: 0.55)) {
            selected = action.id
            hovered = action.id
        }
        onChoose?(action)
    }

    /// Blur, then dissolve inward around the file.
    func playConvertExit(_ done: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(.easeIn(duration: 0.2)) { self.blur = 10 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            withAnimation(.easeInOut(duration: 0.42)) {
                self.blur = 30
                self.opacity = 0
                self.scale = 0.78
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.72) { done() }
    }

    /// Bubbles flow back into the centre and the ring folds away.
    func playCancelExit(_ done: @escaping () -> Void) {
        closing = true
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            for p in placed { reveal[p.id] = 0 }
            for i in ringReveal.indices { ringReveal[i] = 0 }
            hovered = nil
        }
        withAnimation(.easeOut(duration: 0.3)) { opacity = 0; blur = 6 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { done() }
    }

    func cancel() {
        guard !closing else { return }
        onCancel?()
    }
}

// MARK: - Shapes & placement

struct RingShape: Shape {
    var thickness: CGFloat
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let inner = max(0, outer - thickness)
        var p = Path()
        p.addArc(center: c, radius: outer, startAngle: .zero, endAngle: .degrees(360), clockwise: false)
        p.closeSubpath()
        p.move(to: CGPoint(x: c.x + inner, y: c.y))
        p.addArc(center: c, radius: inner, startAngle: .zero, endAngle: .degrees(-360), clockwise: true)
        p.closeSubpath()
        return p
    }
}

/// A thick arc with rounded ends: the ring track when the halo is clipped by a screen edge.
struct ArcShape: Shape {
    var start: Double
    var end: Double
    var thickness: CGFloat
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2 - thickness / 2
        var line = Path()
        let steps = max(8, Int((end - start) / (Double.pi / 90)))
        for k in 0...steps {
            let a = start + (end - start) * Double(k) / Double(steps)
            let p = CGPoint(x: c.x + r * CGFloat(cos(a)), y: c.y + r * CGFloat(sin(a)))
            k == 0 ? line.move(to: p) : line.addLine(to: p)
        }
        return line.strokedPath(StrokeStyle(lineWidth: thickness, lineCap: .round, lineJoin: .round))
    }
}

/// Places a view on a circle; while `progress` grows it spirals out from the centre.
struct PolarPlacement: ViewModifier, Animatable {
    var angle: Double
    var radius: CGFloat
    var progress: CGFloat
    /// When set, the view slides from this offset instead of spiralling out of the centre.
    var from: CGPoint? = nil

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, radius) }
        set { progress = newValue.first; radius = newValue.second }
    }

    func body(content: Content) -> some View {
        if let from {
            let tx = CGFloat(cos(angle)) * radius, ty = CGFloat(sin(angle)) * radius
            return content.offset(x: from.x + (tx - from.x) * progress, y: from.y + (ty - from.y) * progress)
        }
        let a = angle - Double(1 - progress) * 0.85
        let r = radius * progress
        return content.offset(x: CGFloat(cos(a)) * r, y: CGFloat(sin(a)) * r)
    }
}

// MARK: - Bubble metrics

extension RadialModel {
    func revealOf(_ p: Placed) -> CGFloat { reveal[p.id] ?? 0 }
    func isHovered(_ p: Placed) -> Bool { hovered == p.id }
    func isSelected(_ p: Placed) -> Bool { selected == p.id }
    func isDimmed(_ p: Placed) -> Bool { selected != nil && selected != p.id }

    /// Glass grows by changing its size (not a scale transform) so it morphs cleanly.
    func diameter(of p: Placed) -> CGFloat {
        // Tool bubbles shrink all the way (glass ignores opacity, so a hidden one must have no size).
        let base = p.ring == 99 ? p.size * revealOf(p) : p.size * (0.25 + 0.75 * revealOf(p))
        if isSelected(p) { return base * 1.3 }
        if isDimmed(p) { return base * 0.88 }
        return base * (isHovered(p) ? 1.17 : 1)
    }

    /// Hovered/selected bubbles drift outward along their spoke.
    func liftOffset(of p: Placed) -> CGSize {
        let l: CGFloat = isHovered(p) || isSelected(p) ? 7 : 0
        return CGSize(width: CGFloat(cos(p.angle)) * l, height: CGFloat(sin(p.angle)) * l)
    }

    func opacityOf(_ p: Placed) -> Double { isDimmed(p) ? 0.45 : Double(min(1, revealOf(p) * 2)) }
}

// MARK: - Views

struct RadialMenuView: View {
    @ObservedObject var model: RadialModel
    let center: CGPoint
    @Namespace private var glassSpace
    @Namespace private var clearSpace

    var body: some View {
        ZStack {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { model.cancel() }

            halo
                .position(center)
        }
        .ignoresSafeArea()
    }

    private var side: CGFloat { model.extent * 2 }

    private var halo: some View {
        ZStack {
            // Glass layer: rings + bubbles, morphing together. Two passes (clear + frosted)
            // blended by the transparency setting; at full strength only the frosted one draws.
            if model.mix.clearOpacity > 0 {
                glassLayer(.clear, space: clearSpace).opacity(model.mix.clearOpacity)
            }
            if model.mix.regularOpacity > 0 {
                glassLayer(.regular, space: glassSpace).opacity(model.mix.regularOpacity)
            }

            // Label layer: text/icons centred on each bubble, plus the hit targets.
            ForEach(model.placed) { p in
                BubbleLabel(model: model, placed: p)
            }

        }
        .frame(width: side, height: side)
        .scaleEffect(model.scale)
        .blur(radius: model.blur)
        .opacity(model.opacity)
    }
}

extension RadialMenuView {
    func glassLayer(_ style: Glass, space: Namespace.ID) -> some View {
        GlassEffectContainer(spacing: model.glassSpacing) {
            ZStack {
                ForEach(Array(model.arcs.enumerated()), id: \.offset) { i, arc in
                    let p = model.ringReveal[i]
                    let r = arc.radius
                    Color.clear
                        .frame(width: r * 2 + model.ringThickness, height: r * 2 + model.ringThickness)
                        .glassEffect(style, in: arc.isFull
                                     ? AnyShape(RingShape(thickness: model.ringThickness))
                                     : AnyShape(ArcShape(start: arc.start, end: arc.end, thickness: model.ringThickness)))
                        .glassEffectID("ring\(i)", in: space)
                        .scaleEffect(0.2 + 0.8 * p)
                        .opacity(Double(min(1, p * 1.8)))
                }
                ForEach(model.placed) { p in
                    GlassBubble(model: model, placed: p, glassSpace: space, style: style)
                }
            }
            .frame(width: model.extent * 2, height: model.extent * 2)
            .allowsHitTesting(false)
        }
    }
}

struct GlassBubble: View {
    @ObservedObject var model: RadialModel
    let placed: RadialModel.Placed
    let glassSpace: Namespace.ID
    let style: Glass

    var body: some View {
        let d = model.diameter(of: placed)
        Color.clear
            .frame(width: d, height: d)
            .glassEffect(style, in: Circle())
            .glassEffectID(placed.id, in: glassSpace)
            .opacity(model.opacityOf(placed))
            .offset(model.liftOffset(of: placed))
            .modifier(PolarPlacement(angle: placed.angle, radius: placed.radius, progress: model.revealOf(placed), from: model.origin(of: placed)))
    }
}

struct BubbleLabel: View {
    @ObservedObject var model: RadialModel
    let placed: RadialModel.Placed
    /// How far the label leans toward the pointer.
    @State private var pull: CGSize = .zero

    private var action: HaloAction { placed.action }
    private static let maxPull: CGFloat = 7

    var body: some View {
        let size = placed.size
        let hit = size * 1.12
        ZStack {
            content
                .scaleEffect((0.4 + 0.6 * model.revealOf(placed)) * (model.isHovered(placed) ? 1.08 : 1))
                .offset(x: model.liftOffset(of: placed).width + pull.width,
                        y: model.liftOffset(of: placed).height + pull.height)
                .opacity(model.opacityOf(placed))
                .allowsHitTesting(false)

            // Stable hit target at the resting position, so growth/lift never makes hover flicker.
            Circle()
                .fill(Color.black.opacity(0.001))
                .frame(width: hit, height: hit)
                .contentShape(Circle())
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let p):
                        model.hover(action.id, true)
                        var dx = (p.x - hit / 2) * 0.3, dy = (p.y - hit / 2) * 0.3
                        let len = hypot(dx, dy)
                        if len > Self.maxPull { dx *= Self.maxPull / len; dy *= Self.maxPull / len }
                        withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.72)) {
                            pull = CGSize(width: dx, height: dy)
                        }
                    case .ended:
                        model.hover(action.id, false)
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.62)) { pull = .zero }
                    }
                }
                .onTapGesture { model.choose(action) }
                .allowsHitTesting(model.isVisible(placed))
        }
        .onChange(of: model.hovered) { _, h in
            // Hover can end without an exit event (e.g. the overlay starts passing the mouse through).
            if h != action.id, pull != .zero {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.62)) { pull = .zero }
            }
        }
        .modifier(PolarPlacement(angle: placed.angle, radius: placed.radius, progress: model.revealOf(placed), from: model.origin(of: placed)))
    }

    @ViewBuilder private var content: some View {
        Group {
            if let symbol = action.symbol, action.title.isEmpty {
                HaloIcon(name: symbol, size: placed.size > 55 ? 22 : placed.size < 46 ? 16 : 18)
            } else if let symbol = action.symbol {
                VStack(spacing: 4) {
                    Image(systemName: symbol)
                        .font(.system(size: 19, weight: .semibold))
                    Text(action.title)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                }
            } else {
                Text(action.title)
                    .font(.system(size: action.title.count > 3 ? 11.5 : 13, weight: .bold, design: .rounded))
                    .tracking(0.3)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
        }
        .haloInk()
        .frame(width: placed.size, height: placed.size)
    }
}
