import AppKit
import ImageIO

/// Word files read through Apple's document reader lose their pictures. Quick Look's Office renderer
/// keeps them: `qlmanage -p -o` writes the preview out as HTML with each picture beside it, which reads
/// back in with the pictures as attachments.
enum OfficePreview {
    static let exts: Set<String> = ["docx", "doc", "docm", "dotx", "dot"]

    static func handles(_ url: URL) -> Bool { exts.contains(url.pathExtension.lowercased()) }

    /// The document as rich text with its pictures, or nil when Quick Look can't render it.
    static func load(_ url: URL, work: URL) -> NSAttributedString? {
        guard let html = render(url, into: work.appendingPathComponent("preview", isDirectory: true)) else { return nil }
        guard let source = try? String(contentsOf: html, encoding: .utf8),
              let text = try? NSAttributedString(url: html, options: [.documentType: NSAttributedString.DocumentType.html,
                                                                       .characterEncoding: String.Encoding.utf8.rawValue],
                                                 documentAttributes: nil),
              !text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAttachments(text)
        else { return nil }
        // Off the main thread the reader leaves placeholder icons and drops each picture's size,
        // so attach the picture files ourselves, in document order, at the size the document gave them.
        let pictures = images(in: source)
        let folder = html.deletingLastPathComponent()
        let out = NSMutableAttributedString(attributedString: text)
        var index = 0
        out.enumerateAttribute(.attachment, in: NSRange(location: 0, length: out.length)) { value, range, _ in
            guard value is NSTextAttachment else { return }
            defer { index += 1 }
            guard index < pictures.count,
                  let data = try? Data(contentsOf: folder.appendingPathComponent(pictures[index].src)) else { return }
            let a = NSTextAttachment(data: data, ofType: nil)
            if let size = pictures[index].size { a.bounds = CGRect(origin: .zero, size: size) }
            out.addAttribute(.attachment, value: a, range: range)
        }
        // Documents that don't name a font come back in Times; use the same font as Halo's other documents.
        if source.range(of: "font-family", options: .caseInsensitive) == nil {
            out.enumerateAttribute(.font, in: NSRange(location: 0, length: out.length)) { value, range, _ in
                guard let f = value as? NSFont else { return }
                let traits = f.fontDescriptor.symbolicTraits.intersection([.bold, .italic])
                let base = NSFont.systemFont(ofSize: f.pointSize)
                let font = NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits), size: f.pointSize) ?? base
                out.addAttribute(.font, value: font, range: range)
            }
            // Table cells were sized to fit the Times text; let them size themselves again.
            out.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: out.length)) { value, _, _ in
                for case let cell as NSTextTableBlock in (value as? NSParagraphStyle)?.textBlocks ?? [] {
                    cell.setValue(0, type: .absoluteValueType, for: .width)
                }
            }
        }
        Log.write("office preview: \(url.lastPathComponent), \(pictures.count) picture(s), \(index) placed")
        return out
    }

    private static func hasAttachments(_ s: NSAttributedString) -> Bool {
        var found = false
        s.enumerateAttribute(.attachment, in: NSRange(location: 0, length: s.length)) { v, _, stop in
            if v != nil { found = true; stop.pointee = true }
        }
        return found
    }

    /// Runs Quick Look's generator and returns the Preview.html it writes.
    private static func render(_ url: URL, into dir: URL) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        p.arguments = ["-p", "-o", dir.path, url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return nil }
        if done.wait(timeout: .now() + 30) == .timedOut {
            p.terminate()
            Log.write("office preview timed out: \(url.lastPathComponent)")
            return nil
        }
        let html = dir.appendingPathComponent(url.lastPathComponent + ".qlpreview/Preview.html")
        return fm.fileExists(atPath: html.path) ? html : nil
    }

    /// `<img src="Attachment1.jpeg" class="s4">` + `.s4.s4.s4 {width:236; height:236;}` → (src, size in points), in order.
    static func images(in html: String) -> [(src: String, size: CGSize?)] {
        var rules: [String: String] = [:]
        if let re = try? NSRegularExpression(pattern: #"\.([A-Za-z0-9_-]+)(?:\.\1)*\s*\{([^}]*)\}"#) {
            for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let n = Range(m.range(at: 1), in: html), let b = Range(m.range(at: 2), in: html) else { continue }
                rules[String(html[n]), default: ""] += String(html[b]) + ";"
            }
        }
        func number(_ key: String, in style: String) -> CGFloat? {
            guard let r = style.range(of: #"(?<![-a-z])"# + key + #"\s*:\s*([0-9.]+)"#, options: .regularExpression) else { return nil }
            let digits = style[r].split(separator: ":").last?.trimmingCharacters(in: .whitespaces).prefix { "0123456789.".contains($0) }
            return digits.flatMap { Double($0) }.map { CGFloat($0) }
        }
        var out: [(src: String, size: CGSize?)] = []
        guard let img = try? NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: .caseInsensitive) else { return out }
        for m in img.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r = Range(m.range, in: html) else { continue }
            let tag = String(html[r])
            guard let src = attribute("src", in: tag) else { continue }
            var style = attribute("style", in: tag) ?? ""
            for c in (attribute("class", in: tag) ?? "").split(separator: " ") { style += ";" + (rules[String(c)] ?? "") }
            let w = number("width", in: style) ?? attribute("width", in: tag).flatMap { Double($0) }.map { CGFloat($0) }
            let h = number("height", in: style) ?? attribute("height", in: tag).flatMap { Double($0) }.map { CGFloat($0) }
            let size = (w ?? 0) > 0 && (h ?? 0) > 0 ? CGSize(width: w!, height: h!) : nil
            out.append((src.removingPercentEncoding ?? src, size))
        }
        return out
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let r = tag.range(of: #"\b"# + name + #"\s*=\s*"([^"]*)""#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let piece = tag[r]
        guard let q = piece.firstIndex(of: "\"") else { return nil }
        return String(piece[piece.index(after: q)...].dropLast())
    }
}

