import AppKit
import SwiftUI

/// The little glass window behind the halo's "compress to size" bubble: pick a size (slider or
/// typed MB), confirm, watch it work, done.
@MainActor
final class SizePickerModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case ready
        case unavailable(String)
        case running
        case done(Int64)
        case failed(String)
    }

    let url: URL
    @Published var phase: Phase = .loading
    @Published var range: SizeCompressor.SizeRange?
    /// Slider position 0…1 on a log scale between the minimum and the current size.
    @Published var position: Double = 0.5
    @Published var progress: Double?
    @Published var reveal: CGFloat = 0
    @Published var blur: CGFloat = 12

    var onConfirm: ((Int64) -> Void)?
    var onClose: (() -> Void)?

    init(url: URL) { self.url = url }

    var isBusy: Bool { phase == .running || { if case .done = phase { return true } else { return false } }() }

    var target: Int64 {
        guard let r = range else { return 0 }
        let lo = Double(r.minimum), hi = Double(r.original)
        return Int64((lo * pow(hi / lo, position)).rounded())
    }

    func setTarget(_ bytes: Int64) {
        guard let r = range else { return }
        let lo = Double(r.minimum), hi = Double(r.original)
        let b = min(hi, max(lo, Double(bytes)))
        position = log(b / lo) / log(hi / lo)
    }

    func loaded(_ r: SizeCompressor.SizeRange?) {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
            if let r {
                range = r
                setTarget(r.original / 2)
                phase = .ready
            } else {
                phase = .unavailable("This file is already about as small as it can get in its format.")
            }
        }
    }

    func appear() {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.74)) { reveal = 1; blur = 0 }
    }

    func vanish(_ done: @escaping () -> Void) {
        withAnimation(.easeInOut(duration: 0.35)) { reveal = 0; blur = 14 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) { done() }
    }

    static func mb(_ bytes: Int64) -> String {
        let v = Double(bytes) / 1_000_000
        if v < 0.1 { return String(format: "%.3f", v) }
        if v < 10 { return String(format: "%.2f", v) }
        if v < 100 { return String(format: "%.1f", v) }
        return String(format: "%.0f", v)
    }
}

@MainActor
final class SizePickerController {
    private static var current: SizePickerController?

    private let model: SizePickerModel
    private var panel: OverlayPanel?
    private var monitors: [Any] = []
    private let iconPosition: CGPoint?

    private init(url: URL) {
        model = SizePickerModel(url: url)
        iconPosition = FinderBridge.iconPosition(of: url)
    }

    static func show(for url: URL, anchor: NSPoint) {
        current?.close()
        let c = SizePickerController(url: url)
        current = c
        c.present(anchor: anchor)
        Task.detached(priority: .userInitiated) {
            let r = SizeCompressor.range(for: url)
            await MainActor.run { c.model.loaded(r) }
        }
    }

    private func present(anchor: NSPoint) {
        let size = NSSize(width: 340, height: 300)
        var frame = NSRect(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2, width: size.width, height: size.height)
        if let vf = Geometry.screen(containing: anchor)?.visibleFrame {
            frame.origin.x = min(max(frame.minX, vf.minX), vf.maxX - size.width)
            frame.origin.y = min(max(frame.minY, vf.minY), vf.maxY - size.height)
        }
        let panel = OverlayPanel(frame: frame, interactive: true)
        let host = NSHostingView(rootView: SizePickerView(model: model))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        model.onConfirm = { [weak self] bytes in self?.start(bytes) }
        model.onClose = { [weak self] in self?.close() }
        panel.orderFrontRegardless()
        panel.makeKey()
        self.panel = panel
        ToolWindows.opened(panel) { NSSound.beep() }

        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if ToolWindows.isUndoKey(e) { ToolWindows.undo(); return nil }
            if e.keyCode == 53 { // Esc
                if !self.model.isBusy { self.close() }
                return nil
            }
            return e
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.model.isBusy else { return }
                self.close()
            }
        }
        monitors = [local, global].compactMap { $0 }
        model.appear()
    }

    private func start(_ bytes: Int64) {
        let url = model.url
        let position = iconPosition
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
            model.progress = nil
            model.phase = .running
        }
        Log.write("compress \(url.lastPathComponent) to \(bytes) bytes")
        let m = model
        Task.detached(priority: .userInitiated) {
            do {
                let out = try await SizeCompressor.compressAndReplace(url, to: bytes) { p in
                    Task { @MainActor in
                        withAnimation(.easeOut(duration: 0.25)) { m.progress = p }
                    }
                }
                let size = SizeCompressor.fileSize(out)
                await MainActor.run {
                    if let position { FinderBridge.setIconPosition(of: out, to: position) }
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.62)) {
                        m.progress = 1
                        m.phase = .done(size)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in self?.close() }
                }
            } catch {
                Log.write("compress failed: \(error.localizedDescription)")
                await MainActor.run {
                    NSSound.beep()
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { m.phase = .failed(error.localizedDescription) }
                }
            }
        }
    }

    private func close() {
        guard let panel else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        self.panel = nil
        ToolWindows.closed(panel)
        model.vanish { [weak self] in
            panel.orderOut(nil)
            panel.close()
            if SizePickerController.current === self { SizePickerController.current = nil }
        }
    }
}

