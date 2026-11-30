import AppKit
import CoreGraphics

/// Global event tap for middle-clicks. Right-clicks always pass through untouched;
/// two-finger trackpad taps are recognised separately by `TouchTapDetector`.
/// Runs on its own thread so Finder lookups never stall the system's mouse events.
final class ClickMonitor: @unchecked Sendable {
    static let shared = ClickMonitor()
    /// Tags events Halo posts itself ("HALO").
    static let marker: Int64 = 0x48414C4F

    /// Called on the main thread with the hit and whether it was a secondary (two-finger) click.
    var onTrigger: ((FinderHit, Bool) -> Void)?
    let overlayVisible = AtomicFlag()
    let finderFrontmost = AtomicFlag()
    /// Called on the main thread when ⌘Z is pressed in Finder and a Halo conversion can be undone.
    var onUndo: (() -> Void)?

    private var tap: CFMachPort?
    private var thread: Thread?
    private var swallowedUps = Set<UInt32>() // only touched on the tap thread

    var isRunning: Bool { tap != nil }

    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.otherMouseDown, .otherMouseUp, .rightMouseDown, .rightMouseUp, .leftMouseDown, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: clickTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.write("event tap creation failed")
            return false
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let t = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        t.name = "Halo.EventTap"
        t.qualityOfService = .userInteractive
        t.start()
        thread = t
        Log.write("event tap started")
        return true
    }

    /// Also called directly by `--test-undo`, with events that are never posted.
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.marker { return pass }

        switch type {
        case .otherMouseUp, .rightMouseUp:
            return swallowedUps.remove(type.rawValue) != nil ? nil : pass
        case .otherMouseDown:
            guard Settings.enabled, Settings.middleClick,
                  event.getIntegerValueField(.mouseEventButtonNumber) == 2 else { return pass }
        case .keyDown:
            let mods = event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
            guard mods == .maskCommand, event.getIntegerValueField(.keyboardEventKeycode) == 6 else { return pass }
            // A tool window is open: Finder still counts as the front app, but ⌘Z is for the
            // window's edits. Neither Orbit nor Finder may undo file changes meanwhile.
            if ToolWindows.anyOpen.value {
                guard finderFrontmost.value else { return pass }
                DispatchQueue.main.async { ToolWindows.undo() }
                return nil
            }
            // ⌘Z in Finder right after a conversion undoes the conversion.
            guard Settings.enabled,
                  event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
                  finderFrontmost.value, !overlayVisible.value, UndoStore.shared.hasKeyboardUndo else { return pass }
            DispatchQueue.main.async { [weak self] in self?.onUndo?() }
            return nil
        case .leftMouseDown:
            TouchTapDetector.shared.noteMouseDown()
            return pass
        case .rightMouseDown:
            TouchTapDetector.shared.noteMouseDown()
            // With "Secondary click" enabled, macOS turns a two-finger tap into a right-click.
            // Halo already handled that tap, so hide the duplicate. Every other right-click is untouched.
            if Settings.enabled, Settings.twoFingerTap, TouchTapDetector.shared.tappedRecently() {
                swallowedUps.insert(CGEventType.rightMouseUp.rawValue)
                return nil
            }
            return pass
        default:
            return pass
        }

        if overlayVisible.value { return pass }
        guard let hit = FinderBridge.hitTest(event.location) else { return pass }

        swallowedUps.insert(CGEventType.otherMouseUp.rawValue)
        DispatchQueue.main.async { [weak self] in self?.onTrigger?(hit, false) }
        return nil
    }
}

private func clickTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                              refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<ClickMonitor>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
}
