import AppKit
import SwiftUI
import AVFoundation

/// Audio "crop": trim the ends, click to split, delete any clip (so a middle part can go).
/// Also used to cut a video's timeline by its sound.
@MainActor
final class AudioEditModel: ObservableObject {
    struct Clip: Equatable {
        var start: Double
        var end: Double
        var deleted = false
    }

    let url: URL
    let isVideo: Bool
    @Published var ready = false
    @Published var message: String?
    @Published var status: SaveStatusView.Phase?

    @Published var duration: Double = 0
    @Published var peaks: [Float] = [] { didSet { peakScale = max(0.05, peaks.max() ?? 1) } }
    /// Loudest peak, so quiet recordings still fill the view.
    private(set) var peakScale: Float = 1
    var peaksPerSecond: Double = 100
    @Published var clips: [Clip] = []
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double = 0

    /// Visible window of the timeline (seconds).
    @Published var viewStart: Double = 0
    @Published var viewLength: Double = 1
    @Published var playhead: Double = 0
    @Published var playing = false
    @Published var hoverClip: Int?

    @Published private(set) var player: AVPlayer?
    /// Video only: picture crop (normalised, top-left origin) and the picture's display size.
    @Published var crop = CropModel.full
    @Published var videoSize: CGSize?
    @Published var cropDragging = false
    private var timeObserver: Any?
    private var history: [(clips: [Clip], start: Double, end: Double, crop: CGRect)] = []
    var close: (() -> Void)?

    init(url: URL) {
        self.url = url
        isVideo = FileCategory.of(url) == .video
    }

    var isBusy: Bool { if case .working = status { return true } else { return false } }
    var zoom: Double { duration > 0 ? duration / viewLength : 1 }

    /// What will be kept, in order, with touching pieces merged.
    var keepRanges: [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        for c in clips where !c.deleted {
            let s = max(c.start, trimStart), e = min(c.end, trimEnd)
            guard e - s > 0.01 else { continue }
            if let last = out.last, abs(last.upperBound - s) < 0.0005 {
                out[out.count - 1] = last.lowerBound...e
            } else {
                out.append(s...e)
            }
        }
        return out
    }

