import AppKit
import SwiftUI
import AVFoundation
import AVKit
import PDFKit

/// Crop window for images, PDFs (per-page crop, keep / delete pages) and video pictures.
@MainActor
final class CropModel: ObservableObject {
    enum Source { case image, pdf, video }

    struct Page: Identifiable, Equatable {
        let index: Int          // page index in the original PDF
        var crop: CGRect
        let size: CGSize        // displayed size in points (rotation applied)
        var id: Int { index }
    }

    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    let url: URL
    let source: Source
    @Published var ready = false
    @Published var message: String?
    @Published var preview: NSImage?
    @Published var contentSize: CGSize = CGSize(width: 4, height: 3)   // aspect of what's shown
    @Published var imageCrop = CropModel.full
    @Published var pages: [Page] = []
    @Published var current = 0
    @Published var status: SaveStatusView.Phase?
    @Published var dragging = false

    // Video
    @Published var player: AVPlayer?
    @Published var playing = false
    @Published var time: Double = 0
    @Published var duration: Double = 0
    private var timeObserver: Any?
    private var previewURL: URL?

    let pdf: PDFDocument?
    private let thumbs = NSCache<NSNumber, NSImage>()
    private var history: [(pages: [Page], crop: CGRect, current: Int)] = []
    var close: (() -> Void)?

    init(url: URL) {
        self.url = url
        switch MediaEditor.cropKind(of: url) {
        case .pdf?: source = .pdf
        case .video?: source = .video
        default: source = .image
        }
        pdf = source == .pdf ? PDFDocument(url: url) : nil
    }

    var isBusy: Bool { if case .working = status { return true } else { return false } }

    var crop: CGRect {
        get { source == .pdf ? (pages.indices.contains(current) ? pages[current].crop : Self.full) : imageCrop }
        set {
            if source == .pdf { if pages.indices.contains(current) { pages[current].crop = newValue } }
            else { imageCrop = newValue }
        }
    }

    var hasChanges: Bool {
        if source == .pdf {
            return pages.count != (pdf?.pageCount ?? 0) || pages.contains { $0.crop != Self.full }
        }
        return imageCrop != Self.full
    }

    /// Pixel (or point) size of the current crop, for the readout.
    var cropLabel: String {
        let base = source == .pdf ? (pages.indices.contains(current) ? pages[current].size : .zero) : contentSize
        let w = Int((base.width * crop.width).rounded()), h = Int((base.height * crop.height).rounded())
        return "\(w) × \(h)" + (source == .pdf ? " pt" : "")
    }

    // MARK: Loading

