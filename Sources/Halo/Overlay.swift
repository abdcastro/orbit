import AppKit
import SwiftUI

final class OverlayPanel: NSPanel {
    private let interactive: Bool
    init(frame: NSRect, interactive: Bool) {
        self.interactive = interactive
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = interactive ? .popUpMenu : .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        acceptsMouseMovedEvents = interactive
        ignoresMouseEvents = !interactive
        animationBehavior = .none
        appearance = Settings.nsAppearance
    }
    override var canBecomeKey: Bool { interactive }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class OverlayController: NSObject, NSSharingServicePickerDelegate {
    static let shared = OverlayController()

    private var panel: OverlayPanel?
    private var host: NSHostingView<RadialMenuView>?
    private(set) var model: RadialModel?
    private var fileURLs: [URL] = []
    private var anchor: NSPoint = .zero      // AppKit global coords of the halo centre
    private var localCenter: CGPoint = .zero // top-left coords inside the panel
    private var itemPoint: CGPoint?          // Quartz point on the item's icon, for selecting it in place
    private var monitors: [Any] = []

    var isShowing: Bool { panel != nil }

    func present(fileURL: URL, quartzAnchor: CGPoint) {
        let (category, rings) = ActionCatalog.rings(for: fileURL)
        present(fileURLs: [fileURL], category: category, rings: rings, quartzAnchor: quartzAnchor)
    }

    func present(fileURLs: [URL], category: FileCategory, rings: [RingSpec], quartzAnchor: CGPoint, itemPoint: CGPoint? = nil) {
        if panel != nil { teardown() }
        self.itemPoint = itemPoint
        guard rings.contains(where: { !$0.actions.isEmpty }), let fileURL = fileURLs.first else { NSSound.beep(); return }

        let point = Geometry.appKitPoint(fromQuartz: quartzAnchor)
        guard let screen = Geometry.screen(containing: point) else { return }
        let f = screen.frame, vf = screen.visibleFrame
        // Always centred on the file; near an edge the rings become arcs instead of moving away.
        let local = CGPoint(x: point.x - f.minX, y: f.maxY - point.y)
        let bounds = CGRect(x: vf.minX - f.minX, y: f.maxY - vf.maxY, width: vf.width, height: vf.height)
        let corner = ActionCatalog.cornerActions(for: fileURLs)
        let model = RadialModel(category: category, rings: rings, corners: corner.bubbles, children: corner.children,
                                center: local, bounds: bounds)
        localCenter = local
        anchor = point

        let panel = OverlayPanel(frame: f, interactive: true)
        let host = NSHostingView(rootView: RadialMenuView(model: model, center: local))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: f.size)
        panel.contentView = host
        panel.setFrame(f, display: false)

        model.onChoose = { [weak self] action in self?.handle(action) }
        model.onCancel = { [weak self] in self?.dismiss("background tap") }

        self.panel = panel
        self.host = host
        self.model = model
        self.fileURLs = fileURLs
        ClickMonitor.shared.overlayVisible.value = true

        panel.orderFrontRegardless()
        panel.makeKey()
        installMonitors()
        updatePassThrough()
        model.open()
        Log.write("presented halo for \(fileURLs.count == 1 ? fileURL.path : "\(fileURLs.count) items") [\(category.rawValue)]")
    }

    func dismiss(_ reason: String = "") {
        guard let model, !model.closing else { return }
        Log.write("dismiss: \(reason)")
        model.playCancelExit { [weak self] in self?.teardown() }
    }