/// A picture placed in the PDF: drawn straight from a CGImage so JPEGs go in as JPEGs
/// at a sensible resolution instead of as the full-size raw bitmap.
final class PDFImageCell: NSTextAttachmentCell {
    private let picture: CGImage
    private let size: NSSize

    init(picture: CGImage, size: NSSize) {
        self.picture = picture
        self.size = size
        super.init(imageCell: nil)
    }

    required init(coder: NSCoder) { fatalError("not used") }

    override func cellSize() -> NSSize { size }
    override func cellBaselineOffset() -> NSPoint { .zero }

    override func draw(withFrame frame: NSRect, in controlView: NSView?) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.interpolationQuality = .high
        if NSGraphicsContext.current?.isFlipped == true {
            ctx.translateBy(x: frame.minX, y: frame.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(picture, in: CGRect(origin: .zero, size: frame.size))
        } else {
            ctx.draw(picture, in: frame)
        }
        ctx.restoreGState()
    }

    override func draw(withFrame frame: NSRect, in controlView: NSView?, characterIndex: Int, layoutManager: NSLayoutManager) {
        draw(withFrame: frame, in: controlView)
    }

    /// Builds a cell for a picture attachment, fitted within `limit`. Nil if it isn't a picture.
    static func make(for attachment: NSTextAttachment, limit: CGSize) -> PDFImageCell? {
        let data = attachment.contents ?? attachment.fileWrapper?.regularFileContents
            ?? attachment.image?.tiffRepresentation
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var pw = (props[kCGImagePropertyPixelWidth] as? NSNumber).map({ CGFloat(truncating: $0) }),
              var ph = (props[kCGImagePropertyPixelHeight] as? NSNumber).map({ CGFloat(truncating: $0) }),
              pw > 0, ph > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orientation >= 5 { swap(&pw, &ph) }
        // Size: as set in the document, else the picture's own size in points.
        var size = attachment.bounds.size
        if size.width <= 0 || size.height <= 0 {
            let dpi = (props[kCGImagePropertyDPIWidth] as? NSNumber).map { CGFloat(truncating: $0) } ?? 72
            let scale = 72 / max(dpi, 1)
            size = CGSize(width: pw * scale, height: ph * scale)
        }
        let fit = min(1, limit.width / size.width, limit.height / size.height)
        size = CGSize(width: (size.width * fit).rounded(), height: (size.height * fit).rounded())
        // About 220 dpi at the printed size is plenty.
        let maxPixels = max(size.width, size.height) * 220 / 72
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: min(max(pw, ph), maxPixels)]
        guard var image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        if !ImageConverter.hasAlpha(image),
           let jpeg = try? ImageShrink.encode(image, ext: "jpg", quality: 0.85),
           let provider = CGDataProvider(data: jpeg as CFData),
           let j = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            image = j
        }
        return PDFImageCell(picture: image, size: size)
    }
}
