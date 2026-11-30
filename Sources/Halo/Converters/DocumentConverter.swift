import AppKit
import CoreText

/// Converts between text documents: DOCX, DOC, RTF, ODT, HTML, TXT, Markdown — and out to PDF.
enum DocumentConverter {

    static let bodyFont = NSFont.systemFont(ofSize: 12)

    static func convert(_ src: URL, to format: TargetFormat, outDir: URL, base: String) throws -> URL {
        let out = outDir.appendingPathComponent(base).appendingPathExtension(format.ext)
        if format.ext == "pdf" {
            try writePDF(try loadForPDF(src), to: out)
        } else {
            try write(try load(src), ext: format.ext, to: out, title: base)
        }
        return out
    }

    /// Like `load`, but Word files go through Quick Look so their pictures come along.
    static func loadForPDF(_ url: URL) throws -> NSAttributedString {
        guard OfficePreview.handles(url) else { return try load(url) }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("HaloDoc-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        // Pictures are read into memory, so the temp folder can go.
        if let text = OfficePreview.load(url, work: work) { return text }
        return try load(url)
    }

    // MARK: Reading

    static func load(_ url: URL) throws -> NSAttributedString {
        let ext = Formats.normalizedExt(url)
        switch ext {
        case "md":
            let raw = try String(contentsOf: url, encoding: .utf8)
            return MarkdownBridge.attributed(from: raw)
        case "txt", "csv", "xml":
            let raw = try (try? String(contentsOf: url, encoding: .utf8)) ?? String(contentsOf: url, encoding: .isoLatin1)
            return NSAttributedString(string: raw, attributes: [.font: bodyFont, .foregroundColor: NSColor.black])
        default:
            var opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]
            switch ext {
            case "docx": opts[.documentType] = NSAttributedString.DocumentType.officeOpenXML
            case "doc": opts[.documentType] = NSAttributedString.DocumentType.docFormat
            case "odt": opts[.documentType] = NSAttributedString.DocumentType.openDocument
            case "rtf": opts[.documentType] = NSAttributedString.DocumentType.rtf
            case "html": opts[.documentType] = NSAttributedString.DocumentType.html
            case "webarchive": opts[.documentType] = NSAttributedString.DocumentType.webArchive
            default: break
            }
            do {
                return try NSAttributedString(url: url, options: opts, documentAttributes: nil)
            } catch {
                throw HaloError("This document couldn't be read.")
            }
        }
    }

    // MARK: Writing

    static func write(_ text: NSAttributedString, ext: String, to url: URL, title: String?) throws {
        switch ext {
        case "txt":
            try text.string.write(to: url, atomically: true, encoding: .utf8)
        case "md":
            try MarkdownBridge.markdown(from: text).write(to: url, atomically: true, encoding: .utf8)
        case "pdf":
            try writePDF(text, to: url)
        default:
            let type: NSAttributedString.DocumentType
            switch ext {
            case "docx": type = .officeOpenXML
            case "doc": type = .docFormat
            case "rtf": type = .rtf
            case "odt": type = .openDocument
            case "html": type = .html
            default: throw HaloError("Unsupported document format.")
            }
            var attrs: [NSAttributedString.DocumentAttributeKey: Any] = [.documentType: type]
            if let title { attrs[.title] = title }
            let data = try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: attrs)
            try data.write(to: url, options: .atomic)
        }
    }

    /// Lays the text out on US Letter pages with 1" margins. Pictures, tables and the like are drawn too.
    static func writePDF(_ source: NSAttributedString, to url: URL) throws {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let margin: CGFloat = 72
        let area = page.insetBy(dx: margin, dy: margin).size
        let text = NSMutableAttributedString(attributedString: source)
        let full = NSRange(location: 0, length: text.length)
        text.enumerateAttributes(in: full) { attrs, range, _ in
            if attrs[.font] == nil { text.addAttribute(.font, value: bodyFont, range: range) }
            if attrs[.foregroundColor] == nil { text.addAttribute(.foregroundColor, value: NSColor.black, range: range) }
            if let a = attrs[.attachment] as? NSTextAttachment {
                // Fit every picture on the page; leave a line's worth of room so it never needs a page of its own twice.
                if let cell = PDFImageCell.make(for: a, limit: CGSize(width: area.width, height: area.height - 24)) {
                    let fresh = NSTextAttachment()
                    fresh.attachmentCell = cell
                    text.addAttribute(.attachment, value: fresh, range: range)
                }
            }
        }

        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = false
        storage.addLayoutManager(layout)
        var containers: [NSTextContainer] = []
        let glyphs = { layout.numberOfGlyphs }
        repeat {
            let c = NSTextContainer(size: area)
            c.lineFragmentPadding = 0
            layout.addTextContainer(c)
            containers.append(c)
            let r = layout.glyphRange(for: c)
            if r.length == 0 && containers.count > 1 { layout.removeTextContainer(at: containers.count - 1); containers.removeLast(); break }
            if NSMaxRange(r) >= glyphs() { break }
        } while containers.count < 5000

        var box = page
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, [kCGPDFContextCreator: "Astraea Orbit"] as CFDictionary) else {
            throw HaloError("Couldn't create the PDF.")
        }
        let previous = NSGraphicsContext.current
        defer { NSGraphicsContext.current = previous }
        for c in containers {
            ctx.beginPDFPage(nil)
            ctx.saveGState()
            // AppKit text draws top-down.
            ctx.translateBy(x: 0, y: page.height)
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            let range = layout.glyphRange(for: c)
            let origin = CGPoint(x: margin, y: margin)
            layout.drawBackground(forGlyphRange: range, at: origin)
            layout.drawGlyphs(forGlyphRange: range, at: origin)
            NSGraphicsContext.current = nil
            ctx.restoreGState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }
}