    private func installMonitors() {
        let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .rightMouseDown, .otherMouseDown]) { [weak self] e in
            guard let self, let model = self.model, !model.closing else { return e }
            if e.type == .keyDown {
                if e.keyCode == 6, e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                    self.undoLastConversion()   // ⌘Z
                    return nil
                }
                switch e.keyCode {
                case 53: self.dismiss("escape")                          // Esc
                case 36, 76, 49: model.chooseHovered()           // Return, Enter, Space
                case 123, 126: model.moveHover(-1)               // ← ↑
                case 124, 125, 48: model.moveHover(1)            // → ↓ Tab
                default: break
                }
                return nil
            }
            self.dismiss("mouse \(e.type.rawValue)")
            return nil
        }
        // Clicks outside the bubbles go straight through to Finder (so a drag just works),
        // and the halo closes the moment the button goes down.
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.dismiss("click outside") }
        }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let localMove = NSEvent.addLocalMonitorForEvents(matching: moves) { [weak self] e in
            self?.updatePassThrough()
            return e
        }
        let globalMove = NSEvent.addGlobalMonitorForEvents(matching: moves) { [weak self] _ in
            Task { @MainActor in self?.updatePassThrough() }
        }
        monitors = [local, global, localMove, globalMove].compactMap { $0 }
    }

    /// The overlay only takes the mouse while the pointer is over (or right next to) a bubble.
    private func updatePassThrough() {
        guard let panel, let model else { return }
        let m = NSEvent.mouseLocation
        let local = CGPoint(x: m.x - panel.frame.minX, y: panel.frame.maxY - m.y)
        let over = !model.closing && model.isNearBubble(local, center: localCenter)
        if panel.ignoresMouseEvents == over {
            panel.ignoresMouseEvents = !over
            if !over { model.clearHover() }
        }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    private func teardown() {
        removeMonitors()
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        host = nil
        model = nil
        sharePicker = nil
        ClickMonitor.shared.overlayVisible.value = false
    }

    // MARK: Actions

    private func handle(_ action: HaloAction) {
        guard let url = fileURLs.first, let model else { return }
        let urls = fileURLs
        Log.write("chose \(action.id) for \(urls.count) item(s)")
        let anchor = self.anchor
        switch action.kind {
        case .convert(let format):
            let job = Job(anchor: anchor)
            startConversion(of: urls, to: format, job: job)
            model.playConvertExit { [weak self] in
                self?.teardown()
                job.menuDidClose()
            }
        case .compress:
            let job = Job(anchor: anchor)
            job.start { _ in try await FolderActions.compress(urls) }
            model.playConvertExit { [weak self] in
                self?.teardown()
                job.menuDidClose()
            }
        case .unzip:
            let job = Job(anchor: anchor)
            job.start { _ in try await FolderActions.unzip(url) }
            model.playConvertExit { [weak self] in
                self?.teardown()
                job.menuDidClose()
            }
        case .rename where urls.count > 1:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { BatchRename.show(for: urls, anchor: anchor) }
            model.playConvertExit { [weak self] in self?.teardown() }
        case .rename:
            let point = itemPoint
            model.playConvertExit { [weak self] in
                self?.teardown()
                FinderBridge.beginRename(url, at: point)
            }
        case .share:
            showSharePicker(for: urls)
        case .shrink, .crop, .trimAudio, .cropVideo, .trimVideo:
            // The tool's window rises while the halo blurs away.
            let kind = action.kind
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                switch kind {
                case .shrink: SizePickerController.show(for: url, anchor: anchor)
                case .crop, .cropVideo: CropEditor.show(for: url, anchor: anchor)
                default: AudioEditor.show(for: url, anchor: anchor)
                }
            }
            model.playConvertExit { [weak self] in self?.teardown() }
        case .videoMore:
            break // handled inside the halo (opens into its two choices)
        case .merge:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                MergeEditor.show(for: urls, anchor: anchor)
            }
            model.playConvertExit { [weak self] in self?.teardown() }
        case .undo:
            guard let record = UndoStore.shared.record(forOutput: url) else { return }
            let job = Job(anchor: anchor, successSymbol: "arrow.uturn.backward")
            startUndo(of: record, job: job)
            model.playConvertExit { [weak self] in
                self?.teardown()
                job.menuDidClose()
            }
        }
    }

    /// Converts every file (skipping ones already in the target format) as one undoable batch,
    /// keeping each file's icon-view spot.
    private func startConversion(of urls: [URL], to format: TargetFormat, job: Job) {
        let work = urls.filter { !ActionCatalog.alreadyIs($0, format) }
        let positions = work.map { FinderBridge.iconPosition(of: $0) }
        let batch = UUID()
        let n = work.count
        job.start { progress in
            var last: URL?
            var failures: [String] = []
            for (i, (file, position)) in zip(work, positions).enumerated() {
                do {
                    let out = try await ConversionEngine.convertAndReplace(file, to: format, batch: batch) { p in
                        progress(n == 1 ? p : (Double(i) + (p ?? 0.5)) / Double(n))
                    }
                    if let position {
                        await MainActor.run { FinderBridge.setIconPosition(of: out, to: position) }
                    }
                    last = out
                } catch {
                    failures.append(error.localizedDescription)
                    Log.write("batch item failed: \(file.lastPathComponent): \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty {
                throw HaloError(n == 1 ? failures[0] : "\(failures.count) of \(n) files couldn't be converted: \(failures[0])")
            }
            guard let last else { throw HaloError("Nothing to convert.") }
            return last
        }
    }

    /// Undoes the whole batch `record` belongs to, putting every original back in its icon spot.
    private func startUndo(of record: UndoStore.Record, job: Job) {
        let records = UndoStore.shared.batch(of: record)
        let positions = records.map { FinderBridge.iconPosition(of: $0.output) }
        job.start { _ in
            var last: URL?
            for (r, position) in zip(records, positions) {
                let restored = try UndoStore.shared.undo(r)
                if let position {
                    await MainActor.run { FinderBridge.setIconPosition(of: restored, to: position) }
                }
                last = restored
            }
            guard let last else { throw HaloError("Nothing to undo.") }
            return last
        }
    }

    /// ⌘Z (in Finder, in the menu, or from the menu bar): undo the most recent conversion batch.
    func undoLastConversion() {
        guard !ToolWindows.anyOpen.value, let record = UndoStore.shared.last else { NSSound.beep(); return }
        if let model, !model.closing {
            model.playCancelExit { [weak self] in self?.teardown() }
        }
        let job = Job(anchor: NSEvent.mouseLocation, successSymbol: "arrow.uturn.backward")
        startUndo(of: record, job: job)
        job.menuDidClose()
    }

    private var sharePicker: NSSharingServicePicker?

    private func showSharePicker(for urls: [URL]) {
        guard let host, let model else { return }
        let picker = NSSharingServicePicker(items: urls)
        picker.delegate = self
        sharePicker = picker
        withAnimation(.easeOut(duration: 0.25)) { model.blur = 4; model.opacity = 0.0; model.scale = 0.9 }
        let y = host.isFlipped ? localCenter.y : host.bounds.height - localCenter.y
        let rect = NSRect(x: localCenter.x - 1, y: y - 1, width: 2, height: 2)
        NSApp.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            picker.show(relativeTo: rect, of: host, preferredEdge: .minY)
        }
    }

    nonisolated func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        Task { @MainActor in
            self.teardown()
        }
    }
}