    var keptDuration: Double { keepRanges.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
    var isCropped: Bool { isVideo && crop != CropModel.full }
    var hasChanges: Bool { trimStart > 0.005 || trimEnd < duration - 0.005 || clips.contains { $0.deleted } || isCropped }

    /// Size of the cropped picture, for the readout.
    var cropLabel: String? {
        guard let v = videoSize else { return nil }
        let px = MediaEditor.pixelRect(crop, width: Int(v.width), height: Int(v.height), even: true)
        return "\(Int(px.width)) × \(Int(px.height))"
    }

    // MARK: Loading

    func load() {
        Task { [url, isVideo] in
            let info = await Task.detached { FFmpeg.probe(url) }.value
            guard let d = info.duration, d > 0 else { self.message = "Couldn't read this file."; return }
            let pps = min(200, max(10, 1_000_000 / d))
            self.duration = d
            self.peaksPerSecond = pps.rounded()
            self.clips = [Clip(start: 0, end: d)]
            self.trimEnd = d
            self.viewLength = d
            async let peaks: [Float] = info.audioCodec == nil ? [] : ((try? await MediaEditor.peaks(url, perSecond: Int(pps.rounded()))) ?? [])
            async let playable = try? await MediaEditor.playableURL(for: url, isVideo: isVideo)
            async let size: CGSize? = isVideo ? await MediaEditor.displaySize(of: url) : nil
            self.videoSize = await size
            self.peaks = await peaks
            if let p = await playable { self.setUpPlayer(p) }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { self.ready = true }
        }
    }

    private var previewURL: URL?

    private func setUpPlayer(_ u: URL) {
        previewURL = u
        let player = AVPlayer(url: u)
        player.actionAtItemEnd = .pause
        self.player = player
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
    }

    /// Follows the playhead, skipping deleted clips and stopping at the end of what's kept.
    private func tick(_ t: Double) {
        guard let player, player.rate > 0 else {
            if playing { playing = false }
            return
        }
        let keep = keepRanges
        if let r = keep.first(where: { t < $0.upperBound - 0.01 }) {
            if t < r.lowerBound - 0.02 { seekPlayer(r.lowerBound) }
            playhead = max(t, r.lowerBound)
        } else {
            player.pause()
            playing = false
            playhead = keep.last?.upperBound ?? trimEnd
        }
        // Keep the playhead in view.
        if playhead > viewStart + viewLength * 0.95 || playhead < viewStart {
            setView(start: playhead - viewLength * 0.1)
        }
    }

    // MARK: Transport

    func togglePlay() {
        guard let player else { NSSound.beep(); return }
        if player.rate > 0 {
            player.pause()
            playing = false
            return
        }
        let keep = keepRanges
        guard let first = keep.first else { NSSound.beep(); return }
        var start = playhead
        if !keep.contains(where: { $0.contains(start) && start < $0.upperBound - 0.05 }) {
            start = keep.first(where: { $0.lowerBound >= start })?.lowerBound ?? first.lowerBound
        }
        seekPlayer(start)
        playhead = start
        player.play()
        playing = true
    }

    func seek(_ t: Double) {
        playhead = min(max(0, t), duration)
        seekPlayer(playhead)
    }

    private func seekPlayer(_ t: Double) {
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.replaceCurrentItem(with: nil)
        MediaEditor.discardPreview(previewURL)
        previewURL = nil
    }

    // MARK: View window

    var minViewLength: Double { max(0.25, 520 / 3 / peaksPerSecond) }

    func setView(start: Double, length: Double? = nil) {
        let len = min(duration, max(minViewLength, length ?? viewLength))
        viewLength = len
        viewStart = min(max(0, start), max(0, duration - len))
    }

    /// Zoom by `factor` (> 1 zooms in) keeping time `anchor` under the pointer.
    func zoom(by factor: Double, around anchor: Double) {
        let newLen = min(duration, max(minViewLength, viewLength / factor))
        let frac = viewLength > 0 ? (anchor - viewStart) / viewLength : 0.5
        setView(start: anchor - frac * newLen, length: newLen)
    }

    // MARK: Edits (⌘Z undoes)

    func remember() {
        history.append((clips, trimStart, trimEnd, crop))
        if history.count > 80 { history.removeFirst() }
    }

    func undo() {
        switch status {   // saving or saved: too late to edit
        case .working, .done: return
        default: break
        }
        // A click on a handle that moved nothing isn't a step.
        while let h = history.last, h.clips == clips, h.start == trimStart, h.end == trimEnd, h.crop == crop { history.removeLast() }
        guard let last = history.popLast() else { NSSound.beep(); return }
        withAnimation(.easeOut(duration: 0.2)) {
            clips = last.clips
            trimStart = last.start
            trimEnd = last.end
            crop = last.crop
        }
    }

    func reset() {
        remember()
        clips = [Clip(start: 0, end: duration)]
        trimStart = 0
        trimEnd = duration
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { crop = CropModel.full }
    }

    func clipIndex(at t: Double) -> Int? {
        clips.firstIndex { t >= $0.start && t < $0.end } ?? (t >= duration ? clips.indices.last : nil)
    }

    /// Splits the clip under `t` in two.
    func split(at t: Double, minGap: Double) {
        guard t > trimStart + minGap, t < trimEnd - minGap, let i = clipIndex(at: t) else { return }
        let c = clips[i]
        guard t - c.start > minGap, c.end - t > minGap else { return }
        remember()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        clips[i].end = t
        clips.insert(Clip(start: t, end: c.end, deleted: c.deleted), at: i + 1)
    }

    func toggleDelete(_ i: Int) {
        guard clips.indices.contains(i) else { return }
        if !clips[i].deleted, clips.filter({ !$0.deleted }).count == 1 { NSSound.beep(); return }
        remember()
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        clips[i].deleted.toggle()
    }

    func setTrim(start: Double? = nil, end: Double? = nil) {
        let gap = max(0.1, viewLength / 200)
        if let start { trimStart = min(max(0, start), trimEnd - gap) }
        if let end { trimEnd = max(min(duration, end), trimStart + gap) }
    }

    // MARK: Save

    func save() {
        guard !isBusy else { return }
        guard hasChanges else { close?(); return }
        let keep = keepRanges
        guard !keep.isEmpty else { NSSound.beep(); return }
        stop()
        let url = self.url
        let position = FinderBridge.iconPosition(of: url)
        var cropPixels: CGRect?
        if isCropped, let v = videoSize {
            cropPixels = MediaEditor.pixelRect(crop, width: Int(v.width), height: Int(v.height), even: true)
        }
        let pixels = cropPixels
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { status = .working(nil) }
        Task.detached(priority: .userInitiated) {
            do {
                let out = try await MediaEditor.produceAndReplace(url) { out in
                    try await MediaEditor.cut(url, keep: keep, crop: pixels, out: out) { p in
                        Task { @MainActor in self.status = .working(p) }
                    }
                }
                await MainActor.run {
                    if let position { FinderBridge.setIconPosition(of: out, to: position) }
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.62)) { self.status = .done("Saved") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self.close?() }
                }
            } catch {
                Log.write("cut failed: \(error.localizedDescription)")
                await MainActor.run {
                    NSSound.beep()
                    withAnimation { self.status = .failed(error.localizedDescription) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { self.status = nil } }
                }
            }
        }
    }
}

