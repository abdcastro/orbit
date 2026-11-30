import Foundation
import AppKit
import PDFKit
import Vision
import ImageIO

enum PDFConverter {

    static func open(_ url: URL) throws -> PDFDocument {
        guard let doc = PDFDocument(url: url) else { throw HaloError("This PDF couldn't be opened.") }
        if doc.isLocked { throw HaloError("This PDF is password-protected.") }
        if doc.pageCount == 0 { throw HaloError("This PDF has no pages.") }
        return doc
    }

    // MARK: Images

    static func render(_ page: PDFPage, scale requested: CGFloat = 2.0) -> CGImage? {
        let box = page.bounds(for: .cropBox)
        let rotated = page.rotation % 180 != 0
        let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
        // Keep very large pages to a sane pixel count.
        let scale = min(requested, 9000 / max(size.width, size.height, 1))
        let w = max(1, Int((size.width * scale).rounded())), h = max(1, Int((size.height * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: ctx)
        return ctx.makeImage()
    }

    static func toImages(_ src: URL, format: TargetFormat, outDir: URL, base: String,
                         progress: @escaping (Double?) -> Void) throws -> URL {
        let doc = try open(src)
        let count = doc.pageCount

        // Single page → single image.
        if count == 1 {
            guard let page = doc.page(at: 0), let img = render(page) else { throw HaloError("Couldn't render the PDF.") }
            let out = outDir.appendingPathComponent(base).appendingPathExtension(format.ext)
            try ImageConverter.write(img, ext: format.ext, to: out, dpi: 144)
            return out
        }

        // Multi-page TIFF keeps every page in one file.
        if format.ext == "tiff" {
            let out = outDir.appendingPathComponent(base).appendingPathExtension("tiff")
            guard let dest = CGImageDestinationCreateWithURL(out as CFURL, "public.tiff" as CFString, count, nil) else {
                throw HaloError("Couldn't create the TIFF.")
            }
            for i in 0..<count {
                guard let page = doc.page(at: i), let img = render(page) else { continue }
                CGImageDestinationAddImage(dest, img, nil)
                progress(Double(i + 1) / Double(count))
            }
            guard CGImageDestinationFinalize(dest) else { throw HaloError("Couldn't write the TIFF.") }
            return out
        }

        // Otherwise: a folder with one image per page.
        let folder = outDir.appendingPathComponent(base, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let digits = String(count).count
        for i in 0..<count {
            guard let page = doc.page(at: i), let img = render(page) else { continue }
            let n = String(i + 1).leftPadded(to: digits)
            let out = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(format.ext)
            try ImageConverter.write(img, ext: format.ext, to: out, dpi: 144)
            progress(Double(i + 1) / Double(count))
        }
        return folder
    }

    // MARK: Documents

    static func toDocument(_ src: URL, format: TargetFormat, outDir: URL, base: String,
                           progress: @escaping (Double?) -> Void) throws -> URL {
        let doc = try open(src)
        let out = outDir.appendingPathComponent(base).appendingPathExtension(format.ext)
        let full = NSMutableAttributedString()
        var plain = ""
        let count = doc.pageCount

        for i in 0..<count {
            guard let page = doc.page(at: i) else { continue }
            var text = page.string ?? ""
            var attributed = page.attributedString
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Scanned page: fall back to on-device OCR.
                text = ocr(page)
                attributed = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            }
            if i > 0 {
                full.append(NSAttributedString(string: "\n\n"))
                plain += "\n\n"
            }
            full.append(attributed ?? NSAttributedString(string: text))
            plain += text
            progress(Double(i + 1) / Double(count))
        }

        let range = NSRange(location: 0, length: full.length)
        switch format.ext {
        case "txt":
            try plain.write(to: out, atomically: true, encoding: .utf8)
        case "md":
            try MarkdownBridge.markdown(from: full).write(to: out, atomically: true, encoding: .utf8)
        default:
            let type: NSAttributedString.DocumentType
            switch format.ext {
            case "docx": type = .officeOpenXML
            case "doc": type = .docFormat
            case "rtf": type = .rtf
            case "odt": type = .openDocument
            case "html": type = .html
            default: throw HaloError("Unsupported document format.")
            }
            var attrs: [NSAttributedString.DocumentAttributeKey: Any] = [.documentType: type]
            if let title = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String {
                attrs[.title] = title
            }
            let data = try full.data(from: range, documentAttributes: attrs)
            try data.write(to: out, options: .atomic)
        }
        return out
    }

    private static func markdown(from text: String) -> String {
        // Light cleanup: collapse runs of blank lines, keep paragraphs.
        var lines: [String] = []
        var blank = 0
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { blank += 1; if blank == 1 { lines.append("") } } else { blank = 0; lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }

    static func ocr(_ page: PDFPage) -> String {
        guard let img = render(page, scale: 2.5) else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: img, options: [:])
        do { try handler.perform([request]) } catch { return "" }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}

private extension String {
    func leftPadded(to n: Int) -> String {
        count >= n ? self : String(repeating: "0", count: n - count) + self
    }
}
