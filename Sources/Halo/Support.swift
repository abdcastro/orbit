import AppKit
import ServiceManagement
import Synchronization

// MARK: - Settings

enum Settings {
    private static let d = UserDefaults.standard

    static func registerDefaults() {
        d.register(defaults: [
            "enabled": true,
            "middleClick": true,
            "twoFingerTap": true,
            "debugLog": true,
            "glassStrength": 0.4,
            "appearance": "dark",
        ])
    }

    static var enabled: Bool {
        get { d.bool(forKey: "enabled") }
        set { d.set(newValue, forKey: "enabled") }
    }
    static var middleClick: Bool {
        get { d.bool(forKey: "middleClick") }
        set { d.set(newValue, forKey: "middleClick") }
    }
    static var twoFingerTap: Bool {
        get { d.bool(forKey: "twoFingerTap") }
        set { d.set(newValue, forKey: "twoFingerTap") }
    }
    static var debugLog: Bool { d.bool(forKey: "debugLog") }

    /// 0 = Apple's fully clear glass … 1 = the regular frosted glass.
    static var glassStrength: Double {
        get { min(1, max(0, d.double(forKey: "glassStrength"))) }
        set { d.set(min(1, max(0, newValue)), forKey: "glassStrength") }
    }

    enum Appearance: String, CaseIterable { case light, dark }
    /// Dark unless Light was picked (an old "system" choice reads as dark).
    static var appearance: Appearance {
        get { Appearance(rawValue: d.string(forKey: "appearance") ?? "") ?? .dark }
        set { d.set(newValue.rawValue, forKey: "appearance") }
    }

    /// Launch at Login starts on: the first run from the Applications folder turns it on once.
    /// After that it is whatever the menu says.
    @MainActor static func applyLaunchAtLoginDefault() {
        guard !d.bool(forKey: "loginDefaultApplied"),
              Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        d.set(true, forKey: "loginDefaultApplied")
        if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() }
    }

    /// The appearance Halo's panels use.
    static var nsAppearance: NSAppearance {
        switch appearance {
        case .light: return NSAppearance(named: .aqua)!
        case .dark: return NSAppearance(named: .darkAqua)!
        }
    }
}

// MARK: - Logging

enum Log {
    private static let queue = DispatchQueue(label: "halo.log")
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Astraea Orbit.log")
    }()

    static func write(_ message: @autoclosure () -> String) {
        guard Settings.debugLog else { return }
        let line = "\(Date().formatted(.iso8601)) \(message())\n"
        queue.async {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int, size > 1_000_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}

// MARK: - Thread-safe flag

final class AtomicFlag: @unchecked Sendable {
    private let storage = Atomic<Bool>(false)
    var value: Bool {
        get { storage.load(ordering: .relaxed) }
        set { storage.store(newValue, ordering: .relaxed) }
    }
}

// MARK: - Geometry

enum Geometry {
    /// Converts a Quartz global point (top-left origin of the primary display) to AppKit global coordinates.
    static func appKitPoint(fromQuartz p: CGPoint) -> NSPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSPoint(x: p.x, y: primaryHeight - p.y)
    }

    static func screen(containing p: NSPoint) -> NSScreen? {
        NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }) ?? NSScreen.main
    }
}

// MARK: - Errors

struct HaloError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - File helpers

enum FileNaming {
    /// Returns `dir/base.ext`, or `dir/base 2.ext`, `dir/base 3.ext`… if taken.
    static func unique(in dir: URL, base: String, ext: String) -> URL {
        let fm = FileManager.default
        func make(_ name: String) -> URL {
            ext.isEmpty ? dir.appendingPathComponent(name, isDirectory: true)
                        : dir.appendingPathComponent(name).appendingPathExtension(ext)
        }
        var candidate = make(base)
        var i = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = make("\(base) \(i)")
            i += 1
        }
        return candidate
    }
}