// MARK: - Window

@MainActor
enum AudioEditor {
    @discardableResult
    static func show(for url: URL, anchor: NSPoint) -> AudioEditModel {
        let model = AudioEditModel(url: url)
        let size = model.isVideo ? NSSize(width: 680, height: 760) : NSSize(width: 600, height: 420)
        let window = HaloWindow(size: size, anchor: anchor) { fx in
            AudioEditorView(model: model, fx: fx)
        }
        model.close = { [weak window] in window?.close() }
        window.isBusy = { model.isBusy }
        window.onUndo = { model.undo() }
        window.onClose = { model.stop() }
        window.onKey = { e in
            let cmd = e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            switch e.keyCode {
            case 49: model.togglePlay(); return true                   // Space
            case 36, 76: model.save(); return true                     // Return
            case 51, 117:                                              // Delete: the clip under the pointer
                if let i = model.hoverClip { model.toggleDelete(i) } else { NSSound.beep() }
                return true
            case 24 where cmd, 69: model.zoom(by: 1.6, around: model.playhead); return true   // ⌘= / +
            case 27 where cmd, 78: model.zoom(by: 1 / 1.6, around: model.playhead); return true
            default: return false
            }
        }
        window.show()
        model.load()
        return model
    }
}

struct AudioEditorView: View {
    @ObservedObject var model: AudioEditModel
    @ObservedObject var fx: CardFX

