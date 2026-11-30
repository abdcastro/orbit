import Foundation
import AppKit

// Raw trackpad contacts from the private MultitouchSupport framework.
// This lets Halo recognise a two-finger *tap* even when "Secondary click" / "Tap to click"
// are off, without ever touching the normal right-click.

private struct MTPoint { var x: Float; var y: Float }
private struct MTReadout { var pos: MTPoint; var vel: MTPoint }
private struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var fingerID: Int32
    var handID: Int32
    var normalized: MTReadout
    var size: Float
    var zero1: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var mm: MTReadout
    var zero2: (Int32, Int32)
    var unk2: Float
}

private typealias MTContactCallback = @convention(c)
    (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
private typealias MTDeviceCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
private typealias MTRegisterFn = @convention(c) (UnsafeRawPointer?, MTContactCallback?) -> Void
private typealias MTStartFn = @convention(c) (UnsafeRawPointer?, Int32) -> Int32
private typealias MTStopFn = @convention(c) (UnsafeRawPointer?) -> Int32

private let contactCallback: MTContactCallback = { _, touches, count, _, _ in
    TouchTapDetector.shared.handleFrame(touches, Int(count))
    return 0
}

final class TouchTapDetector: @unchecked Sendable {
    static let shared = TouchTapDetector()

    /// Called on the main thread when a two-finger tap is recognised.
    var onTap: (() -> Void)?

    // Tuning
    private let maxTapDuration: TimeInterval = 0.28
    private let maxTravel: Float = 0.035       // fraction of the pad
    private let clickGrace: TimeInterval = 0.05 // a click this long before lift-off means a physical click

    private var createList: MTDeviceCreateListFn?
    private var register: MTRegisterFn?
    private var unregister: MTRegisterFn?
    private var startDevice: MTStartFn?
    private var stopDevice: MTStopFn?
    private var devices: CFArray?

    private let lock = NSLock()
    // Session state (guarded by lock)
    private var active = false
    private var sessionStart: TimeInterval = 0
    private var maxFingers = 0
    private var origins: [Int32: MTPoint] = [:]
    private var travel: Float = 0
    private var lastMouseDown: TimeInterval = -1
    private var lastTap: TimeInterval = -10
    private var loggedFirstFrame = false

    private init() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW) else {
            Log.write("MultitouchSupport unavailable")
            return
        }
        func sym<T>(_ name: String, _: T.Type) -> T? {
            guard let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        createList = sym("MTDeviceCreateList", MTDeviceCreateListFn.self)
        register = sym("MTRegisterContactFrameCallback", MTRegisterFn.self)
        unregister = sym("MTUnregisterContactFrameCallback", MTRegisterFn.self)
        startDevice = sym("MTDeviceStart", MTStartFn.self)
        stopDevice = sym("MTDeviceStop", MTStopFn.self)
        if MemoryLayout<MTTouch>.stride != 96 { Log.write("unexpected MTTouch stride \(MemoryLayout<MTTouch>.stride)") }
    }

    var deviceCount: Int { devices.map(CFArrayGetCount) ?? 0 }

    func start() {
        stop()
        guard let createList, let register, let startDevice,
              let list = createList()?.takeRetainedValue() else { return }
        devices = list
        for i in 0..<CFArrayGetCount(list) {
            let dev = CFArrayGetValueAtIndex(list, i)
            register(dev, contactCallback)
            _ = startDevice(dev, 0)
        }
        Log.write("touch detector started on \(CFArrayGetCount(list)) device(s)")
    }

    func stop() {
        guard let list = devices else { return }
        for i in 0..<CFArrayGetCount(list) {
            let dev = CFArrayGetValueAtIndex(list, i)
            unregister?(dev, contactCallback)
            _ = stopDevice?(dev)
        }
        devices = nil
    }

    /// Restarts if a trackpad was connected or disconnected.
    func refreshIfDevicesChanged() {
        guard let createList, let list = createList()?.takeRetainedValue() else { return }
        if CFArrayGetCount(list) != deviceCount { start() }
    }

    // MARK: Mouse-event hints (from the event tap thread)

    func noteMouseDown() {
        lock.lock(); lastMouseDown = ProcessInfo.processInfo.systemUptime; lock.unlock()
    }

    /// True right after a recognised tap — used to swallow the right-click macOS
    /// generates for two-finger taps when "Secondary click" is enabled.
    func tappedRecently(within seconds: TimeInterval = 0.35) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastTap < seconds
    }

    // MARK: Frames (MultitouchSupport thread)

    fileprivate func handleFrame(_ raw: UnsafeMutableRawPointer?, _ count: Int) {
        guard Settings.enabled, Settings.twoFingerTap else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var touching: [(Int32, MTPoint)] = []
        if let raw, count > 0 {
            let touches = raw.assumingMemoryBound(to: MTTouch.self)
            for i in 0..<count {
                let t = touches[i]
                // 3 hover, 4 make-touch, 5 touching, 6 break-touch
                if t.state >= 3 && t.state <= 5 { touching.append((t.identifier, t.normalized.pos)) }
            }
        }

        lock.lock()
        if !loggedFirstFrame && !touching.isEmpty {
            loggedFirstFrame = true
            Log.write("touch frames are arriving")
        }
        if !touching.isEmpty {
            if !active {
                active = true
                sessionStart = now
                maxFingers = 0
                origins = [:]
                travel = 0
            }
            maxFingers = max(maxFingers, touching.count)
            for (id, p) in touching {
                if let o = origins[id] {
                    travel = max(travel, hypot(p.x - o.x, p.y - o.y))
                } else {
                    origins[id] = p
                }
            }
            lock.unlock()
            return
        }

        guard active else { lock.unlock(); return }
        active = false
        let duration = now - sessionStart
        let physicalClick = lastMouseDown > sessionStart && now - lastMouseDown > clickGrace
        let isTap = maxFingers == 2 && duration < maxTapDuration && travel < maxTravel && !physicalClick
        if isTap { lastTap = now }
        lock.unlock()
        if maxFingers == 2 {
            Log.write(String(format: "two-finger touch: %.0f ms, travel %.3f, physical click %@ → %@",
                             duration * 1000, travel, physicalClick ? "yes" : "no", isTap ? "TAP" : "ignored"))
        }

        if isTap {
            DispatchQueue.main.async { [weak self] in self?.onTap?() }
        }
    }
}