    func load() {
        switch source {
        case .image:
            Task.detached(priority: .userInitiated) { [url] in
                let loaded = try? ImageConverter.load(url)
                let image = loaded.map { NSImage(cgImage: $0.image, size: NSSize(width: $0.image.width, height: $0.image.height)) }
                await MainActor.run {
                    guard let image, let cg = loaded?.image else { self.message = "This image couldn't be opened."; return }
                    self.preview = image
                    self.contentSize = CGSize(width: cg.width, height: cg.height)
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { self.ready = true }
                }
            }
        case .pdf:
            guard let pdf, !pdf.isLocked else { message = "This PDF is locked or couldn't be opened."; return }
            pages = (0..<pdf.pageCount).compactMap { i in
                guard let p = pdf.page(at: i) else { return nil }
                let b = p.bounds(for: .cropBox)
                let rotated = p.rotation % 180 != 0
                return Page(index: i, crop: Self.full,
                            size: rotated ? CGSize(width: b.height, height: b.width) : b.size)
            }
            showPage(0)
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { ready = true }
        case .video:
            Task { [url] in
                do {
                    async let size = MediaEditor.displaySize(of: url)
                    let playable = try await MediaEditor.playableURL(for: url, isVideo: true)
                    let s = await size ?? CGSize(width: 16, height: 9)
                    let asset = AVURLAsset(url: playable)
                    let d = (try? await asset.load(.duration).seconds) ?? 0
                    self.previewURL = playable
                    let player = AVPlayer(url: playable)
                    player.actionAtItemEnd = .pause
                    self.contentSize = s
                    self.duration = d.isFinite ? d : 0
                    self.player = player
                    self.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.time = t.seconds
                            self.playing = player.rate > 0
                        }
                    }
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { self.ready = true }
                } catch {
                    self.message = "This video couldn't be previewed: \(error.localizedDescription)"
                }
            }
        }
    }

    func showPage(_ i: Int) {
        guard let pdf, pages.indices.contains(i), let page = pdf.page(at: pages[i].index) else { return }
        current = i
        let size = pages[i].size
        let scale = min(1100 / size.width, 700 / size.height, 4)
        preview = page.thumbnail(of: CGSize(width: size.width * scale, height: size.height * scale), for: .cropBox)
        contentSize = size
    }

    func thumbnail(_ page: Page) -> NSImage? {
        if let t = thumbs.object(forKey: NSNumber(value: page.index)) { return t }
        guard let p = pdf?.page(at: page.index) else { return nil }
        let s = page.size
        let scale = min(120 / s.width, 150 / s.height)
        let t = p.thumbnail(of: CGSize(width: s.width * scale, height: s.height * scale), for: .cropBox)
        thumbs.setObject(t, forKey: NSNumber(value: page.index))
        return t
    }

    // MARK: Editing (all undoable with ⌘Z)

    func remember() {
        history.append((pages, imageCrop, current))
        if history.count > 60 { history.removeFirst() }
    }

    func undo() {
        switch status {   // saving or saved: too late to edit
        case .working, .done: return
        default: break
        }
        // A click on an edge that moved nothing isn't a step.
        while let h = history.last, h.pages == pages, h.crop == imageCrop { history.removeLast() }
        guard let last = history.popLast() else { NSSound.beep(); return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            pages = last.pages
            imageCrop = last.crop
        }
        if source == .pdf { showPage(min(last.current, pages.count - 1)) }
    }

    func reset() {
        remember()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { crop = Self.full }
    }

    func applyToAllPages() {
        remember()
        let c = crop
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            for i in pages.indices { pages[i].crop = c }
        }
    }

    func keepOnlyCurrent() {
        guard pages.count > 1 else { return }
        remember()
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { pages = [pages[current]] }
        showPage(0)
    }

    func deletePage(at i: Int) {
        guard pages.count > 1, pages.indices.contains(i) else { NSSound.beep(); return }
        remember()
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { _ = pages.remove(at: i) }
        showPage(min(i >= current ? current : current - 1, pages.count - 1))
    }

    // MARK: Video transport

    func togglePlay() {
        guard let player else { return }
        if player.rate > 0 { player.pause() }
        else {
            if duration > 0, time >= duration - 0.05 { player.seek(to: .zero) }
            player.play()
        }
        playing = player.rate > 0
    }

    func seek(_ t: Double) {
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        time = t
    }

    func stop() {
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        MediaEditor.discardPreview(previewURL)
        previewURL = nil
    }

    // MARK: Save

    func save() {
        guard !isBusy else { return }
        guard hasChanges else { close?(); return }
        stop()
        let url = self.url, source = self.source
        let crop = imageCrop
        let edits = pages.map { MediaEditor.PageEdit(index: $0.index, crop: $0.crop) }
        let size = contentSize
        let position = FinderBridge.iconPosition(of: url)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { status = .working(nil) }
        Task.detached(priority: .userInitiated) {
            do {
                let out = try await MediaEditor.produceAndReplace(url) { out in
                    switch source {
                    case .image: try await MediaEditor.cropImage(url, rect: crop, out: out)
                    case .pdf: try MediaEditor.editPDF(url, pages: edits, out: out)
                    case .video:
                        let px = MediaEditor.pixelRect(crop, width: Int(size.width), height: Int(size.height), even: true)
                        try await MediaEditor.cropVideo(url, rect: px, out: out) { p in
                            Task { @MainActor in self.status = .working(p) }
                        }
                    }
                }
                await MainActor.run {
                    if let position { FinderBridge.setIconPosition(of: out, to: position) }
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.62)) { self.status = .done("Saved") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self.close?() }
                }
            } catch {
                Log.write("crop failed: \(error.localizedDescription)")
                await MainActor.run {
                    NSSound.beep()
                    withAnimation { self.status = .failed(error.localizedDescription) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        withAnimation { self.status = nil }
                    }
                }
            }
        }
    }
}

