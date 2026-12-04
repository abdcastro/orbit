import AppKit
import SwiftUI
import ServiceManagement
import ApplicationServices

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: StatusController?
    private var onboarding: OnboardingController?
    private var trustTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Settings.registerDefaults()
        let args = CommandLine.arguments

        if let i = args.firstIndex(of: "--render-icon"), args.count > i + 2 {
            let r = ImageRenderer(content: HaloIcon(name: args[i + 1], size: 40).foregroundStyle(.white)
                .frame(width: 80, height: 80).background(Color(white: 0.2)))
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 2]))
            }
            exit(0)
        }
        if let i = args.firstIndex(of: "--test-undo"), args.count > i + 3 {
            UndoCheck.run(audio: URL(fileURLWithPath: args[i + 1]), video: URL(fileURLWithPath: args[i + 2]),
                          image: URL(fileURLWithPath: args[i + 3]))
            return
        }
        if let i = args.firstIndex(of: "--check-layout"), args.count > i + 1 {
            LayoutCheck.run(outDir: URL(fileURLWithPath: args[i + 1]), files: args[(i + 2)...].map { URL(fileURLWithPath: $0) })
            exit(0)
        }
        if let i = args.firstIndex(of: "--export-logo"), args.count > i + 1 {
            do { try LogoArt.exportMono(to: URL(fileURLWithPath: args[i + 1])); exit(0) }
            catch { print(error); exit(1) }
        }
        if let i = args.firstIndex(of: "--make-icon"), args.count > i + 1 {
            do { try LogoArt.writeIconset(to: URL(fileURLWithPath: args[i + 1])); exit(0) }
            catch { print(error); exit(1) }
        }
        if let i = args.firstIndex(of: "--menubar-png"), args.count > i + 1 {
            let img = LogoArt.menuBarImage()
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 176, pixelsHigh: 144, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = img.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.white.setFill(); NSRect(origin: .zero, size: img.size).fill()
            img.draw(in: NSRect(origin: .zero, size: img.size))
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if args.contains("--onboarding") {
            NSApp.setActivationPolicy(.regular)
            showOnboarding()
            NSApp.activate(ignoringOtherApps: true)
            if let w = NSApp.windows.first(where: \.isVisible) { print("window", w.windowNumber); fflush(stdout) }
            return
        }
        if let i = args.firstIndex(of: "--test-convert"), args.count > i + 3 {
            DevTools.testConvert(src: args[i + 1], format: args[i + 2], outDir: args[i + 3])
            return
        }
        if let i = args.firstIndex(of: "--test-shrink"), args.count > i + 3 {
            DevTools.testShrink(src: args[i + 1], mb: Double(args[i + 2]) ?? 1, outDir: args[i + 3])
            return
        }
        if let i = args.firstIndex(of: "--test-edit"), args.count > i + 4 {
            DevTools.testEdit(op: args[i + 1], src: args[i + 2], outDir: args[i + 3], arg: args[i + 4])
            return
        }
        if let i = args.firstIndex(of: "--options") {
            let urls = args[(i + 1)...].map { URL(fileURLWithPath: $0) }
            let (c, rings) = ActionCatalog.rings(forMany: urls)
            print(c.rawValue, rings.isEmpty ? "→ context menu" : rings.map { $0.actions.map(\.id).joined(separator: " ") }.joined(separator: " | "))
            exit(0)
        }
        if let i = args.firstIndex(of: "--demo-many"), args.count > i + 1 {
            let urls = args[i + 1].split(separator: ",").map { URL(fileURLWithPath: String($0)) }
            if args.contains("--regular") { NSApp.setActivationPolicy(.regular) }
            let (c, rings) = ActionCatalog.rings(forMany: urls)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let p = CGPoint(x: NSScreen.main!.frame.midX, y: NSScreen.main!.frame.height / 2)
                OverlayController.shared.present(fileURLs: urls, category: c, rings: rings, quartzAnchor: p)
            }
            if let j = args.firstIndex(of: "--choose"), args.count > j + 1 {
                let id = args[j + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    if let m = OverlayController.shared.model, let a = m.placed.first(where: { $0.id == id }) { m.choose(a.action) }
                }
            }
            if args.contains("--then-undo") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { OverlayController.shared.undoLastConversion() }
            }
            return
        }
        if let i = args.firstIndex(of: "--demo"), args.count > i + 1 {
            DevTools.demo(path: args[i + 1], args: args)
            return
        }

        // Another copy is already running (say, one from the disk image and one from Applications):
        // ask it to show its window, and quit.
        let me = NSRunningApplication.current
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "mx.astraea.orbit")
            .contains(where: { $0.processIdentifier != me.processIdentifier }) {
            DistributedNotificationCenter.default().postNotificationName(Self.showWindow, object: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(forName: Self.showWindow, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.showOnboarding() }
        }

        MediaCapabilities.warmUp()
        Settings.applyLaunchAtLoginDefault()
        status = StatusController()
        status?.onShowPermissions = { [weak self] in self?.showOnboarding() }
        ClickMonitor.shared.onTrigger = { hit, secondary in Trigger.handle(hit, secondary: secondary) }
        ClickMonitor.shared.onUndo = { OverlayController.shared.undoLastConversion() }
        let updateFront = { (app: NSRunningApplication?) in
            ClickMonitor.shared.finderFrontmost.value = app?.bundleIdentifier == FinderBridge.finderBundleID
        }
        updateFront(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { note in
            updateFront(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
        TouchTapDetector.shared.onTap = { Trigger.handleTwoFingerTap() }
        TouchTapDetector.shared.start()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { TouchTapDetector.shared.start() }
        }

        // The permissions window opens the first time Orbit runs, whenever a permission is missing,
        // and each time Orbit is opened again while it's running (see applicationShouldHandleReopen).
        let firstRun = !UserDefaults.standard.bool(forKey: "shownPermissions")
        UserDefaults.standard.set(true, forKey: "shownPermissions")
        if AXIsProcessTrusted() {
            ClickMonitor.shared.start()
            if firstRun { showOnboarding() }
            Permissions.checkAutomation { granted in
                if !granted { self.showOnboarding() }
            }
        } else {
            showOnboarding()
        }
        watchTrust()
    }

    static let showWindow = Notification.Name("mx.astraea.orbit.show-permissions")

    /// Opening Orbit again (Finder, Launchpad, Spotlight) while it runs in the menu bar shows its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showOnboarding()
        return false
    }

    private func watchTrust() {
        var ticks = 0
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                ticks += 1
                if ticks % 20 == 0 { TouchTapDetector.shared.refreshIfDevicesChanged() }
                let trusted = AXIsProcessTrusted()
                if trusted && !ClickMonitor.shared.isRunning { ClickMonitor.shared.start() }
                self.status?.refresh()
                self.onboarding?.state.accessibility = trusted
            }
        }
    }

    func showOnboarding() {
        if onboarding == nil { onboarding = OnboardingController() }
        onboarding?.show()
    }
}