// MARK: - Background job + progress HUD

@MainActor
final class Job {
    private let anchor: NSPoint
    private var hud: HUDController?
    private var finished = false
    private var result: Result<URL, Error>?
    private var lastProgress: Double?
    private var menuClosed = false

    private let successSymbol: String

    init(anchor: NSPoint, successSymbol: String = "checkmark") {
        self.anchor = anchor
        self.successSymbol = successSymbol
    }

    func start(_ work: @escaping @Sendable (@escaping @Sendable (Double?) -> Void) async throws -> URL) {
        let progress: @Sendable (Double?) -> Void = { [weak self] p in
            Task { @MainActor in self?.update(p) }
        }
        Task.detached(priority: .userInitiated) {
            let started = Date()
            do {
                let out = try await work(progress)
                Log.write("job done in \(String(format: "%.2f", Date().timeIntervalSince(started)))s → \(out.path)")
                await MainActor.run { self.finish(.success(out)) }
            } catch {
                Log.write("job failed: \(error.localizedDescription)")
                await MainActor.run { self.finish(.failure(error)) }
            }
        }
    }

    private func update(_ p: Double?) {
        lastProgress = p
        hud?.model.progress = p
    }

    func menuDidClose() {
        menuClosed = true
        if let result {
            switch result {
            case .failure(let e): showHUD().model.fail(e.localizedDescription)
            case .success where successSymbol != "checkmark": showHUD().model.succeed()
            case .success: break
            }
            return
        }
        showHUD()
    }

