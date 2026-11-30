import AppKit
import SwiftUI

/// Appear / vanish choreography shared by Halo's tool windows.
@MainActor
final class CardFX: ObservableObject {
    @Published var reveal: CGFloat = 0
    @Published var blur: CGFloat = 12

    func appear() {
        withAnimation(.spring(response: 0.44, dampingFraction: 0.76)) { reveal = 1; blur = 0 }
    }

    func vanish(_ done: @escaping () -> Void) {
        withAnimation(.easeInOut(duration: 0.34)) { reveal = 0; blur = 14 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.37) { done() }
    }
}

/// The glass card every tool window sits in.
struct HaloCard<Content: View>: View {
    @ObservedObject var fx: CardFX
    let width: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(20)
            .frame(width: width)
            .haloGlass(in: RoundedRectangle(cornerRadius: 30, style: .continuous))
            .scaleEffect(0.9 + 0.1 * fx.reveal)
            .opacity(Double(fx.reveal))
            .blur(radius: fx.blur)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The tool windows on screen. While any is open, ⌘Z belongs to it and never to files.
@MainActor
enum ToolWindows {
    /// Read by the event tap's thread.
    nonisolated static let anyOpen = AtomicFlag()
    private static var stack: [(panel: NSPanel, undo: () -> Void)] = []

    static func opened(_ panel: NSPanel, undo: @escaping () -> Void) {
        stack.append((panel, undo))
        anyOpen.value = true
    }

    static func closed(_ panel: NSPanel) {
        stack.removeAll { $0.panel === panel }
        anyOpen.value = !stack.isEmpty
    }

    /// ⌘Z: the focused tool window's last edit, else the newest window's.
    static func undo() {
        guard let w = stack.last(where: { $0.panel.isKeyWindow }) ?? stack.last else { return }
        // While typing, ⌘Z takes back the typing first.
        if let text = w.panel.firstResponder as? NSTextView, let m = text.undoManager, m.canUndo { m.undo() }
        else { w.undo() }
    }

    static func isUndoKey(_ e: NSEvent) -> Bool {
        e.keyCode == 6 && e.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
    }
}

/// A borderless glass window centred on the file that was clicked (kept on screen).
@MainActor
final class HaloWindow {
    private static var open: [ObjectIdentifier: HaloWindow] = [:]

    let fx = CardFX()
    private var panel: OverlayPanel?
    private var monitors: [Any] = []

    /// Return true to swallow the key.
    var onKey: ((NSEvent) -> Bool)?
    var onClose: (() -> Void)?
    /// Takes back the last edit (⌘Z). Not called while saving.
    var onUndo: (() -> Void)?
    var isBusy: () -> Bool = { false }
    var closesOnOutsideClick = false

    init<V: View>(size: NSSize, anchor: NSPoint, @ViewBuilder content: (CardFX) -> V) {
        var frame = NSRect(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2, width: size.width, height: size.height)
        if let vf = Geometry.screen(containing: anchor)?.visibleFrame {
            frame.origin.x = min(max(frame.minX, vf.minX), vf.maxX - size.width)
            frame.origin.y = min(max(frame.minY, vf.minY), vf.maxY - size.height)
        }
        let panel = OverlayPanel(frame: frame, interactive: true)
        let host = NSHostingView(rootView: content(fx))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        self.panel = panel
    }

    func show() {
        guard let panel else { return }
        HaloWindow.open[ObjectIdentifier(self)] = self
        ToolWindows.opened(panel) { [weak self] in
            guard let self, !self.isBusy(), let onUndo = self.onUndo else { NSSound.beep(); return }
            onUndo()
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.panel else { return e }
            if ToolWindows.isUndoKey(e) { ToolWindows.undo(); return nil }
            if let onKey = self.onKey, onKey(e) { return nil }
            if e.keyCode == 53 { // Esc
                if !self.isBusy() { self.close() }
                return nil
            }
            return e
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.closesOnOutsideClick, !self.isBusy() else { return }
                self.close()
            }
        }
        monitors = [local, global].compactMap { $0 }
        fx.appear()
    }

    func close() {
        guard let panel else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        self.panel = nil
        ToolWindows.closed(panel)
        onClose?()
        fx.vanish { [self] in
            panel.orderOut(nil)
            panel.close()
            HaloWindow.open[ObjectIdentifier(self)] = nil
        }
    }
}

/// Spinner / progress ring / checkmark used while a tool window saves.
struct SaveStatusView: View {
    enum Phase: Equatable { case working(Double?), done(String), failed(String) }
    let state: Phase
    @State private var spin = false
    init(state: Phase) { self.state = state }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.12), lineWidth: 3.5)
                switch state {
                case .working(let p?):
                    Circle()
                        .trim(from: 0, to: max(0.03, p))
                        .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.25), value: p)
                case .working(nil):
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(spin ? 360 : 0))
                        .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spin)
                        .onAppear { spin = true }
                case .done:
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.green)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                case .failed:
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.orange)
                }
            }
            .frame(width: 40, height: 40)
            Group {
                switch state {
                case .working(let p?): Text("Saving… \(Int(p * 100))%")
                case .working(nil): Text("Saving…")
                case .done(let s), .failed(let s): Text(s)
                }
            }
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .multilineTextAlignment(.center)
            .monospacedDigit()
        }
        .padding(18)
        .haloGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