// MARK: - Trigger flow

@MainActor
enum Trigger {
    /// A two-finger tap on the trackpad: open Halo for whatever Finder item is under the pointer.
    static func handleTwoFingerTap() {
        if OverlayController.shared.isShowing {
            OverlayController.shared.dismiss("two-finger tap")
            return
        }
        guard Settings.enabled, AXIsProcessTrusted(), let location = CGEvent(source: nil)?.location else { return }
        DispatchQueue.global(qos: .userInteractive).async {
            let hit = FinderBridge.hitTest(location)
            Log.write("two-finger tap at \(location) → \(hit == nil ? "no item" : "item")")
            guard let hit else { return }
            DispatchQueue.main.async { handle(hit, secondary: false) }
        }
    }

    static func handle(_ hit: FinderHit, secondary: Bool) {
        let anchor: CGPoint = {
            if let f = hit.iconFrame { return CGPoint(x: f.midX, y: f.midY) }
            return hit.point
        }()
        if let url = hit.directURL, FileManager.default.fileExists(atPath: url.path) {
            present(url, anchor: anchor, hit: hit)
            return
        }
        // Select the item exactly like a click would, then ask Finder what's selected.
        FinderBridge.postClick(at: hit.point)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
            let urls = FinderBridge.selection()
            Log.write("selection after click: \(urls.map(\.path))")
            if let url = urls.first {
                present(url, anchor: anchor, hit: hit)
            } else if secondary {
                // Not a file after all: give Finder its normal context menu back.
                FinderBridge.postClick(at: hit.point, button: .right)
            }
        }
    }
}

