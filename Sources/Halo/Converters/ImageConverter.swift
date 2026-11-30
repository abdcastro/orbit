import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum ImageConverter {

    static func uti(for ext: String) -> String? {
        switch ext {
        case "jpg": return "public.jpeg"
        case "png": return "public.png"
        case "heic": return "public.heic"
        case "avif": return "public.avif"
        case "tiff": return "public.tiff"
        case "gif": return "com.compuserve.gif"
        case "bmp": return "com.microsoft.bmp"
        default: return nil
        }
    }

    static func supportsAlpha(_ ext: String) -> Bool {
        !["jpg", "bmp"].contains(ext)
    }

    struct Loaded {
        let image: CGImage
        let metadata: [CFString: Any]
        let dpi: Double
    }

    /// Loads the first frame with EXIF orientation baked into the pixels.
    static func load(_ url: URL) throws -> Loaded {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else {
            throw HaloError("This image couldn't be read.")
        }
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0

        let image: CGImage?
        if orientation != 1, max(pw, ph) > 0 {
            image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(pw, ph),
            ] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard let image else { throw HaloError("This image couldn't be decoded.") }

        var meta: [CFString: Any] = [:]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            if let v = props[key] { meta[key] = v }
        }
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        meta[kCGImagePropertyOrientation] = 1
        let dpi = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72
        return Loaded(image: image, metadata: meta, dpi: max(dpi, 72))
    }

    static func convert(_ src: URL, to format: TargetFormat, outDir: URL, base: String) throws -> URL {
        let loaded = try load(src)
        let out = outDir.appendingPathComponent(base).appendingPathExtension(format.ext)
        try write(loaded.image, ext: format.ext, to: out, metadata: loaded.metadata, dpi: loaded.dpi)
        return out
    }

    static func write(_ image: CGImage, ext: String, to url: URL, metadata: [CFString: Any] = [:], dpi: Double = 72) throws {
        var img = image
        if !supportsAlpha(ext), hasAlpha(img) { img = try flatten(img) }

        switch ext {
        case "webp":
            let data = try WebPEncoder.encode(img)
            try data.write(to: url, options: .atomic)
        case "pdf":
            let scale = 72.0 / dpi
            var box = CGRect(x: 0, y: 0, width: Double(img.width) * scale, height: Double(img.height) * scale)
            guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else {
                throw HaloError("Couldn't create the PDF.")
            }
            ctx.beginPDFPage(nil)
            ctx.draw(img, in: box)
            ctx.endPDFPage()
            ctx.closePDF()
        default:
            guard let type = uti(for: ext),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
                throw HaloError("\(ext.uppercased()) isn't supported on this Mac.")
            }
            var options = metadata
            if ["jpg", "heic", "avif"].contains(ext) {
                options[kCGImageDestinationLossyCompressionQuality] = 0.9
            }
            if ["gif", "bmp"].contains(ext) {
                options = [:]
            }
            CGImageDestinationAddImage(dest, img, options as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw HaloError("Couldn't write the \(ext.uppercased()) file.")
            }
        }
    }

    static func hasAlpha(_ img: CGImage) -> Bool {
        switch img.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// Composites the image onto white (for formats without transparency).
    static func flatten(_ img: CGImage) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw HaloError("Couldn't prepare the image.")
        }
        let rect = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(img, in: rect)
        guard let out = ctx.makeImage() else { throw HaloError("Couldn't prepare the image.") }
        return out
    }
}