// MARK: - Window

@MainActor
enum CropEditor {
    @discardableResult
    static func show(for url: URL, anchor: NSPoint) -> CropModel {
        let model = CropModel(url: url)
        let tall = model.source == .pdf
        let window = HaloWindow(size: NSSize(width: 680, height: tall ? 700 : 600), anchor: anchor) { fx in
            CropEditorView(model: model, fx: fx)
        }
        model.close = { [weak window] in window?.close() }
        window.isBusy = { model.isBusy }
        window.onUndo = { model.undo() }
        window.onClose = { model.stop() }
        window.onKey = { e in
            switch e.keyCode {
            case 36, 76: model.save(); return true                           // Return
            case 49 where model.source == .video: model.togglePlay(); return true
            case 123 where model.source == .pdf: model.showPage(max(0, model.current - 1)); return true
            case 124 where model.source == .pdf: model.showPage(min(model.pages.count - 1, model.current + 1)); return true
            case 51, 117:
                if model.source == .pdf { model.deletePage(at: model.current); return true }
                return false
            default: return false
            }
        }
        window.show()
        model.load()
        return model
    }
}

struct CropEditorView: View {
    @ObservedObject var model: CropModel
    @ObservedObject var fx: CardFX
    static let previewBox = CGSize(width: 580, height: 360)

    var body: some View {
        HaloCard(fx: fx, width: 620) {
            VStack(spacing: 14) {
                header
                ZStack {
                    stage
                    if let s = model.status {
                        SaveStatusView(state: s).transition(.blurReplace)
                    }
                }
                .frame(width: Self.previewBox.width, height: Self.previewBox.height)
                if model.source == .video, model.ready { transport }
                if model.source == .pdf, model.ready { pageStrip; pageTools }
                footer
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "crop")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 30)
                .haloGlass(in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(model.url.lastPathComponent)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1).truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            if model.ready {
                Text(model.cropLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .haloGlass(in: Capsule())
                    .contentTransition(.numericText())
            }
        }
    }

    private var subtitle: String {
        switch model.source {
        case .pdf: return "Page \(model.current + 1) of \(model.pages.count) · drag to crop"
        case .video: return "The crop applies to the whole video"
        case .image: return "Drag the corners or edges to crop"
        }
    }