extension Trigger {
    /// Supported files get the halo; anything else (apps, disk images, niche formats)
    /// gets Finder's own context menu, as if it had been right-clicked.
    static func present(_ url: URL, anchor: CGPoint, hit: FinderHit) {
        // If the clicked item is part of a multi-selection, act on the whole selection.
        var urls = [url]
        let selection = FinderBridge.selection()
        let clicked = url.standardizedFileURL.path
        if selection.count > 1, selection.contains(where: { $0.standardizedFileURL.path == clicked }) {
            urls = selection
        }
        let (category, rings) = ActionCatalog.rings(forMany: urls)
        if rings.isEmpty {
            Log.write("no shared options for \(urls.count) item(s) [\(category.rawValue)] → context menu")
            FinderBridge.postClick(at: hit.point, button: .right)
            return
        }
        // A spot on the icon itself (not its name, where a click on a selected item starts a slow rename).
        let itemPoint: CGPoint = {
            guard let f = hit.iconFrame else { return hit.point }
            return CGPoint(x: f.midX, y: f.minY + min(f.height * 0.3, 40))
        }()
        OverlayController.shared.present(fileURLs: urls, category: category, rings: rings, quartzAnchor: anchor, itemPoint: itemPoint)
    }
}

// MARK: - Permissions

enum Permissions {
    /// Checks (and optionally asks for) permission to send Apple Events to Finder.
    static func checkAutomation(ask: Bool = false, _ done: @escaping @MainActor (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let target = NSAppleEventDescriptor(bundleIdentifier: FinderBridge.finderBundleID)
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, AEEventClass(typeWildCard),
                                                               AEEventID(typeWildCard), ask)
            DispatchQueue.main.async { done(status == noErr) }
        }
    }

    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Menu bar