    @discardableResult
    private func showHUD() -> HUDController {
        if let hud { return hud }
        let h = HUDController(anchor: anchor)
        h.model.successSymbol = successSymbol
        h.model.progress = lastProgress
        h.show()
        hud = h
        return h
    }

    private func finish(_ r: Result<URL, Error>) {
        finished = true
        result = r
        guard menuClosed else { return }
        switch r {
        case .success:
            hud?.model.succeed()
        case .failure(let e):
            showHUD().model.fail(e.localizedDescription)
        }
    }
}

@MainActor
final class HUDModel: ObservableObject {
    enum Phase { case running, success, failure(String) }
    @Published var phase: Phase = .running
    @Published var progress: Double?
    @Published var reveal: CGFloat = 0
    @Published var blur: CGFloat = 10
    var successSymbol = "checkmark"
    var onFinished: (() -> Void)?

    func appear() {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.7)) { reveal = 1; blur = 0 }
    }

    func succeed() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.6)) { progress = 1; phase = .success }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { self.vanish() }
    }

    func fail(_ message: String) {
        NSSound.beep()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { phase = .failure(message) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { self.vanish() }
    }

    private func vanish() {
        withAnimation(.easeInOut(duration: 0.4)) { reveal = 0; blur = 16 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { self.onFinished?() }
    }
}

@MainActor
final class HUDController {
    fileprivate static var retained: [ObjectIdentifier: HUDController] = [:]
    let model = HUDModel()
    private var panel: OverlayPanel?
    private let anchor: NSPoint

    init(anchor: NSPoint) { self.anchor = anchor }

    func show() {
        let size = NSSize(width: 420, height: 200)
        let frame = NSRect(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2, width: size.width, height: size.height)
        let panel = OverlayPanel(frame: frame, interactive: false)
        let host = NSHostingView(rootView: HUDView(model: model))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        panel.orderFrontRegardless()
        self.panel = panel
        // Keep the controller alive until its animation finishes, then close the panel for good.
        HUDController.retained[ObjectIdentifier(self)] = self
        model.onFinished = { [panel] in
            panel.orderOut(nil)
            panel.close()
            HUDController.retained[ObjectIdentifier(self)] = nil
        }
        model.appear()
    }
}

struct HUDView: View {
    @ObservedObject var model: HUDModel
    @State private var spin = false

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.12), lineWidth: 3.5)
                    .frame(width: 34, height: 34)
                switch model.phase {
                case .running:
                    if let p = model.progress {
                        Circle()
                            .trim(from: 0, to: max(0.03, p))
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 34, height: 34)
                            .animation(.easeOut(duration: 0.25), value: p)
                    } else {
                        Circle()
                            .trim(from: 0, to: 0.28)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .frame(width: 34, height: 34)
                            .rotationEffect(.degrees(spin ? 360 : 0))
                            .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spin)
                            .onAppear { spin = true }
                    }
                case .success:
                    Image(systemName: model.successSymbol)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(model.successSymbol == "checkmark" ? Color.green : Color.primary)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                case .failure:
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.orange)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
            }
            .frame(width: 58, height: 58)
            .haloGlass(in: Circle())

            if case .failure(let message) = model.phase {
                Text(message)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .haloGlass(in: RoundedRectangle(cornerRadius: 14))
                    .frame(maxWidth: 380)
                    .transition(.blurReplace)
            }
        }
        .scaleEffect(0.6 + 0.4 * model.reveal)
        .opacity(Double(model.reveal))
        .blur(radius: model.blur)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}
