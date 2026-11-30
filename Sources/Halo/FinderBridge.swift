import AppKit
import ApplicationServices

struct FinderHit {
    /// Quartz global coordinates (top-left origin).
    let point: CGPoint
    /// File URL straight from Accessibility, when Finder exposes one.
    let directURL: URL?
    /// Frame of the icon under the pointer, Quartz global coordinates.
    let iconFrame: CGRect?
}

enum FinderBridge {
    static let finderBundleID = "com.apple.finder"

    static let systemWide: AXUIElement = {
        let e = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(e, 0.25)
        return e
    }()

    static var finderPID: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: finderBundleID).first?.processIdentifier
    }

    // MARK: AX helpers

    private static func value(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v
    }

    private static func string(_ el: AXUIElement, _ attr: String) -> String {
        (value(el, attr) as? String) ?? ""
    }

    private static func parent(_ el: AXUIElement) -> AXUIElement? {
        guard let v = value(el, kAXParentAttribute) else { return nil }
        return (v as! AXUIElement)
    }

    private static func url(_ el: AXUIElement) -> URL? {
        guard let v = value(el, kAXURLAttribute) else { return nil }
        if let u = v as? URL, u.isFileURL { return u }
        if let s = v as? String, let u = URL(string: s), u.isFileURL { return u }
        return nil
    }

    private static func frame(_ el: AXUIElement) -> CGRect? {
        guard let pv = value(el, kAXPositionAttribute), let sv = value(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    // MARK: Hit testing (runs on the event-tap thread; must be quick)

    private static let rejectLeafRoles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXScrollBar",
        "AXValueIndicator", "AXIncrementor", "AXDisclosureTriangle", "AXSplitter", "AXSearchField", "AXTabGroup",
        "AXComboBox", "AXLink", "AXMenuBarItem",
    ]
    private static let rejectAncestorRoles: Set<String> = ["AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem", "AXSheet"]
    private static let emptySpaceRoles: Set<String> = [
        "AXScrollArea", "AXList", "AXOutline", "AXBrowser", "AXWindow", "AXSplitGroup", "AXTable",
        "AXLayoutArea", "AXApplication", "AXUnknown", "",
    ]
    private static let rejectWords = ["sidebar", "toolbar", "tab bar", "path bar", "pathbar", "status bar", "preview", "search"]

    /// Returns a hit if the pointer is over something in Finder that looks like a file or folder.
    static func hitTest(_ p: CGPoint) -> FinderHit? {
        guard let fpid = finderPID else { return nil }
        var ref: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(p.x), Float(p.y), &ref) == .success,
              let leaf = ref else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(leaf, &pid)
        guard pid == fpid else { return nil }

        let leafRole = string(leaf, kAXRoleAttribute)
        var chain: [String] = []
        var foundURL: URL?
        var iconFrame: CGRect?
        var current: AXUIElement? = leaf
        var depth = 0
        var leafLooksLikeItem = false

        while let el = current, depth < 14 {
            let role = string(el, kAXRoleAttribute)
            let sub = string(el, kAXSubroleAttribute)
            let desc = string(el, kAXDescriptionAttribute)
            let ident = string(el, kAXIdentifierAttribute)
            let title = string(el, kAXTitleAttribute)
            chain.append("\(role)/\(sub) id=\(ident) desc=\(desc) title=\(title)")

            if depth == 0 && rejectLeafRoles.contains(role) { return log(chain, "reject leaf role") }
            if rejectAncestorRoles.contains(role) { return log(chain, "reject ancestor \(role)") }
            let words = (desc + " " + ident).lowercased()
            if rejectWords.contains(where: { words.contains($0) }) { return log(chain, "reject words") }

            if foundURL == nil, depth < 5, let u = url(el) {
                foundURL = u
                if let f = frame(el), f.width < 400, f.height < 400 { iconFrame = f }
            }
            if depth < 3 && ["AXImage", "AXCell", "AXRow", "AXTextField", "AXStaticText"].contains(role) {
                leafLooksLikeItem = true
                if iconFrame == nil, role == "AXImage", let f = frame(el), f.width < 400, f.height < 400 { iconFrame = f }
            }
            if depth == 0 && role == "AXGroup" && !(title.isEmpty && desc.isEmpty) { leafLooksLikeItem = true }
            if role == "AXWindow" || role == "AXApplication" { break }
            current = parent(el)
            depth += 1
        }

        // A URL that points at the window's own folder means we're on empty space.
        if foundURL == nil && !leafLooksLikeItem && emptySpaceRoles.contains(leafRole) {
            return log(chain, "empty space")
        }
        if foundURL == nil && !leafLooksLikeItem && leafRole == "AXGroup" {
            return log(chain, "untitled group")
        }
        _ = log(chain, "accept url=\(foundURL?.path ?? "-")")
        return FinderHit(point: p, directURL: foundURL, iconFrame: iconFrame)
    }

    private static func log(_ chain: [String], _ verdict: String) -> FinderHit? {
        Log.write("hit \(verdict)\n    " + chain.joined(separator: "\n    "))
        return nil
    }

    // MARK: Synthetic input

    static func postClick(at p: CGPoint, button: CGMouseButton = .left) {
        let types: (CGEventType, CGEventType) = button == .left ? (.leftMouseDown, .leftMouseUp) : (.rightMouseDown, .rightMouseUp)
        let src = CGEventSource(stateID: .hidSystemState)
        for t in [types.0, types.1] {
            guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: button) else { continue }
            e.setIntegerValueField(.mouseEventClickState, value: 1)
            e.setIntegerValueField(.eventSourceUserData, value: ClickMonitor.marker)
            e.flags = []
            e.post(tap: .cghidEventTap)
        }
    }

    static func postKey(_ keyCode: CGKeyCode) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: down) else { continue }
            e.setIntegerValueField(.eventSourceUserData, value: ClickMonitor.marker)
            e.flags = []
            e.post(tap: .cghidEventTap)
        }
    }

    // MARK: AppleScript

    private static var compiled: [String: NSAppleScript] = [:]

    @discardableResult
    static func runScript(_ source: String) -> String? {
        let script: NSAppleScript
        if let s = compiled[source] { script = s } else {
            guard let s = NSAppleScript(source: source) else { return nil }
            var err: NSDictionary?
            s.compileAndReturnError(&err)
            compiled[source] = s
            script = s
        }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        if let err { Log.write("AppleScript error: \(err)"); return nil }
        return result.stringValue
    }

    static func selection() -> [URL] {
        let out = runScript("""
        tell application "Finder"
            set out to ""
            try
                set sel to selection as alias list
                repeat with i in sel
                    set out to out & POSIX path of i & linefeed
                end repeat
            end try
            return out
        end tell
        """) ?? ""
        return out.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
    }

    /// Runs a one-off script (not cached) and returns its result, or nil if it failed.
    @discardableResult
    static func runOnce(_ source: String) -> NSAppleEventDescriptor? {
        guard let script = NSAppleScript(source: source) else { return nil }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        return err == nil ? result : nil
    }

    // MARK: Icon positions (icon view / Desktop)

    /// Items in ~/Desktop are laid out on the Desktop surface, which Finder tracks separately
    /// ("desktop position") from the Desktop folder's own window ("position").
    private static func positionProperty(for url: URL) -> String {
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").standardizedFileURL.path
        return url.deletingLastPathComponent().standardizedFileURL.path == desktop ? "desktop position" : "position"
    }

    /// Where Finder shows this item in icon view (or on the Desktop).
    static func iconPosition(of url: URL) -> CGPoint? {
        let prop = positionProperty(for: url)
        guard let d = runOnce("tell application \"Finder\" to get \(prop) of (POSIX file \(applescriptString(url.path)) as alias)"),
              d.numberOfItems == 2,
              let x = d.atIndex(1)?.int32Value, let y = d.atIndex(2)?.int32Value,
              !(x == -1 && y == -1) else { // (-1, -1) means "not placed"; writing it back makes Finder auto-place
            Log.write("no icon \(prop) for \(url.lastPathComponent)")
            return nil
        }
        return CGPoint(x: Int(x), y: Int(y))
    }

    /// Puts a (possibly brand new) item at `position`. Finder may not know about the file for a
    /// moment, so this retries briefly.
    static func setIconPosition(of url: URL, to position: CGPoint, attempt: Int = 0) {
        let dir = url.deletingLastPathComponent().path
        let prop = positionProperty(for: url)
        let ok = runOnce("""
        tell application "Finder"
            try
                update (POSIX file \(applescriptString(dir)) as alias)
            end try
            set \(prop) of (POSIX file \(applescriptString(url.path)) as alias) to {\(Int(position.x)), \(Int(position.y))}
        end tell
        """) != nil
        if ok {
            Log.write("restored icon \(prop) \(position) for \(url.lastPathComponent)")
        } else if attempt < 12 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                setIconPosition(of: url, to: position, attempt: attempt + 1)
            }
        } else {
            Log.write("couldn't set icon \(prop) for \(url.lastPathComponent)")
        }
    }

    static func applescriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func select(_ url: URL) {
        runScript("tell application \"Finder\" to select (POSIX file \(applescriptString(url.path)) as alias)")
    }

    /// Starts Finder's own inline rename on the item, exactly like pressing Return.
    /// With `point` (where the item is on screen) the item is selected by clicking it in place,
    /// so a Desktop item is renamed right on the Desktop. AppleScript's `select` would instead
    /// reveal it in a Finder window.
    static func beginRename(_ url: URL, at point: CGPoint? = nil) {
        Log.write("rename \(url.lastPathComponent) at \(point.map { "\($0)" } ?? "-")")
        if let point {
            // Give the window server a beat to drop the overlay so the click reaches Finder.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                postClick(at: point)      // selects it where it is and makes that surface key
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    postKey(36) // Return
                }
            }
            return
        }
        let selected = selection().map { $0.standardizedFileURL.path }
        if selected != [url.standardizedFileURL.path] { select(url) }
        NSRunningApplication.runningApplications(withBundleIdentifier: finderBundleID).first?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            postKey(36) // Return
        }
    }
}