/// Minimal Markdown ⇄ rich text: headings, bold, italic, inline code, bullets.
enum MarkdownBridge {

    static func attributed(from markdown: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = DocumentConverter.bodyFont
        for (i, rawLine) in markdown.components(separatedBy: .newlines).enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: body])) }
            var line = Substring(rawLine)
            var font = body
            var level = 0
            while line.hasPrefix("#") { level += 1; line = line.dropFirst() }
            if level > 0 && line.hasPrefix(" ") {
                line = line.dropFirst()
                let sizes: [CGFloat] = [24, 20, 17, 15, 13, 12]
                font = NSFont.boldSystemFont(ofSize: sizes[min(level, 6) - 1])
            } else if level > 0 {
                line = Substring(rawLine); level = 0
            }
            var prefix = ""
            if level == 0, let r = line.range(of: #"^\s*[-*+] "#, options: .regularExpression) {
                prefix = "• "; line = line[r.upperBound...]
            }
            out.append(NSAttributedString(string: prefix, attributes: [.font: font]))
            out.append(inline(String(line), base: font))
        }
        return out
    }

    private static func inline(_ s: String, base: NSFont) -> NSAttributedString {
        guard let parsed = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return NSAttributedString(string: s, attributes: [.font: base])
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            var font = base
            let intent = run.inlinePresentationIntent ?? []
            var traits: NSFontDescriptor.SymbolicTraits = base.fontDescriptor.symbolicTraits
            if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if intent.contains(.emphasized) { traits.insert(.italic) }
            if intent.contains(.code) {
                font = NSFont.monospacedSystemFont(ofSize: base.pointSize, weight: .regular)
            } else if let f = NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits), size: base.pointSize) {
                font = f
            }
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let link = run.link { attrs[.link] = link }
            out.append(NSAttributedString(string: text, attributes: attrs))
        }
        return out
    }

    static func markdown(from text: NSAttributedString) -> String {
        var lines: [String] = []
        let ns = text.string as NSString
        // Body size = the font size covering the most characters; headings are measured against it.
        var sizeCounts: [CGFloat: Int] = [:]
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { v, r, _ in
            sizeCounts[((v as? NSFont)?.pointSize ?? 12).rounded(), default: 0] += r.length
        }
        let bodySize = sizeCounts.max { $0.value < $1.value }?.key ?? 12
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byParagraphs) { _, range, _, _ in
            guard range.length > 0 else { lines.append(""); return }
            var line = ""
            var maxSize: CGFloat = 0
            var allBold = true
            text.enumerateAttributes(in: range) { attrs, r, _ in
                let piece = ns.substring(with: r)
                let font = attrs[.font] as? NSFont
                maxSize = max(maxSize, font?.pointSize ?? 12)
                let traits = font?.fontDescriptor.symbolicTraits ?? []
                let bold = traits.contains(.bold), italic = traits.contains(.italic)
                if !bold && !piece.trimmingCharacters(in: .whitespaces).isEmpty { allBold = false }
                let trimmed = piece.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || (!bold && !italic) { line += piece; return }
                let lead = String(piece.prefix { $0 == " " }), trail = String(piece.reversed().prefix { $0 == " " })
                let mark = bold && italic ? "***" : bold ? "**" : "*"
                line += lead + mark + trimmed + mark + trail
            }
            let plain = ns.substring(with: range).trimmingCharacters(in: .whitespaces)
            let ratio = maxSize / bodySize
            if ratio >= 1.7 { line = "# " + plain }
            else if ratio >= 1.35 { line = "## " + plain }
            else if ratio >= 1.15 && allBold { line = "### " + plain }
            line = line.trimmingCharacters(in: .whitespaces)
            if let r = line.range(of: #"^[•◦▪‣·-]\s+"#, options: .regularExpression) {
                line = "- " + line[r.upperBound...]
            } else if let r = line.range(of: #"^(\d+)[.)]\s+"#, options: .regularExpression) {
                line = line[r].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ")", with: ".") + " " + line[r.upperBound...]
            }
            lines.append(line)
        }
        // Paragraphs are separated by a blank line; consecutive list items stay together.
        var out = ""
        var previous: String?
        for l in lines where !l.isEmpty {
            if let p = previous {
                out += (isListItem(p) && isListItem(l)) ? "\n" : "\n\n"
            }
            out += l
            previous = l
        }
        return out + "\n"
    }

    private static func isListItem(_ s: String) -> Bool {
        s.hasPrefix("- ") || s.range(of: #"^\d+\. "#, options: .regularExpression) != nil
    }
}