    @ViewBuilder private var stage: some View {
        if let message = model.message {
            Text(message).font(.system(size: 12.5, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
        } else if !model.ready {
            ProgressView().controlSize(.small)
        } else {
            let fit = fitted(model.contentSize, in: Self.previewBox)
            ZStack {
                Group {
                    if model.source == .video, let player = model.player {
                        PlayerLayerView(player: player)
                    } else if let image = model.preview {
                        Image(nsImage: image).resizable().interpolation(.high)
                    }
                }
                .frame(width: fit.width, height: fit.height)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .id(model.source == .pdf ? model.pages[safe: model.current]?.index ?? 0 : 0)
                .transition(.opacity)

                CropOverlay(rect: Binding(get: { model.crop }, set: { model.crop = $0 }),
                            size: fit, dragging: $model.dragging, onBegin: { model.remember() })
                    .frame(width: fit.width, height: fit.height)
            }
            .frame(width: Self.previewBox.width, height: Self.previewBox.height)
        }
    }

    private func fitted(_ s: CGSize, in box: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return box }
        let k = min(box.width / s.width, box.height / s.height)
        return CGSize(width: (s.width * k).rounded(), height: (s.height * k).rounded())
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
            Slider(value: Binding(get: { model.time }, set: { model.seek($0) }), in: 0...max(model.duration, 0.01))
                .controlSize(.small)
                .tint(.primary)
            Text("\(Timecode.short(model.time)) / \(Timecode.short(model.duration))")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private var pageStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(Array(model.pages.enumerated()), id: \.element.id) { i, page in
                        PageThumb(image: model.thumbnail(page), number: page.index + 1, cropped: page.crop != CropModel.full,
                                  selected: i == model.current, canDelete: model.pages.count > 1,
                                  onSelect: { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { model.showPage(i) } },
                                  onDelete: { model.deletePage(at: i) })
                            .id(page.id)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .frame(height: 96)
            .onChange(of: model.current) { _, c in
                if let id = model.pages[safe: c]?.id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    private var pageTools: some View {
        HStack(spacing: 8) {
            Button { model.applyToAllPages() } label: { Label("Same crop on every page", systemImage: "square.on.square") }
            Button { model.keepOnlyCurrent() } label: { Label("Keep only this page", systemImage: "doc") }
                .disabled(model.pages.count < 2)
            Button { model.deletePage(at: model.current) } label: { Label("Delete page", systemImage: "trash") }
                .disabled(model.pages.count < 2)
            Spacer()
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .font(.system(size: 11.5, weight: .medium, design: .rounded))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Reset") { model.reset() }
                .disabled(model.crop == CropModel.full)
            Spacer()
            Button("Cancel") { model.stop(); model.close?() }
                .keyboardShortcut(.cancelAction)
            Button { model.save() } label: { Text(model.source == .pdf ? "Save" : "Crop").fontWeight(.semibold) }
                .disabled(!model.hasChanges || model.isBusy)
        }
        .buttonStyle(.glass)
    }
}

/// A page in the PDF strip: click to select, hover for a delete button.
struct PageThumb: View {
    let image: NSImage?
    let number: Int
    let cropped: Bool
    let selected: Bool
    let canDelete: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void
    @State private var hover = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit) }
                    else { Color.white.opacity(0.2) }
                }
                .frame(height: 70)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(selected ? 0.9 : 0.15), lineWidth: selected ? 2.5 : 1))
                .scaleEffect(selected ? 1.04 : 1)

                if hover, canDelete {
                    Button(action: onDelete) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .heavy))
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(.ultraThickMaterial))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 6, y: -6)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            HStack(spacing: 3) {
                Text("\(number)")
                if cropped { Image(systemName: "crop").font(.system(size: 8, weight: .bold)) }
            }
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(selected ? .primary : .secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: selected)
    }
}

/// Crop rectangle with corner / edge handles, a movable body and a dimmed outside.
struct CropOverlay: View {
    @Binding var rect: CGRect   // normalised, top-left origin
    let size: CGSize
    @Binding var dragging: Bool
    var onBegin: () -> Void
    @State private var start: CGRect?

    enum Handle: CaseIterable { case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left }

    private var px: CGRect {
        CGRect(x: rect.minX * size.width, y: rect.minY * size.height, width: rect.width * size.width, height: rect.height * size.height)
    }

