import Foundation
import CoreGraphics
import ImageIO
import PDFKit

/// Combines images, PDFs and text documents (in the given order) into one new PDF.
/// The originals are left alone.
enum PDFMerger {
    /// Images are laid out on a page the size of US Letter (turned to match the picture), never upscaled.
    static let pageBox = CGSize(width: 612, height: 792)

    static func merge(_ files: [URL], to dest: URL, progress: @escaping @Sendable (Double?) -> Void) throws {
        let fm = FileManager.default
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dest, create: true)
        defer { try? fm.removeItem(at: work) }
        let tmp = work.appendingPathComponent("merged.pdf")
        guard let ctx = CGContext(tmp as CFURL, mediaBox: nil, [kCGPDFContextCreator: "Astraea Orbit"] as CFDictionary) else {
            throw HaloError("Couldn't create the PDF.")
        }
        var pages = 0
        for (i, file) in files.enumerated() {
            switch FileCategory.of(file) {
            case .image:
                try addImage(file, to: ctx)
                pages += 1
            case .pdf:
                pages += try addPDF(file, to: ctx)
            case .document:
                let pdf = try DocumentConverter.convert(file, to: Formats.pdf, outDir: work, base: "doc\(i)")
                pages += try addPDF(pdf, to: ctx)
            default:
                throw HaloError("\(file.lastPathComponent) can't go into a PDF.")
            }
            progress(Double(i + 1) / Double(files.count))
        }
        ctx.closePDF()
        guard pages > 0 else { throw HaloError("There was nothing to merge.") }
        try fm.moveItem(at: tmp, to: dest)
    }

    private static func addImage(_ url: URL, to ctx: CGContext) throws {
        let loaded = try ImageConverter.load(url)
        var image = loaded.image
        // Opaque pictures go in as JPEG (small); ones with transparency keep it.
        if !ImageConverter.hasAlpha(image),
           let data = try? ImageShrink.encode(image, ext: "jpg", quality: 0.9),
           let provider = CGDataProvider(data: data as CFData),
           let jpeg = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            image = jpeg
        }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let box = w > h ? CGSize(width: pageBox.height, height: pageBox.width) : pageBox
        let scale = min(1, min(box.width / w, box.height / h))
        var media = CGRect(x: 0, y: 0, width: (w * scale).rounded(), height: (h * scale).rounded())
        ctx.beginPage(mediaBox: &media)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: media)
        ctx.endPage()
    }

    /// Copies every page (as shown, rotation applied). Returns the number of pages.
    private static func addPDF(_ url: URL, to ctx: CGContext) throws -> Int {
        guard let doc = CGPDFDocument(url as CFURL) else { throw HaloError("\(url.lastPathComponent) couldn't be read.") }
        if doc.isEncrypted, !doc.isUnlocked, !doc.unlockWithPassword("") {
            throw HaloError("\(url.lastPathComponent) is password-protected.")
        }
        var count = 0
        for n in 1...max(doc.numberOfPages, 1) where n <= doc.numberOfPages {
            guard let page = doc.page(at: n) else { continue }
            let crop = page.getBoxRect(.cropBox)
            let turned = page.rotationAngle % 180 != 0
            var media = CGRect(x: 0, y: 0, width: turned ? crop.height : crop.width, height: turned ? crop.width : crop.height)
            ctx.beginPage(mediaBox: &media)
            ctx.saveGState()
            ctx.concatenate(page.getDrawingTransform(.cropBox, rect: media, rotate: 0, preserveAspectRatio: true))
            ctx.clip(to: crop)
            ctx.drawPDFPage(page)
            ctx.restoreGState()
            ctx.endPage()
            count += 1
        }
        return count
    }

    /// Pages each file will add (documents are counted once they're laid out, so nil here).
    static func pageCount(_ url: URL) -> Int? {
        switch FileCategory.of(url) {
        case .image: return 1
        case .pdf: return CGPDFDocument(url as CFURL)?.numberOfPages
        default: return nil
        }
    }
}