@MainActor
final class StatusController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    var onShowPermissions: (() -> Void)?

    override init() {
        super.init()
        if let button = item.button {
            button.image = LogoArt.menuBarImage()
        }
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        refresh()
    }

    func refresh() {
        item.button?.appearsDisabled = !Settings.enabled || !AXIsProcessTrusted()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let trusted = AXIsProcessTrusted()
        let header = NSMenuItem(title: trusted ? (Settings.enabled ? "Astraea Orbit is running" : "Astraea Orbit is paused")
                                               : "Astraea Orbit needs Accessibility access", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        menu.addItem(toggle("Enabled", Settings.enabled, #selector(toggleEnabled)))
        menu.addItem(toggle("Middle Click", Settings.middleClick, #selector(toggleMiddle)))
        menu.addItem(toggle("Two-Finger Tap on Trackpad", Settings.twoFingerTap, #selector(toggleTap)))
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Glass"))
        menu.addItem(glassSliderItem())
        menu.addItem(.sectionHeader(title: "Appearance"))
        for (look, title) in [(Settings.Appearance.light, "Light"), (.dark, "Dark")] {
            let i = NSMenuItem(title: title, action: #selector(pickAppearance(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = look.rawValue
            i.state = Settings.appearance == look ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())

        let undo = NSMenuItem(title: "Undo Last Conversion", action: #selector(undoLast), keyEquivalent: "")
        undo.target = self
        undo.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
        undo.isEnabled = UndoStore.shared.last != nil && !ToolWindows.anyOpen.value
        menu.addItem(undo)
        menu.addItem(.separator())
        menu.addItem(toggle("Launch at Login", SMAppService.mainApp.status == .enabled, #selector(toggleLogin)))
        menu.addItem(withTitle: "Permissions…", action: #selector(showPermissions), keyEquivalent: "").target = self
        if Self.acknowledgements != nil {
            menu.addItem(withTitle: "Acknowledgements…", action: #selector(showAcknowledgements), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Astraea Orbit", action: #selector(quit), keyEquivalent: "q").target = self
    }

    /// The licenses of ffmpeg and the libraries inside it, opened in the text editor.
    private static var acknowledgements: URL? { Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt") }
    @objc private func showAcknowledgements() {
        if let url = Self.acknowledgements { NSWorkspace.shared.open(url) }
    }

    private func toggle(_ title: String, _ on: Bool, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.state = on ? .on : .off
        i.target = self
        return i
    }

    /// "Clear ──●── Frosted": how see-through the halo's glass is.
    private func glassSliderItem() -> NSMenuItem {
        let width: CGFloat = 270
        let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        let clear = NSTextField(labelWithString: "Clear")
        let frosted = NSTextField(labelWithString: "Frosted")
        for l in [clear, frosted] {
            l.font = .systemFont(ofSize: 11)
            l.textColor = .secondaryLabelColor
            l.sizeToFit()
            view.addSubview(l)
        }
        clear.frame.origin = NSPoint(x: 14, y: (30 - clear.frame.height) / 2)
        frosted.frame.origin = NSPoint(x: width - 14 - frosted.frame.width, y: (30 - frosted.frame.height) / 2)
        let slider = NSSlider(value: Settings.glassStrength, minValue: 0, maxValue: 1,
                              target: self, action: #selector(glassChanged(_:)))
        slider.controlSize = .small
        slider.isContinuous = true
        let x = clear.frame.maxX + 8
        slider.frame = NSRect(x: x, y: 5, width: frosted.frame.minX - 8 - x, height: 20)
        view.addSubview(slider)
        let item = NSMenuItem()
        item.view = view
        return item
    }

    @objc private func glassChanged(_ sender: NSSlider) {
        // Snap to the ends so "fully clear" and "as before" are easy to hit exactly.
        var v = sender.doubleValue
        if v < 0.03 { v = 0 } else if v > 0.97 { v = 1 }
        Settings.glassStrength = v
    }

    @objc private func pickAppearance(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let look = Settings.Appearance(rawValue: raw) else { return }
        Settings.appearance = look
    }

    @objc private func toggleEnabled() { Settings.enabled.toggle(); refresh() }
    @objc private func toggleMiddle() { Settings.middleClick.toggle() }
    @objc private func toggleTap() { Settings.twoFingerTap.toggle() }
    @objc private func showPermissions() { onShowPermissions?() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func undoLast() { OverlayController.shared.undoLastConversion() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = error.localizedDescription + "\n\nTip: move Astraea Orbit to your Applications folder first."
            NSApp.activate()
            alert.runModal()
        }
    }
}

// MARK: - Developer tools (used for testing builds)

@MainActor
enum DevTools {
    static func testConvert(src: String, format: String, outDir: String) {
        let url = URL(fileURLWithPath: src)
        let (_, rings) = ActionCatalog.rings(for: url)
        let formats = rings.flatMap(\.actions).compactMap { a -> TargetFormat? in
            if case .convert(let f) = a.kind { return f }
            return nil
        }
        guard let f = formats.first(where: { $0.id == format }) else {
            print("FAIL no format \(format); available: \(formats.map(\.id))")
            exit(2)
        }
        let out = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        Task.detached {
            do {
                let start = Date()
                let r = try await ConversionEngine.produce(url, to: f, outDir: out, progress: { _ in })
                print("OK \(r.path) \(String(format: "%.2fs", Date().timeIntervalSince(start)))")
                exit(0)
            } catch {
                print("FAIL \(error.localizedDescription)")
                exit(1)
            }
        }
    }

    /// Headless crop / cut. arg: "x,y,w,h" (normalised) for crops, "a-b,c-d" seconds for cut,
    /// "pages:0,2;crop:x,y,w,h" for PDFs, "peaks" ignored.
    static func testEdit(op: String, src: String, outDir: String, arg: String) {
        let url = URL(fileURLWithPath: src)
        let dir = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: out)
        @Sendable func rect(_ s: String) -> CGRect {
            let v = s.split(separator: ",").compactMap { Double($0) }
            return CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
        }
        Task.detached {
            let start = Date()
            do {
                switch op {
                case "cut":
                    let ranges = arg.split(separator: ",").map { r -> ClosedRange<Double> in
                        let p = r.split(separator: "-").compactMap { Double($0) }
                        return p[0]...p[1]
                    }
                    try await MediaEditor.cut(url, keep: ranges, out: out, progress: { _ in })
                case "cropimg": try await MediaEditor.cropImage(url, rect: rect(arg), out: out)
                case "cropvideo":
                    guard let size = await MediaEditor.displaySize(of: url) else { print("FAIL size"); exit(1) }
                    let px = MediaEditor.pixelRect(rect(arg), width: Int(size.width), height: Int(size.height), even: true)
                    try await MediaEditor.cropVideo(url, rect: px, out: out, progress: { _ in })
                case "pdf":
                    let parts = arg.split(separator: ";")
                    let pages = parts[0].dropFirst(6).split(separator: ",").compactMap { Int($0) }
                    let c = parts.count > 1 ? rect(String(parts[1].dropFirst(5))) : CGRect(x: 0, y: 0, width: 1, height: 1)
                    try MediaEditor.editPDF(url, pages: pages.map { MediaEditor.PageEdit(index: $0, crop: c) }, out: out)
                case "peaks":
                    let p = try await MediaEditor.peaks(url, perSecond: 100)
                    print("PEAKS \(p.count) max \(p.max() ?? 0)")
                    exit(0)
                case "playable":
                    let u = try await MediaEditor.playableURL(for: url, isVideo: FileCategory.of(url) == .video)
                    print("PLAYABLE \(u.path)")
                    exit(0)
                default: print("FAIL op"); exit(2)
                }
                print("OK \(SizeCompressor.fileSize(out)) bytes \(String(format: "%.1fs", Date().timeIntervalSince(start)))")
                exit(0)
            } catch {
                print("FAIL \(error.localizedDescription)")
                exit(1)
            }
        }
    }

    /// Headless "compress to size": prints the range and the resulting size.
    static func testShrink(src: String, mb: Double, outDir: String) {
        let url = URL(fileURLWithPath: src)
        let out = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        Task.detached {
            guard let r = SizeCompressor.range(for: url) else { print("NORANGE"); exit(3) }
            print("RANGE \(r.minimum) … \(r.original)")
            let target = Int64(mb * 1_000_000)
            let work = out.appendingPathComponent("work-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let dest = out.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            let start = Date()
            do {
                try await SizeCompressor.compress(url, to: target, out: dest, work: work, progress: { _ in })
                try? FileManager.default.removeItem(at: work)
                let size = SizeCompressor.fileSize(dest)
                print("OK \(size) bytes (target \(target), \(size <= target ? "fits" : "OVER")) \(String(format: "%.1fs", Date().timeIntervalSince(start)))")
                exit(0)
            } catch {
                print("FAIL \(error.localizedDescription)")
                exit(1)
            }
        }
    }

    static func demo(path: String, args: [String]) {
        let url = URL(fileURLWithPath: path)
        if args.contains("--regular") { NSApp.setActivationPolicy(.regular) }
        guard let screen = NSScreen.main else { return }
        var p = CGPoint(x: screen.frame.midX, y: screen.frame.height / 2)
        if let i = args.firstIndex(of: "--at"), args.count > i + 2,
           let x = Double(args[i + 1]), let y = Double(args[i + 2]) { p = CGPoint(x: x, y: y) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            // --hit: go through the real Finder hit test at --at, as a middle click would.
            if args.contains("--hit") {
                guard let hit = FinderBridge.hitTest(p) else { print("no Finder item at \(p)"); return }
                Trigger.handle(hit, secondary: false)
            } else {
                OverlayController.shared.present(fileURL: url, quartzAnchor: p)
            }
        }
        if let i = args.firstIndex(of: "--choose"), args.count > i + 1 {
            let id = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard let model = OverlayController.shared.model,
                      let p = model.placed.first(where: { $0.id == id }) else { print("no action \(id)"); return }
                model.choose(p.action)
            }
            // --then-undo: reopen on the converted file and press its undo bubble.
            if args.contains("--then-undo") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    guard let r = UndoStore.shared.last else { print("nothing to undo"); return }
                    print("rings for output include undo:", ActionCatalog.rings(for: r.output).1.first?.actions.first?.id ?? "-")
                    OverlayController.shared.present(fileURL: r.output, quartzAnchor: p)
                    let delay: Double = args.contains("--slow") ? 6 : 1.2
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        if let m = OverlayController.shared.model, let u = m.placed.first(where: { $0.id == "undo" }) { m.choose(u.action) }
                    }
                }
            }
        }
        if let i = args.firstIndex(of: "--hover"), args.count > i + 1, let n = Int(args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                OverlayController.shared.debugHover(n)
            }
        }
    }
}

extension OverlayController {
    func debugHover(_ n: Int) {
        for _ in 0...n { model?.moveHover(1) }
    }
}