struct SizePickerView: View {
    @ObservedObject var model: SizePickerModel
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        card
            .padding(20)
            .frame(width: 300)
            .haloGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .scaleEffect(0.86 + 0.14 * model.reveal)
            .opacity(Double(model.reveal))
            .blur(radius: model.blur)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.position) { _, _ in if !editing { text = SizePickerModel.mb(model.target) } }
            .onChange(of: model.phase) { _, p in if p == .ready { text = SizePickerModel.mb(model.target) } }
    }

    private var card: some View {
        VStack(spacing: 14) {
            header
            Group { phaseContent }
                .transition(.blurReplace)
                .id(phaseKey)
        }
    }

    private var phaseKey: String {
        switch model.phase {
        case .loading: return "loading"
        case .ready: return "ready"
        case .unavailable, .failed: return "message"
        case .running, .done: return "working"
        }
    }

    @ViewBuilder private var phaseContent: some View {
        VStack(spacing: 14) {
            switch model.phase {
            case .loading:
                ProgressView().controlSize(.small).frame(height: 70)
            case .ready:
                picker
            case .unavailable(let message), .failed(let message):
                Text(message)
                    .font(.system(size: 12.5, weight: .medium, design: .rounded))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("OK") { model.onClose?() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.defaultAction)
            case .running, .done:
                working
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            HaloIcon(name: "halo.compress", size: 13)
                .frame(width: 30, height: 30)
                .haloGlass(in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(model.url.lastPathComponent)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(model.range.map { "\(SizePickerModel.mb($0.original)) MB now" } ?? "Compress to size")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var picker: some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 130)
                    .focused($editing)
                    .onSubmit { commitText() }
                    .onChange(of: editing) { _, now in if !now { commitText() } }
                Text("MB")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)

            Slider(value: $model.position, in: 0...1)
                .controlSize(.small)
                .tint(.primary)

            if let r = model.range {
                HStack {
                    Text("\(SizePickerModel.mb(r.minimum)) MB")
                    Spacer()
                    Text(savedLabel(r))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(SizePickerModel.mb(r.original)) MB")
                }
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .monospacedDigit()

                if let note = r.note, model.position < 0.45 {
                    Text(note)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }

            HStack(spacing: 10) {
                Button("Cancel") { model.onClose?() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    commitText()
                    model.onConfirm?(model.target)
                } label: {
                    Text("Compress").fontWeight(.semibold)
                }
                .buttonStyle(.glass)
                .keyboardShortcut(.defaultAction)
                .disabled(model.range.map { model.target >= $0.original } ?? true)
            }
            .padding(.top, 4)
        }
    }

    private func savedLabel(_ r: SizeCompressor.SizeRange) -> String {
        let pct = Int((1 - Double(model.target) / Double(r.original)) * 100)
        return pct <= 0 ? "no change" : "\(pct)% smaller"
    }

    private func commitText() {
        let cleaned = text.replacingOccurrences(of: ",", with: ".").filter { "0123456789.".contains($0) }
        if let v = Double(cleaned), v > 0 { model.setTarget(Int64(v * 1_000_000)) }
        text = SizePickerModel.mb(model.target)
    }

    private var working: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.12), lineWidth: 3.5)
                switch model.phase {
                case .done:
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.green)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                default:
                    if let p = model.progress {
                        Circle()
                            .trim(from: 0, to: max(0.03, p))
                            .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    } else {
                        Spinner()
                    }
                }
            }
            .frame(width: 40, height: 40)
            .frame(height: 70)

            Group {
                if case .done(let size) = model.phase {
                    Text("Now \(SizePickerModel.mb(size)) MB")
                } else if let p = model.progress {
                    Text("Compressing… \(Int(p * 100))%")
                } else {
                    Text("Compressing…")
                }
            }
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText())
        }
        .padding(.bottom, 4)
    }
}

/// An indeterminate arc spinner (used until a step reports progress).
private struct Spinner: View {
    @State private var spin = false
    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
            .rotationEffect(.degrees(spin ? 360 : 0))
            .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spin)
            .onAppear { spin = true }
    }
}