    var body: some View {
        HaloCard(fx: fx, width: model.isVideo ? 620 : 540) {
            VStack(spacing: 12) {
                header
                if model.isVideo { videoStage }
                ZStack {
                    VStack(spacing: 8) {
                        WaveformRepresentable(model: model)
                            .frame(height: 132)
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)
                            OverviewRepresentable(model: model)
                                .frame(height: 24)
                            Text(String(format: model.zoom < 10 ? "%.1f×" : "%.0f×", model.zoom))
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                                .contentTransition(.numericText())
                        }
                    }
                    .opacity(model.ready ? 1 : 0)
                    if !model.ready {
                        if let m = model.message {
                            Text(m).font(.system(size: 12.5, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                        } else {
                            VStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Reading audio…").font(.system(size: 11, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let s = model.status { SaveStatusView(state: s).transition(.blurReplace) }
                }
                .frame(height: 170)

                transport
                footer
            }
        }
    }

    static let videoBox = CGSize(width: 580, height: 326)

    /// The picture, with a crop frame you can drag.
    @ViewBuilder private var videoStage: some View {
        ZStack {
            if let player = model.player, let v = model.videoSize, model.ready {
                let fit = fitted(v, in: Self.videoBox)
                ZStack {
                    PlayerLayerView(player: player)
                        .frame(width: fit.width, height: fit.height)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    CropOverlay(rect: $model.crop, size: fit, dragging: $model.cropDragging, onBegin: { model.remember() })
                        .frame(width: fit.width, height: fit.height)
                }
                .transition(.opacity)
            } else if model.message == nil {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: Self.videoBox.width, height: Self.videoBox.height)
    }

    private func fitted(_ s: CGSize, in box: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return box }
        let k = min(box.width / s.width, box.height / s.height)
        return CGSize(width: (s.width * k).rounded(), height: (s.height * k).rounded())
    }

    private var header: some View {
        HStack(spacing: 10) {
            AudioCropIcon(size: 17)
                .frame(width: 30, height: 30)
                .haloGlass(in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(model.url.lastPathComponent)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1).truncationMode(.middle)
                Text(model.isVideo ? "Drag the picture's edges to crop · click to split · scroll to zoom"
                                   : "Click to split · scroll to zoom · hover a clip to delete it")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.ready, model.isCropped, let label = model.cropLabel {
                Text(label)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .haloGlass(in: Capsule())
                    .transition(.blurReplace)
            }
            if model.ready {
                HStack(spacing: 4) {
                    Text(Timecode.precise(model.duration))
                    if model.hasChanges {
                        Image(systemName: "arrow.right").font(.system(size: 9, weight: .bold))
                        Text(Timecode.precise(model.keptDuration))
                    }
                }
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .padding(.horizontal, 10).padding(.vertical, 5)
                .haloGlass(in: Capsule())
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: model.hasChanges)
            }
        }
    }

    private var transport: some View {
        HStack(spacing: 12) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 34, height: 34)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .haloGlass(in: Circle())
            .disabled(!model.ready)
            Text(Timecode.precise(model.playhead))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Spacer()
            let removed = model.clips.filter(\.deleted).count
            if removed > 0 {
                Text("\(removed) clip\(removed == 1 ? "" : "s") removed")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Reset") { model.reset() }
                .disabled(!model.hasChanges)
            Spacer()
            Button("Cancel") { model.stop(); model.close?() }
                .keyboardShortcut(.cancelAction)
            Button { model.save() } label: { Text("Save").fontWeight(.semibold) }
                .disabled(!model.hasChanges || model.isBusy || model.keepRanges.isEmpty)
        }
        .buttonStyle(.glass)
    }
}

// MARK: - Waveform

struct WaveformRepresentable: NSViewRepresentable {
    @ObservedObject var model: AudioEditModel
    func makeNSView(context: Context) -> WaveformView {
        let v = WaveformView()
        v.clipsToBounds = true
        v.model = model
        return v
    }
    func updateNSView(_ v: WaveformView, context: Context) {
        v.needsDisplay = true
        DispatchQueue.main.async { v.refreshHover() }   // an undo can change the clip under a still pointer
    }
}

struct OverviewRepresentable: NSViewRepresentable {
    @ObservedObject var model: AudioEditModel
    func makeNSView(context: Context) -> OverviewView {
        let v = OverviewView()
        v.clipsToBounds = true
        v.model = model
        return v
    }
    func updateNSView(_ v: OverviewView, context: Context) { v.needsDisplay = true }
}

/// Shared drawing of the loudness bars.
@MainActor
enum WaveDraw {
    static func peak(_ m: AudioEditModel, from t0: Double, to t1: Double) -> CGFloat {
        let p = m.peaks
        guard !p.isEmpty else { return 0 }
        let a = max(0, Int(t0 * m.peaksPerSecond)), b = min(p.count - 1, Int(t1 * m.peaksPerSecond))
        guard a <= b else { return CGFloat(p[min(a, p.count - 1)] / m.peakScale) }
        var v: Float = 0
        for i in a...b { v = max(v, p[i]) }
        return CGFloat(v / m.peakScale)
    }

