import AppKit

/// Developer check (`--test-undo <audio> <video> <image>`). Opens the tool windows and hands ⌘Z to the
/// key handler directly: no keystroke is posted to the system, so Finder never sees one.
@MainActor
enum UndoCheck {
    static func run(audio: URL, video: URL, image: URL) {
        NSApp.setActivationPolicy(.accessory)
        Task { await go(audio, video, image); exit(failures == 0 ? 0 : 1) }
    }

    private static var failures = 0
    private static var fileUndos = 0
    private static func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); fflush(stdout); if !ok { failures += 1 } }
    private static func wait(_ s: Double = 0.3) async { try? await Task.sleep(for: .seconds(s)) }

    /// ⌘Z as the event tap sees it. Returns whether Finder would have been spared it.
    @discardableResult
    private static func tap(_ flags: CGEventFlags = .maskCommand) async -> Bool {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 6, keyDown: true)!
        e.flags = flags
        let swallowed = ClickMonitor.shared.handle(type: .keyDown, event: e) == nil
        await wait()
        return swallowed
    }

    /// ⌘Z as it arrives in the window itself (in-process event queue only).
    private static func local(_ w: NSWindow, key: UInt16 = 6, chars: String = "z", flags: NSEvent.ModifierFlags = .command) async {
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                 isARepeat: false, keyCode: key)!
        NSApp.postEvent(e, atStart: false)
        await wait()
    }

    private static func panel() -> NSWindow { NSApp.windows.last { $0 is OverlayPanel && $0.isVisible }! }
    private static func find<T: NSView>(_ type: T.Type, in v: NSView?) -> T? {
        guard let v else { return nil }
        if let t = v as? T { return t }
        for s in v.subviews { if let t = find(type, in: s) { return t } }
        return nil
    }
    private static func mouse(_ v: NSView, _ kind: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: kind, location: v.convert(p, to: nil), modifierFlags: [], timestamp: 0,
                           windowNumber: v.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    private static func click(_ v: NSView, _ p: CGPoint) async {
        v.mouseDown(with: mouse(v, .leftMouseDown, p)); v.mouseUp(with: mouse(v, .leftMouseUp, p))
        await wait(0.1)
    }

    private static func go(_ audio: URL, _ video: URL, _ image: URL) async {
        let fm = FileManager.default
        let dir = audio.deletingLastPathComponent()
        let out = dir.appendingPathComponent("converted.txt"), old = dir.appendingPathComponent("kept-original.txt")
        try? "converted".write(to: out, atomically: true, encoding: .utf8)
        try? "original".write(to: old, atomically: true, encoding: .utf8)
        UndoStore.shared.push(.init(original: dir.appendingPathComponent("original.txt"), trashed: old, output: out,
                                    meta: FileMeta.capture(old), date: Date()))
        ClickMonitor.shared.onUndo = { fileUndos += 1 }
        ClickMonitor.shared.finderFrontmost.value = true
        let mid = NSPoint(x: NSScreen.main!.frame.midX, y: NSScreen.main!.frame.midY)

        await tap()
        check("no window: cmd-Z undoes the file change (control)", fileUndos == 1)

        for (name, url) in [("audio", audio), ("video", video)] {
            let m = AudioEditor.show(for: url, anchor: mid)
            for _ in 0..<60 where !m.ready { await wait(0.2) }
            await wait(0.6)
            check("\(name): editor loaded", m.ready)
            let p = panel()
            guard let w = find(WaveformView.self, in: p.contentView) else { check("\(name): waveform found", false); continue }
            let y = w.bounds.height * 0.8
            func at(_ f: CGFloat) -> CGPoint { CGPoint(x: w.bounds.width * f, y: y) }
            await click(w, at(0.3)); await click(w, at(0.6))
            check("\(name): two clicks split into 3 clips", m.clips.count == 3)
            let swallowed = await tap()
            check("\(name): cmd-Z takes back the last split", m.clips.count == 2 && swallowed)
            await tap(.init(rawValue: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlphaShift.rawValue))
            check("\(name): cmd-Z with Caps Lock takes back the first", m.clips.count == 1)
            await click(w, at(0.5)); await local(p)
            check("\(name): cmd-Z delivered to the window works too", m.clips.count == 1)
            await click(w, at(0.5)); await local(p, flags: [.command, .capsLock])
            check("\(name): same with Caps Lock", m.clips.count == 1)
            await click(w, at(0.5))
            m.toggleDelete(1); check("\(name): clip deleted", m.clips[1].deleted)
            await tap(); check("\(name): cmd-Z restores the deleted clip", m.clips.count == 2 && !m.clips[1].deleted)
            await click(w, CGPoint(x: 2, y: y))   // the trim handle, without moving it
            await tap(); check("\(name): an unmoved handle isn't a step", m.clips.count == 1)
            w.mouseDown(with: mouse(w, .leftMouseDown, CGPoint(x: 2, y: y)))
            w.mouseDragged(with: mouse(w, .leftMouseDragged, at(0.25))); w.mouseUp(with: mouse(w, .leftMouseUp, at(0.25)))
            check("\(name): trimmed", m.trimStart > 0.1)
            await tap(); check("\(name): cmd-Z takes back the trim", m.trimStart == 0)
            if m.isVideo {
                m.remember(); m.crop = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
                await tap(); check("video: cmd-Z takes back the picture crop", m.crop == CropModel.full)
            }
            await click(w, at(0.5)); w.mouseMoved(with: mouse(w, .mouseMoved, at(0.8)))
            check("\(name): pointer on clip 2", m.hoverClip == 1)
            await tap(); check("\(name): after undo the still pointer is on clip 1", m.hoverClip == 0)
            await click(w, at(0.5)); m.status = .working(nil)
            let spared = await tap(); check("\(name): nothing changes while saving", m.clips.count == 2 && spared)
            m.status = nil
            await tap(); check("\(name): back to the start", m.clips.count == 1)
            let empty = await tap(); check("\(name): nothing left: still no file undo", empty && fileUndos == 1)
            ClickMonitor.shared.finderFrontmost.value = false
            let other = await tap(); check("\(name): other apps keep their own cmd-Z", !other)
            ClickMonitor.shared.finderFrontmost.value = true
            OverlayController.shared.undoLastConversion(); await wait(0.6)
            check("\(name): file undo refused outright while open", fm.fileExists(atPath: out.path) && fm.fileExists(atPath: old.path))
            m.close?(); await wait(0.6)
        }

        let c = CropEditor.show(for: image, anchor: mid); await wait(1.5)
        c.remember(); c.crop = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
        c.remember()                                   // an edge clicked but not moved
        await tap(); check("crop: cmd-Z takes back the crop", c.crop == CropModel.full)
        c.close?(); await wait(0.6)

        let files = (1...3).map { dir.appendingPathComponent("m\($0).png") }
        for f in files { try? fm.removeItem(at: f); try? fm.copyItem(at: image, to: f) }
        let g = MergeEditor.show(for: files, anchor: mid); await wait(0.8)
        let order = g.items
        g.reverse(); g.remove(g.items[0].id); g.moveItem(g.items[0].id, by: 1)
        await tap(); await tap(); check("merge: cmd-Z restores the removed file", g.items.count == 3)
        await tap(); check("merge: and the order", g.items == order)
        g.sortByName(); await tap(); check("merge: re-sorting what's sorted isn't a step", g.items == order)
        g.close?(); await wait(0.6)

        BatchRename.show(for: files, anchor: mid); await wait(1.0)
        if let t = panel().firstResponder as? NSTextView {
            t.insertText("abc", replacementRange: t.selectedRange()); await wait()
            check("rename: typed", t.string == "abc")
            await tap(); check("rename: cmd-Z takes back typing", t.string != "abc")
        } else { check("rename: field focused", false) }
        await local(panel(), key: 53, chars: "\u{1b}", flags: []); await wait(0.6)

        SizePickerController.show(for: image, anchor: mid); await wait(1.0)
        let s = await tap(); check("compress: cmd-Z never reaches files", s && fileUndos == 1)
        await local(panel(), key: 53, chars: "\u{1b}", flags: []); await wait(0.8)

        check("all windows closed", !ToolWindows.anyOpen.value)
        await tap(); check("after closing, cmd-Z undoes file changes again", fileUndos == 2)
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
    }
}