    var body: some View {
        let r = px
        ZStack(alignment: .topLeading) {
            // Dim everything outside the crop.
            Path { p in
                p.addRect(CGRect(origin: .zero, size: size))
                p.addRect(r)
            }
            .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            // Thirds while dragging.
            Path { p in
                for k in 1...2 {
                    let x = r.minX + r.width * CGFloat(k) / 3, y = r.minY + r.height * CGFloat(k) / 3
                    p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                    p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(dragging ? 0.45 : 0), lineWidth: 0.75)
            .allowsHitTesting(false)

            Rectangle()
                .stroke(Color.white.opacity(0.95), lineWidth: 1.5)
                .frame(width: r.width, height: r.height)
                .offset(x: r.minX, y: r.minY)
                .shadow(color: .black.opacity(0.4), radius: 2)
                .allowsHitTesting(false)

            // Move by dragging inside.
            Rectangle()
                .fill(Color.white.opacity(0.001))
                .frame(width: max(r.width - 28, 1), height: max(r.height - 28, 1))
                .offset(x: r.minX + 14, y: r.minY + 14)
                .gesture(drag(nil))
                .pointerStyle(.grabIdle)

            ForEach(Handle.allCases, id: \.self) { h in
                handleView(h)
                    .position(point(for: h, in: r))
                    .gesture(drag(h))
                    .pointerStyle(.frameResize(position: position(h)))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    @ViewBuilder private func handleView(_ h: Handle) -> some View {
        let corner: Bool = [.topLeft, .topRight, .bottomLeft, .bottomRight].contains(h)
        ZStack {
            Color.white.opacity(0.001)
            if corner {
                CornerMark(handle: h)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                    .frame(width: 18, height: 18)
                    .shadow(color: .black.opacity(0.4), radius: 2)
            } else {
                Capsule()
                    .fill(Color.white)
                    .frame(width: h == .top || h == .bottom ? 22 : 4.5, height: h == .top || h == .bottom ? 4.5 : 22)
                    .shadow(color: .black.opacity(0.4), radius: 2)
            }
        }
        .frame(width: 30, height: 30)
    }

    private func point(for h: Handle, in r: CGRect) -> CGPoint {
        switch h {
        case .topLeft: return CGPoint(x: r.minX, y: r.minY)
        case .top: return CGPoint(x: r.midX, y: r.minY)
        case .topRight: return CGPoint(x: r.maxX, y: r.minY)
        case .right: return CGPoint(x: r.maxX, y: r.midY)
        case .bottomRight: return CGPoint(x: r.maxX, y: r.maxY)
        case .bottom: return CGPoint(x: r.midX, y: r.maxY)
        case .bottomLeft: return CGPoint(x: r.minX, y: r.maxY)
        case .left: return CGPoint(x: r.minX, y: r.midY)
        }
    }

    private func position(_ h: Handle) -> FrameResizePosition {
        switch h {
        case .topLeft: return .topLeading
        case .top: return .top
        case .topRight: return .topTrailing
        case .right: return .trailing
        case .bottomRight: return .bottomTrailing
        case .bottom: return .bottom
        case .bottomLeft: return .bottomLeading
        case .left: return .leading
        }
    }

    private func drag(_ h: Handle?) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in
                if start == nil { start = rect; onBegin(); withAnimation(.easeOut(duration: 0.15)) { dragging = true } }
                guard let s = start, size.width > 0, size.height > 0 else { return }
                let dx = v.translation.width / size.width, dy = v.translation.height / size.height
                rect = Self.apply(h, dx: dx, dy: dy, to: s, minW: 24 / size.width, minH: 24 / size.height)
            }
            .onEnded { _ in
                start = nil
                withAnimation(.easeOut(duration: 0.25)) { dragging = false }
            }
    }

    static func apply(_ h: Handle?, dx: CGFloat, dy: CGFloat, to s: CGRect, minW: CGFloat, minH: CGFloat) -> CGRect {
        guard let h else {
            let x = min(max(0, s.minX + dx), 1 - s.width), y = min(max(0, s.minY + dy), 1 - s.height)
            return CGRect(x: x, y: y, width: s.width, height: s.height)
        }
        var minX = s.minX, minY = s.minY, maxX = s.maxX, maxY = s.maxY
        if [.topLeft, .left, .bottomLeft].contains(h) { minX = min(max(0, s.minX + dx), maxX - minW) }
        if [.topRight, .right, .bottomRight].contains(h) { maxX = max(min(1, s.maxX + dx), minX + minW) }
        if [.topLeft, .top, .topRight].contains(h) { minY = min(max(0, s.minY + dy), maxY - minH) }
        if [.bottomLeft, .bottom, .bottomRight].contains(h) { maxY = max(min(1, s.maxY + dy), minY + minH) }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// The L of a crop corner.
struct CornerMark: Shape {
    let handle: CropOverlay.Handle
    func path(in r: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: r.midX, y: r.midY), len = r.width / 2 + 2
        let sx: CGFloat = [.topLeft, .bottomLeft].contains(handle) ? 1 : -1
        let sy: CGFloat = [.topLeft, .topRight].contains(handle) ? 1 : -1
        p.move(to: CGPoint(x: c.x + sx * len, y: c.y))
        p.addLine(to: c)
        p.addLine(to: CGPoint(x: c.x, y: c.y + sy * len))
        return p
    }
}

/// Bare AVPlayerLayer (no controls) for the crop stage.
struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        v.layer = layer
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        (v.layer as? AVPlayerLayer)?.player = player
    }
}

enum Timecode {
    static func short(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func precise(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00.0" }
        let s = Int(t)
        let tenth = Int((t - Double(s)) * 10)
        return s >= 3600 ? String(format: "%d:%02d:%02d.%d", s / 3600, s / 60 % 60, s % 60, tenth)
                         : String(format: "%d:%02d.%d", s / 60, s % 60, tenth)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