    /// Whether time `t` survives the edit.
    static func kept(_ m: AudioEditModel, _ t: Double) -> Bool {
        guard t >= m.trimStart, t <= m.trimEnd, let i = m.clipIndex(at: t) else { return false }
        return !m.clips[i].deleted
    }

    static func ink(_ alpha: CGFloat) -> NSColor { NSColor.labelColor.withAlphaComponent(alpha) }
}

final class WaveformView: NSView {
    weak var model: AudioEditModel?
    private let ruler: CGFloat = 18
    private var tracking: NSTrackingArea?
    private var mouse: CGPoint?

    private enum Drag { case none, seek, trimStart, trimEnd, playhead, pending(CGPoint, Double), pan(Double, CGFloat) }
    private var drag: Drag = .none

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    // Geometry
    private var waveRect: CGRect { CGRect(x: 0, y: ruler, width: bounds.width, height: bounds.height - ruler) }
    private func x(_ t: Double) -> CGFloat {
        guard let m = model, m.viewLength > 0 else { return 0 }
        return CGFloat((t - m.viewStart) / m.viewLength) * bounds.width
    }
    private func t(_ x: CGFloat) -> Double {
        guard let m = model else { return 0 }
        return m.viewStart + Double(x / max(bounds.width, 1)) * m.viewLength
    }

    /// The trash / restore button over the hovered clip.
    private func buttonRect(for i: Int) -> CGRect? {
        guard let m = model, m.clips.indices.contains(i) else { return nil }
        let c = m.clips[i]
        let a = max(x(max(c.start, m.trimStart)), 0), b = min(x(min(c.end, m.trimEnd)), bounds.width)
        guard b - a >= 30 else { return nil }
        return CGRect(x: (a + b) / 2 - 12, y: waveRect.minY + 8, width: 24, height: 24)
    }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        guard let m = model, m.duration > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = waveRect
        let mid = w.midY
        let amp = w.height / 2 - 10

        // Clip backgrounds.
        for (i, c) in m.clips.enumerated() {
            let s = max(c.start, m.trimStart), e = min(c.end, m.trimEnd)
            guard e > s else { continue }
            let r = CGRect(x: x(s), y: w.minY, width: x(e) - x(s), height: w.height).insetBy(dx: 1, dy: 0)
            guard r.maxX > 0, r.minX < bounds.width else { continue }
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            if c.deleted {
                WaveDraw.ink(0.04).setFill(); path.fill()
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                WaveDraw.ink(0.12).setStroke()
                let hatch = NSBezierPath()
                var hx = r.minX - r.height
                while hx < r.maxX { hatch.move(to: CGPoint(x: hx, y: r.maxY)); hatch.line(to: CGPoint(x: hx + r.height, y: r.minY)); hx += 9 }
                hatch.lineWidth = 1.5
                hatch.stroke()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                WaveDraw.ink(m.hoverClip == i ? 0.13 : 0.07).setFill(); path.fill()
            }
        }

        // Bars.
        let step: CGFloat = 3
        var bx: CGFloat = 0
        while bx < bounds.width {
            let t0 = t(bx), t1 = t(bx + step)
            if t1 >= 0, t0 <= m.duration {
                let pk = m.peaks.isEmpty ? 0.02 : max(0.015, WaveDraw.peak(m, from: max(0, t0), to: min(m.duration, t1)))
                let h = max(1.5, pk * amp)
                WaveDraw.ink(WaveDraw.kept(m, (t0 + t1) / 2) ? 0.88 : 0.22).setFill()
                NSBezierPath(roundedRect: CGRect(x: bx, y: mid - h, width: 2, height: h * 2), xRadius: 1, yRadius: 1).fill()
            }
            bx += step
        }

        // Splits.
        for c in m.clips.dropFirst() where c.start > m.viewStart && c.start < m.viewStart + m.viewLength {
            let sx = x(c.start)
            WaveDraw.ink(0.9).setFill()
            NSBezierPath(rect: CGRect(x: sx - 0.75, y: w.minY + 2, width: 1.5, height: w.height - 4)).fill()
            NSBezierPath(ovalIn: CGRect(x: sx - 3.5, y: w.minY - 1, width: 7, height: 7)).fill()
        }

        // Trim bracket.
        let ts = x(m.trimStart), te = x(m.trimEnd)
        WaveDraw.ink(0.95).setFill()
        let hw: CGFloat = 9
        NSBezierPath(rect: CGRect(x: ts, y: w.minY, width: max(0, te - ts), height: 2)).fill()
        NSBezierPath(rect: CGRect(x: ts, y: w.maxY - 2, width: max(0, te - ts), height: 2)).fill()
        for (hx, left) in [(ts, true), (te, false)] {
            let r = CGRect(x: left ? hx - hw + 2 : hx - 2, y: w.minY, width: hw, height: w.height)
            WaveDraw.ink(0.95).setFill()
            NSBezierPath(roundedRect: r, xRadius: 3.5, yRadius: 3.5).fill()
            NSColor.windowBackgroundColor.withAlphaComponent(0.8).setFill()
            for k in -1...1 {
                NSBezierPath(roundedRect: CGRect(x: r.midX - 0.75, y: r.midY - 7 + CGFloat(k) * 5 + 5, width: 1.5, height: 4),
                             xRadius: 0.75, yRadius: 0.75).fill()
            }
        }

        // Ruler ticks + labels.
        let span = m.viewLength
        let candidates: [Double] = [0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
        let major = candidates.first { span / $0 <= 7 } ?? 3600
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
                                                    .foregroundColor: WaveDraw.ink(0.55)]
        var tick = (m.viewStart / major).rounded(.down) * major
        while tick <= m.viewStart + span {
            let tx = x(tick)
            WaveDraw.ink(0.35).setFill()
            NSBezierPath(rect: CGRect(x: tx, y: ruler - 6, width: 1, height: 5)).fill()
            let label = NSAttributedString(string: major < 1 ? String(format: "%.2fs", tick) : Timecode.short(tick), attributes: attrs)
            if tx + 3 + label.size().width < bounds.width { label.draw(at: CGPoint(x: tx + 3, y: 1)) }
            for k in 1..<4 {
                let mx = x(tick + major * Double(k) / 4)
                NSBezierPath(rect: CGRect(x: mx, y: ruler - 3, width: 1, height: 2)).fill()
            }
            tick += major
        }

        // Playhead.
        let px = x(m.playhead)
        if px >= -2, px <= bounds.width + 2 {
            WaveDraw.ink(1).setFill()
            NSBezierPath(rect: CGRect(x: px - 1, y: ruler - 2, width: 2, height: bounds.height - ruler + 2)).fill()
            let tri = NSBezierPath()
            tri.move(to: CGPoint(x: px - 5, y: ruler - 8)); tri.line(to: CGPoint(x: px + 5, y: ruler - 8)); tri.line(to: CGPoint(x: px, y: ruler - 1))
            tri.close(); tri.fill()
        }

        // Hover: split preview line + clip button.
        if let mpt = mouse, waveRect.contains(mpt), case .none = drag, buttonUnder(mpt) == nil, !nearTrim(mpt) {
            WaveDraw.ink(0.45).setFill()
            NSBezierPath(rect: CGRect(x: mpt.x - 0.5, y: w.minY + 4, width: 1, height: w.height - 8)).fill()
        }
        if let i = m.hoverClip, let r = buttonRect(for: i) {
            WaveDraw.ink(0.92).setFill()
            NSBezierPath(ovalIn: r).fill()
            let name = m.clips[i].deleted ? "arrow.uturn.backward" : "trash.fill"
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .bold)) {
                let tinted = NSImage(size: img.size, flipped: false) { rect in
                    img.draw(in: rect)
                    NSColor.windowBackgroundColor.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: CGRect(x: r.midX - img.size.width / 2, y: r.midY - img.size.height / 2,
                                       width: img.size.width, height: img.size.height))
            }
        }
        _ = ctx
    }

    // MARK: Hit testing

    private func buttonUnder(_ p: CGPoint) -> Int? {
        guard let i = model?.hoverClip, let r = buttonRect(for: i), r.insetBy(dx: -3, dy: -3).contains(p) else { return nil }
        return i
    }

    private func nearTrim(_ p: CGPoint) -> Bool {
        guard let m = model else { return false }
        return abs(p.x - x(m.trimStart)) < 9 || abs(p.x - x(m.trimEnd)) < 9
    }

    // MARK: Mouse

    override func mouseMoved(with e: NSEvent) { updateHover(convert(e.locationInWindow, from: nil)) }
    override func mouseExited(with e: NSEvent) {
        mouse = nil
        model?.hoverClip = nil
        needsDisplay = true
    }

    func refreshHover() {
        guard let m = model, let p = mouse else { return }
        let i = waveRect.contains(p) ? m.clipIndex(at: t(p.x)) : nil
        if m.hoverClip != i { m.hoverClip = i }
    }

    private func updateHover(_ p: CGPoint) {
        guard let m = model else { return }
        mouse = p
        let i = waveRect.contains(p) ? m.clipIndex(at: t(p.x)) : nil
        if m.hoverClip != i { m.hoverClip = i }
        needsDisplay = true
        cursor(for: p).set()
    }

    private func cursor(for p: CGPoint) -> NSCursor {
        if p.y < ruler { return .pointingHand }
        if buttonUnder(p) != nil { return .pointingHand }
        if nearTrim(p) { return .resizeLeftRight }
        return .crosshair
    }

    override func cursorUpdate(with e: NSEvent) { cursor(for: convert(e.locationInWindow, from: nil)).set() }

    override func mouseDown(with e: NSEvent) {
        guard let m = model, m.ready else { return }
        let p = convert(e.locationInWindow, from: nil)
        updateHover(p) // the click decides from where it lands, even without a prior mouse move
        if p.y < ruler { drag = .seek; m.seek(t(p.x)); return }
        if let i = buttonUnder(p) { m.toggleDelete(i); drag = .none; needsDisplay = true; return }
        if abs(p.x - x(m.trimStart)) < 9 { m.remember(); drag = .trimStart; return }
        if abs(p.x - x(m.trimEnd)) < 9 { m.remember(); drag = .trimEnd; return }
        if abs(p.x - x(m.playhead)) < 3 { drag = .playhead; return }
        drag = .pending(p, m.viewStart)
    }

    override func mouseDragged(with e: NSEvent) {
        guard let m = model else { return }
        let p = convert(e.locationInWindow, from: nil)
        mouse = p
        switch drag {
        case .seek, .playhead: m.seek(t(p.x))
        case .trimStart: m.setTrim(start: t(p.x))
        case .trimEnd: m.setTrim(end: t(p.x))
        case .pending(let start, let viewStart):
            if abs(p.x - start.x) > 3 {
                drag = .pan(viewStart, start.x)
                pan(to: p.x, from: viewStart, x0: start.x)
            }
        case .pan(let viewStart, let x0):
            pan(to: p.x, from: viewStart, x0: x0)
        case .none: break
        }
        needsDisplay = true
    }

    private func pan(to px: CGFloat, from viewStart: Double, x0: CGFloat) {
        guard let m = model else { return }
        NSCursor.closedHand.set()
        m.setView(start: viewStart - Double((px - x0) / bounds.width) * m.viewLength)
    }

    override func mouseUp(with e: NSEvent) {
        guard let m = model else { return }
        let p = convert(e.locationInWindow, from: nil)
        if case .pending = drag {
            // A click: split here.
            m.split(at: t(p.x), minGap: max(0.02, m.viewLength / Double(bounds.width) * 4))
        }
        drag = .none
        updateHover(p)
    }

    override func scrollWheel(with e: NSEvent) {
        guard let m = model, m.ready else { return }
        let p = convert(e.locationInWindow, from: nil)
        let dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        if e.hasPreciseScrollingDeltas, abs(dx) > abs(dy) {
            m.setView(start: m.viewStart - Double(dx / bounds.width) * m.viewLength)
        } else {
            // Forward / up zooms in, whatever the scroll direction setting.
            let forward = e.isDirectionInvertedFromDevice ? -dy : dy
            let k = e.hasPreciseScrollingDeltas ? 0.012 : 0.12
            m.zoom(by: exp(Double(forward) * k), around: t(p.x))
        }
        needsDisplay = true
    }

    override func magnify(with e: NSEvent) {
        guard let m = model else { return }
        m.zoom(by: 1 + Double(e.magnification), around: t(convert(e.locationInWindow, from: nil).x))
    }
}

/// The whole file in miniature, with the visible window outlined (drag it to move around).
final class OverviewView: NSView {
    weak var model: AudioEditModel?
    private var grab: (Double, CGFloat)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func x(_ t: Double) -> CGFloat {
        guard let m = model, m.duration > 0 else { return 0 }
        return CGFloat(t / m.duration) * bounds.width
    }

    override func draw(_ dirty: NSRect) {
        guard let m = model, m.duration > 0 else { return }
        let r = bounds.insetBy(dx: 0, dy: 1)
        WaveDraw.ink(0.07).setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        let step: CGFloat = 2
        var bx: CGFloat = 2
        while bx < bounds.width - 2 {
            let t0 = Double(bx / bounds.width) * m.duration, t1 = Double((bx + step) / bounds.width) * m.duration
            let pk = m.peaks.isEmpty ? 0.05 : max(0.04, WaveDraw.peak(m, from: t0, to: t1))
            let h = max(1, pk * (r.height / 2 - 3))
            WaveDraw.ink(WaveDraw.kept(m, (t0 + t1) / 2) ? 0.6 : 0.16).setFill()
            NSBezierPath(rect: CGRect(x: bx, y: r.midY - h, width: 1, height: h * 2)).fill()
            bx += step
        }
        // Visible window.
        let vx = x(m.viewStart), vw = max(6, x(m.viewStart + m.viewLength) - vx)
        let view = NSBezierPath(roundedRect: CGRect(x: vx, y: r.minY, width: vw, height: r.height), xRadius: 5, yRadius: 5)
        WaveDraw.ink(m.zoom > 1.01 ? 0.14 : 0.0).setFill(); view.fill()
        WaveDraw.ink(m.zoom > 1.01 ? 0.85 : 0.25).setStroke(); view.lineWidth = 1.5; view.stroke()
        // Playhead.
        WaveDraw.ink(0.9).setFill()
        NSBezierPath(rect: CGRect(x: x(m.playhead) - 0.5, y: r.minY, width: 1, height: r.height)).fill()
    }

    override func mouseDown(with e: NSEvent) {
        guard let m = model, m.duration > 0 else { return }
        let p = convert(e.locationInWindow, from: nil)
        let vx = x(m.viewStart), vw = x(m.viewStart + m.viewLength) - vx
        if p.x < vx || p.x > vx + vw {
            m.setView(start: Double(p.x / bounds.width) * m.duration - m.viewLength / 2)
        }
        grab = (m.viewStart, p.x)
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        guard let m = model, let g = grab else { return }
        let p = convert(e.locationInWindow, from: nil)
        m.setView(start: g.0 + Double((p.x - g.1) / bounds.width) * m.duration)
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) { grab = nil }

    override func scrollWheel(with e: NSEvent) {
        guard let m = model else { return }
        let forward = e.isDirectionInvertedFromDevice ? -e.scrollingDeltaY : e.scrollingDeltaY
        m.zoom(by: exp(Double(forward) * (e.hasPreciseScrollingDeltas ? 0.012 : 0.12)), around: m.viewStart + m.viewLength / 2)
    }
}
