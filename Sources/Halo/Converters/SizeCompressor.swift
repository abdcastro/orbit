import Foundation
import AppKit
import CoreGraphics
import ImageIO
import PDFKit

/// "Compress to size": makes a file at most a chosen number of bytes while keeping its format,
/// then swaps it in for the original exactly like a conversion (original to the Trash, undoable).
enum SizeCompressor {
    enum Kind { case image, animatedGIF, pdf, package, audio, video }

    static let imageExts: Set<String> = ["jpg", "png", "heic", "webp", "avif", "tiff", "gif", "bmp"]
    static let packageExts: Set<String> = ["docx", "odt", "pptx", "xlsx", "odp", "ods", "pages", "key", "numbers"]
    static let audioExts: Set<String> = ["mp3", "m4a", "aac", "ogg", "opus", "wma", "wav", "aiff", "flac"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "wmv"]

    static func kind(of url: URL) -> Kind? {
        let ext = Formats.normalizedExt(url)
        switch FileCategory.of(url) {
        case .image:
            guard imageExts.contains(ext) else { return nil }
            if ext == "gif", frameCount(url) > 1 { return MediaCapabilities.hasFFmpeg ? .animatedGIF : nil }
            return .image
        case .pdf: return .pdf
        case .document: return packageExts.contains(ext) ? .package : nil
        case .audio: return MediaCapabilities.hasFFmpeg && audioExts.contains(ext) ? .audio : nil
        case .video: return MediaCapabilities.hasFFmpeg && videoExts.contains(ext) ? .video : nil
        default: return nil
        }
    }

    /// Cheap check used when the halo opens.
    static func supports(_ url: URL) -> Bool { kind(of: url) != nil && fileSize(url) > 0 }

    /// Always read fresh: URL resource values are cached per URL object, and outputs get rewritten.
    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func frameCount(_ url: URL) -> Int {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return 0 }
        return CGImageSourceGetCount(src)
    }

    // MARK: Range

    struct SizeRange {
        let original: Int64
        let minimum: Int64
        /// Shown under the slider when going below this loses something visible (e.g. PDF text becomes an image).
        let note: String?
    }

    /// The sizes the slider offers: from a realistic floor for this kind of file up to its current size.
    /// nil when there's essentially nothing to gain.
    static func range(for url: URL) -> SizeRange? {
        guard let kind = kind(of: url) else { return nil }
        let original = fileSize(url)
        guard original > 4_096 else { return nil }
        var floor: Double
        var note: String?
        switch kind {
        case .image:
            floor = max(min(12_000, Double(original) * 0.5), Double(original) * 0.04)
        case .animatedGIF:
            floor = Double(original) * 0.12
        case .pdf:
            guard let doc = PDFDocument(url: url) else { return nil }
            let dpi = PDFShrink.floorDPI(doc)
            var bytes = 0.0
            for i in 0..<doc.pageCount {
                guard let b = doc.page(at: i)?.bounds(for: .mediaBox) else { continue }
                bytes += Double(b.width * b.height) * pow(dpi / 72, 2) * 0.11 + 3_000
            }
            floor = max(bytes, Double(original) * 0.03)
            note = "Very small sizes turn pages into images."
        case .package:
            let media = packageMediaBytes(url)
            guard Double(media) > Double(original) * 0.15 else { return nil }
            floor = Double(original - media) + Double(media) * 0.08
        case .audio:
            let info = FFmpeg.probe(url)
            guard let d = info.duration, d > 0 else { return nil }
            switch Formats.normalizedExt(url) {
            case "wav", "aiff": floor = d * 8_000 + 4_096    // 8 kHz mono 8-bit, and the header
            case "wma": floor = d * 32_000 / 8
            case "flac": floor = d * 8_000 * 2 * 0.6
            case "m4a" where info.audioCodec == "alac": floor = d * 8_000 * 2 * 0.6
            case "opus": floor = d * 12_000 / 8
            default: floor = d * 24_000 / 8
            }
        case .video:
            let info = FFmpeg.probe(url)
            guard let d = info.duration, d > 0 else { return nil }
            floor = d * Double(90_000 + (info.audioCodec == nil ? 0 : 32_000)) / 8
        }
        let minimum = Int64(floor.rounded(.up))
        guard Double(minimum) < Double(original) * 0.92 else { return nil }
        return SizeRange(original: original, minimum: minimum, note: note)
    }

    // MARK: Compress + replace

    static func compressAndReplace(_ url: URL, to target: Int64,
                                   progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        let fm = FileManager.default
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: work) }
        let out = work.appendingPathComponent(url.lastPathComponent)
        let started = Date()
        try await compress(url, to: target, out: out, work: work, progress: progress)
        let size = fileSize(out)
        Log.write("compressed \(url.lastPathComponent): \(fileSize(url)) → \(size) bytes (target \(target)) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        guard size > 0 else { throw HaloError("Compression produced an empty file.") }
        guard size < fileSize(url) else { throw HaloError("This file can't get any smaller in its current format.") }
        return try ConversionEngine.replace(original: url, with: out)
    }

    static func compress(_ url: URL, to target: Int64, out: URL, work: URL,
                         progress: @escaping @Sendable (Double?) -> Void) async throws {
        guard let kind = kind(of: url) else { throw HaloError("This file can't be compressed.") }
        switch kind {
        case .image: try ImageShrink.run(url, target: target, out: out, progress: progress)
        case .animatedGIF: try await MediaShrink.gif(url, target: target, out: out, progress: progress)
        case .pdf: try PDFShrink.run(url, target: target, out: out, work: work, progress: progress)
        case .package: try PackageShrink.run(url, target: target, out: out, work: work, progress: progress)
        case .audio: try await MediaShrink.audio(url, target: target, out: out, progress: progress)
        case .video: try await MediaShrink.video(url, target: target, out: out, work: work, progress: progress)
        }
    }

    /// Total size of the raster images inside a zip-based document (docx, odt, …).
    static func packageMediaBytes(_ url: URL) -> Int64 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-l", url.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return 0 }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var total: Int64 = 0
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let n = Int64(parts[0]) else { continue }
            let name = parts[3].lowercased()
            if n >= 16_000, PackageShrink.mediaExts.contains((name as NSString).pathExtension) { total += n }
        }
        return total
    }
}

// MARK: - Images

enum ImageShrink {
    static let lossy: Set<String> = ["jpg", "heic", "avif"]

    static func run(_ url: URL, target: Int64, out: URL, progress: @escaping @Sendable (Double?) -> Void) throws {
        let ext = Formats.normalizedExt(url)
        let loaded = try ImageConverter.load(url)
        let data = try fit(loaded.image, ext: ext, target: target, metadata: loaded.metadata, progress: progress)
        try data.write(to: out, options: .atomic)
    }

    /// The best-looking encoding of `image` in `ext` that fits in `target` bytes: quality first
    /// (lossy formats), then resolution. Falls back to the smallest attempt if nothing fits.
    static func fit(_ image: CGImage, ext: String, target: Int64, metadata: [CFString: Any] = [:],
                    progress: (@Sendable (Double?) -> Void)? = nil) throws -> Data {
        var best: Data?
        var smallest: Data?
        var steps = 0.0
        let total = lossy.contains(ext) ? 17.0 : 9.0
        func attempt(_ scale: Double, _ q: Double) throws -> Bool {
            let img = scale >= 0.999 ? image : try scaled(image, scale)
            let d = try encode(img, ext: ext, quality: q, metadata: metadata)
            steps += 1
            progress?(min(0.95, steps / total))
            if smallest == nil || d.count < smallest!.count { smallest = d }
            if Int64(d.count) <= target {
                if best == nil || d.count > best!.count { best = d }
                return true
            }
            return false
        }
        if lossy.contains(ext) {
            // Highest quality that fits at full resolution.
            var lo = 0.42, hi = 0.92
            if try attempt(1, hi) { return best! }
            if try attempt(1, lo) {
                for _ in 0..<7 {
                    let mid = (lo + hi) / 2
                    if try attempt(1, mid) { lo = mid } else { hi = mid }
                }
                return best!
            }
        }
        // Shrink the pixel size (geometric bisection; size goes roughly with scale²).
        let q = 0.72
        var lo = 0.02, hi = 1.0
        for _ in 0..<8 {
            let mid = (lo * hi).squareRoot()
            if try attempt(mid, q) { lo = mid } else { hi = mid }
        }
        if let best { return best }
        _ = try attempt(lo, 0.5)
        guard let result = best ?? smallest else { throw HaloError("Couldn't compress this image.") }
        return result
    }

    static func encode(_ image: CGImage, ext: String, quality: Double, metadata: [CFString: Any] = [:]) throws -> Data {
        var img = image
        if !ImageConverter.supportsAlpha(ext), ImageConverter.hasAlpha(img) { img = try ImageConverter.flatten(img) }
        if ext == "webp" { return try WebPEncoder.encode(img) }
        guard let type = ImageConverter.uti(for: ext) else { throw HaloError("\(ext.uppercased()) isn't supported.") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
            throw HaloError("\(ext.uppercased()) isn't supported on this Mac.")
        }
        var options = metadata
        if lossy.contains(ext) { options[kCGImageDestinationLossyCompressionQuality] = quality }
        if ext == "tiff" {
            var tiff = (options[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
            tiff[kCGImagePropertyTIFFCompression] = 5 // LZW
            options[kCGImagePropertyTIFFDictionary] = tiff
        }
        if ["gif", "bmp"].contains(ext) { options = [:] }
        CGImageDestinationAddImage(dest, img, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw HaloError("Couldn't write the \(ext.uppercased()) file.") }
        return data as Data
    }

    static func scaled(_ img: CGImage, _ scale: Double) throws -> CGImage {
        let w = max(1, Int((Double(img.width) * scale).rounded()))
        let h = max(1, Int((Double(img.height) * scale).rounded()))
        let alpha = ImageConverter.hasAlpha(img)
        let cs = img.colorSpace?.model == .rgb ? img.colorSpace! : CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: alpha ? CGImageAlphaInfo.premultipliedLast.rawValue
                                                    : CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw HaloError("Couldn't resize the image.")
        }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { throw HaloError("Couldn't resize the image.") }
        return out
    }
}

// MARK: - PDF

enum PDFShrink {
    static func run(_ url: URL, target: Int64, out: URL, work: URL, progress: @escaping @Sendable (Double?) -> Void) throws {
        guard let doc = PDFDocument(url: url) else { throw HaloError("This PDF couldn't be read.") }
        if doc.isLocked { throw HaloError("This PDF is password-protected.") }
        progress(nil)

        // 1. PDFKit's own image optimisation keeps text and vector art intact.
        let optimized = work.appendingPathComponent("optimized.pdf")
        if doc.write(to: optimized, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]),
           SizeCompressor.fileSize(optimized) <= target {
            try FileManager.default.moveItem(at: optimized, to: out)
            return
        }

        // 2. Re-draw every page as a JPEG at a resolution that fits.
        let minDPI = floorDPI(doc)
        var dpi = 110.0
        var bestData: Data?
        var smallest: Data?
        for attempt in 0..<5 {
            let quality = dpi < 60 ? 0.42 : 0.62
            let d = try rasterize(doc, dpi: dpi, quality: quality) { p in
                progress((Double(attempt) + p) / 5)
            }
            if smallest == nil || d.count < smallest!.count { smallest = d }
            if Int64(d.count) <= target {
                bestData = d
                // Close enough: stop. Otherwise try a little sharper.
                if Double(d.count) > Double(target) * 0.85 || dpi >= 220 { break }
                dpi = min(220, dpi * (Double(target) / Double(d.count)).squareRoot() * 0.95)
            } else {
                if dpi <= minDPI { break }
                dpi = max(minDPI, dpi * (Double(target) / Double(d.count)).squareRoot() * 0.93)
            }
        }
        guard let data = bestData ?? smallest else { throw HaloError("Couldn't compress this PDF.") }
        try data.write(to: out, options: .atomic)
    }

    /// Lowest resolution worth going to: 36 dpi, or less for huge pages (long edge kept ≥ 500 px).
    static func floorDPI(_ doc: PDFDocument) -> Double {
        var longest: CGFloat = 0
        for i in 0..<doc.pageCount {
            if let b = doc.page(at: i)?.bounds(for: .mediaBox) { longest = max(longest, b.width, b.height) }
        }
        guard longest > 0 else { return 36 }
        return min(36, max(4, 500 / (Double(longest) / 72)))
    }

    private static func rasterize(_ doc: PDFDocument, dpi: Double, quality: Double,
                                  progress: (Double) -> Void) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw HaloError("Couldn't create the PDF.")
        }
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let rotated = page.rotation % 180 != 0
            var box = CGRect(x: 0, y: 0, width: rotated ? bounds.height : bounds.width,
                             height: rotated ? bounds.width : bounds.height)
            let px = CGSize(width: box.width * dpi / 72, height: box.height * dpi / 72)
            let thumb = page.thumbnail(of: px, for: .mediaBox)
            guard let cg = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let flat = try ImageConverter.hasAlpha(cg) ? ImageConverter.flatten(cg) : cg
            let jpeg = try ImageShrink.encode(flat, ext: "jpg", quality: quality)
            guard let provider = CGDataProvider(data: jpeg as CFData),
                  let img = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true,
                                    intent: .defaultIntent) else { continue }
            ctx.beginPage(mediaBox: &box)
            ctx.draw(img, in: box)
            ctx.endPage()
            progress(Double(i + 1) / Double(doc.pageCount))
        }
        ctx.closePDF()
        return data as Data
    }
}

// MARK: - Zip-based documents (docx, odt, pptx, …)

enum PackageShrink {
    static let mediaExts: Set<String> = ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff"]

    static func run(_ url: URL, target: Int64, out: URL, work: URL, progress: @escaping @Sendable (Double?) -> Void) throws {
        let fm = FileManager.default
        let dir = work.appendingPathComponent("unzipped", isDirectory: true)
        try shell("/usr/bin/ditto", ["-x", "-k", url.path, dir.path])

        struct Media { let url: URL; let ext: String; let image: CGImage; let bytes: Int }
        var media: [Media] = []
        if let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in e {
                let ext = f.pathExtension.lowercased()
                guard mediaExts.contains(ext),
                      let bytes = try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes >= 16_000,
                      let src = CGImageSourceCreateWithURL(f as CFURL, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
                let norm = ext == "jpeg" ? "jpg" : ext == "tif" ? "tiff" : ext
                media.append(Media(url: f, ext: norm, image: img, bytes: bytes))
            }
        }
        guard !media.isEmpty else { throw HaloError("There are no pictures in this document to compress.") }

        let candidate = work.appendingPathComponent("candidate." + url.pathExtension)
        // Each picture's original bytes, so a re-encode that comes out bigger keeps the original.
        var originals: [URL: Data] = [:]
        for m in media { originals[m.url] = try Data(contentsOf: m.url) }
        var steps = 0.0
        // t = 1 keeps the pictures as they are; t = 0 is the smallest we go.
        func build(_ t: Double) throws -> Int64 {
            let scale = 0.12 + 0.88 * t
            let quality = 0.35 + 0.5 * t
            for m in media {
                var data = try ImageShrink.encode(scale >= 0.999 ? m.image : ImageShrink.scaled(m.image, scale),
                                                  ext: m.ext, quality: quality)
                if data.count >= m.bytes, let original = originals[m.url] { data = original }
                try data.write(to: m.url, options: .atomic)
            }
            try? fm.removeItem(at: candidate)
            try zip(dir, to: candidate)
            steps += 1
            progress(min(0.95, steps / 7))
            return SizeCompressor.fileSize(candidate)
        }
        var lo = 0.0, hi = 1.0, bestT: Double?
        for _ in 0..<6 {
            let mid = (lo + hi) / 2
            if try build(mid) <= target { bestT = mid; lo = mid } else { hi = mid }
            if bestT == nil, mid < 0.02 { break }
        }
        _ = try build(bestT ?? 0)
        try fm.moveItem(at: candidate, to: out)
    }

    /// Re-zips with the layout Office/OpenDocument expect (`mimetype` first and uncompressed).
    private static func zip(_ dir: URL, to dest: URL) throws {
        let mimetype = dir.appendingPathComponent("mimetype")
        if FileManager.default.fileExists(atPath: mimetype.path) {
            try shell("/usr/bin/zip", ["-X", "-0", "-q", dest.path, "mimetype"], cwd: dir)
            try shell("/usr/bin/zip", ["-X", "-r", "-9", "-q", dest.path, ".", "-x", "mimetype", "-x", "*.DS_Store"], cwd: dir)
        } else {
            try shell("/usr/bin/zip", ["-X", "-r", "-9", "-q", dest.path, ".", "-x", "*.DS_Store"], cwd: dir)
        }
    }

    private static func shell(_ tool: String, _ args: [String], cwd: URL? = nil) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw HaloError("Couldn't repackage the document.") }
    }
}

// MARK: - Audio & video (ffmpeg)

enum MediaShrink {
    private static func has(_ e: String) -> Bool { MediaCapabilities.has(e) }

    /// Runs ffmpeg once with `args` between input and output.
    private static func encode(_ src: URL, _ args: [String], out: URL, duration: Double?,
                               progress: @escaping @Sendable (Double?) -> Void) async throws -> Int64 {
        try? FileManager.default.removeItem(at: out)
        try await FFmpeg.run(["-hide_banner", "-nostdin", "-y", "-i", src.path] + args +
                             ["-progress", "pipe:1", "-nostats", out.path],
                             duration: duration, progress: progress)
        return SizeCompressor.fileSize(out)
    }

    // Audio

    static func audio(_ src: URL, target: Int64, out: URL, progress: @escaping @Sendable (Double?) -> Void) async throws {
        let info = FFmpeg.probe(src)
        guard let duration = info.duration, duration > 0 else { throw HaloError("Couldn't read this audio file.") }
        let ext = Formats.normalizedExt(src)
        let lossless = ["wav", "aiff", "flac"].contains(ext) || (ext == "m4a" && info.audioCodec == "alac")
        if lossless {
            try await losslessAudio(src, ext: ext, info: info, duration: duration, target: target, out: out, progress: progress)
            return
        }
        var kbps = Int(Double(target) * 8 * 0.96 / duration / 1000)
        if let orig = info.audioKbps ?? info.totalKbps { kbps = min(kbps, max(orig - 8, 8)) }
        kbps = max(kbps, ext == "opus" ? 8 : 16)
        for attempt in 0..<3 {
            let args = ["-map", "0:a:0", "-vn", "-map_metadata", "0"] + lossyArgs(ext: ext, kbps: kbps)
            let size = try await encode(src, args, out: out, duration: duration) { p in
                progress(p.map { (Double(attempt) + $0) / Double(attempt + 1) })
            }
            if size <= target { return }
            kbps = max(8, Int(Double(kbps) * Double(target) / Double(size) * 0.95))
        }
    }

    private static func vorbis(_ kbps: Int) -> Bool { kbps >= 64 && has("libvorbis") }

    static func lossyArgs(ext: String, kbps: Int) -> [String] {
        var a: [String]
        let aac = has("aac_at") ? "aac_at" : "aac"
        switch ext {
        case "mp3": a = ["-c:a", "libmp3lame", "-b:a", "\(kbps)k", "-id3v2_version", "3"]
        case "m4a": a = ["-c:a", aac, "-b:a", "\(kbps)k", "-movflags", "+faststart"]
        case "aac": a = ["-c:a", aac, "-b:a", "\(kbps)k", "-f", "adts"]
        case "ogg":
            // Vorbis refuses low bitrates, and high ones at low sample rates.
            a = vorbis(kbps) ? ["-c:a", "libvorbis", "-b:a", "\(kbps)k", "-ar", "48000"]
                             : ["-c:a", "libopus", "-b:a", "\(kbps)k", "-f", "ogg"]
        case "opus": a = ["-c:a", "libopus", "-b:a", "\(kbps)k"]
        case "wma": a = ["-c:a", "wmav2", "-b:a", "\(max(kbps, 24))k"]
        default: a = ["-c:a", aac, "-b:a", "\(kbps)k"]
        }
        // Low bitrates sound better in mono at a lower sample rate.
        if kbps < 64 { a += ["-ac", "1"] }
        let opusInside = ext == "opus" || (ext == "ogg" && !vorbis(kbps))   // Opus always runs at 48 kHz
        if kbps < 40, !opusInside { a += ["-ar", kbps < 24 ? "16000" : "22050"] }
        return a
    }

    private static func losslessAudio(_ src: URL, ext: String, info: FFmpeg.Probe, duration: Double, target: Int64,
                                      out: URL, progress: @escaping @Sendable (Double?) -> Void) async throws {
        let origRate = info.sampleRate ?? 44_100, origCh = min(info.channels ?? 2, 2)
        struct Rung { let rate: Int; let ch: Int; let bits: Int; var bytesPerSec: Double { Double(rate * ch * bits) / 8 } }
        var rungs: [Rung] = []
        let rates = Array(Set([origRate, 44_100, 32_000, 22_050, 16_000, 11_025, 8_000].filter { $0 <= origRate }))
        let pcm = ext == "wav" || ext == "aiff"
        for r in rates {
            for ch in Set([origCh, 1]) {
                rungs.append(Rung(rate: r, ch: ch, bits: 16))
                if pcm { rungs.append(Rung(rate: r, ch: ch, bits: 8)) }
            }
        }
        // 8-bit only once the sample rate is already low; keeps quality ordering sensible.
        rungs = rungs.filter { $0.bits == 16 || $0.rate <= 11_025 }.sorted { $0.bytesPerSec > $1.bytesPerSec }
        func args(_ r: Rung) -> [String] {
            let codec: [String]
            switch ext {
            case "wav": codec = ["-c:a", r.bits == 8 ? "pcm_u8" : "pcm_s16le"]
            case "aiff": codec = ["-c:a", r.bits == 8 ? "pcm_s8" : "pcm_s16be"]
            case "flac": codec = ["-c:a", "flac", "-sample_fmt", "s16", "-compression_level", "8"]
            default: codec = ["-c:a", has("alac") ? "alac" : "alac_at", "-sample_fmt", "s16p"]
            }
            return ["-map", "0:a:0", "-vn", "-map_metadata", "0"] + codec + ["-ar", "\(r.rate)", "-ac", "\(r.ch)"]
        }
        if pcm {
            // Uncompressed: the size is known up front.
            let r = rungs.first { $0.bytesPerSec * duration + 4_096 <= Double(target) } ?? rungs.last!
            _ = try await encode(src, args(r), out: out, duration: duration, progress: progress)
            return
        }
        // Compressed lossless: bisect the ladder by trying.
        var lo = 0, hi = rungs.count - 1, best: Int?
        var tries = 0.0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let done = tries
            let size = try await encode(src, args(rungs[mid]), out: out, duration: duration) { p in
                progress(p.map { min(0.95, (done + $0) / 4) })
            }
            tries += 1
            if size <= target { best = mid; hi = mid - 1 } else { lo = mid + 1 }
        }
        _ = try await encode(src, args(rungs[best ?? rungs.count - 1]), out: out, duration: duration) { _ in progress(0.97) }
    }

    // Video

    static func video(_ src: URL, target: Int64, out: URL, work: URL,
                      progress: @escaping @Sendable (Double?) -> Void) async throws {
        let info = FFmpeg.probe(src)
        guard let duration = info.duration, duration > 0 else { throw HaloError("Couldn't read this video.") }
        let ext = Formats.normalizedExt(src)
        let hasAudio = info.audioCodec != nil
        let totalK = Double(target) * 8 * 0.95 / duration / 1000
        var audioK = !hasAudio ? 0 : totalK > 2_000 ? 128 : totalK > 800 ? 96 : totalK > 300 ? 64 : 32
        if let a = info.audioKbps { audioK = min(audioK, max(a, 32)) }
        var videoK = max(50, Int(totalK) - audioK)

        var shrink = 1.0   // extra scaling, once lowering the bitrate alone hasn't been enough
        for attempt in 0..<6 {
            let base = Double(attempt)
            let p: @Sendable (Double?) -> Void = { v in progress(v.map { min(0.97, (base + $0) / Double(attempt + 1)) }) }
            let size = try await encodeVideo(src, ext: ext, info: info, videoK: videoK, audioK: audioK, shrink: shrink,
                                             out: out, work: work, duration: duration, progress: p)
            if size <= target { return }
            videoK = max(40, Int(Double(videoK) * Double(target) / Double(size) * 0.93))
            if attempt == 1, audioK > 32 { audioK = 32 }
            if attempt >= 2 { shrink *= 0.75 }
        }
    }

    private static func encodeVideo(_ src: URL, ext: String, info: FFmpeg.Probe, videoK: Int, audioK: Int, shrink: Double,
                                    out: URL, work: URL, duration: Double,
                                    progress: @escaping @Sendable (Double?) -> Void) async throws -> Int64 {
        // Fewer pixels when the bitrate is too thin for the original resolution.
        let fps = min(info.fps ?? 30, 60)
        var filters: [String] = []
        if let w = info.width, let h = info.height, w > 0, h > 0 {
            let bpp = Double(videoK) * 1000 / (Double(w * h) * fps)
            if bpp < 0.05 || shrink < 1 {
                let pixels = Double(videoK) * 1000 / (0.07 * fps)
                let scale = bpp < 0.05 ? min(1, (pixels / Double(w * h)).squareRoot()) : 1
                let nh = max(Int(144 * shrink) / 2 * 2, Int(Double(h) * scale * shrink) / 2 * 2)
                if nh < h { filters.append("scale=-2:\(nh):flags=lanczos") }
            }
        }
        var rate: [String] = []
        if fps > 30, videoK < 1_500 { rate = ["-r", "30"] }
        if fps > 15, shrink < 0.8 { rate = ["-r", "15"] }
        let vf = filters.isEmpty ? [] : ["-vf", filters.joined(separator: ",")]

        let aac = has("aac_at") ? "aac_at" : "aac"
        let v: [String], a: [String], container: [String]
        var twoPass = true
        switch ext {
        case "webm":
            v = ["-c:v", "libvpx-vp9", "-b:v", "\(videoK)k", "-deadline", "good", "-cpu-used", "4", "-row-mt", "1"]
            a = ["-c:a", "libopus", "-b:a", "\(audioK)k"]
            container = []
        case "avi":
            v = ["-c:v", "mpeg4", "-b:v", "\(videoK)k", "-tag:v", "XVID"]
            a = ["-c:a", "libmp3lame", "-b:a", "\(max(audioK, 32))k"]
            container = []
        case "wmv":
            v = ["-c:v", "wmv2", "-b:v", "\(videoK)k"]
            a = ["-c:a", "wmav2", "-b:a", "\(max(audioK, 32))k"]
            container = []
            twoPass = false
        default:
            if has("libx264") {
                v = ["-c:v", "libx264", "-preset", "medium", "-b:v", "\(videoK)k", "-pix_fmt", "yuv420p"]
            } else {
                v = H264.apple + ["-b:v", "\(videoK)k", "-pix_fmt", "yuv420p"]
                twoPass = false
            }
            a = ["-c:a", aac, "-b:a", "\(audioK)k"]
            container = ["mp4", "mov", "m4v"].contains(ext) ? ["-movflags", "+faststart"] : []
        }
        let audioMap: [String] = audioK > 0 ? ["-map", "0:a:0?"] : ["-an"]
        let maps: [String] = ["-map", "0:v:0"] + audioMap + ["-map_metadata", "0"]
        let audio: [String] = audioK > 0 ? a : []
        let video: [String] = vf + rate + v

        if twoPass {
            let log = work.appendingPathComponent("pass").path
            do {
                let head: [String] = ["-hide_banner", "-nostdin", "-y", "-i", src.path, "-map", "0:v:0"]
                let pass1Tail: [String] = ["-pass", "1", "-passlogfile", log, "-an", "-f", "null",
                                           "-progress", "pipe:1", "-nostats", "/dev/null"]
                let pass1: [String] = head + video + pass1Tail
                try await FFmpeg.run(pass1, duration: duration) { p in progress(p.map { $0 * 0.45 }) }
                let pass2Flags: [String] = ["-pass", "2", "-passlogfile", log]
                let pass2: [String] = maps + video + pass2Flags + audio + container
                return try await encode(src, pass2, out: out, duration: duration) { p in progress(p.map { 0.45 + $0 * 0.55 }) }
            } catch {
                Log.write("two-pass failed, trying one pass: \(error.localizedDescription)")
            }
        }
        let single: [String] = maps + video + audio + container
        return try await encode(src, single, out: out, duration: duration, progress: progress)
    }

    // Animated GIF

    static func gif(_ src: URL, target: Int64, out: URL, progress: @escaping @Sendable (Double?) -> Void) async throws {
        let info = FFmpeg.probe(src)
        let fps0 = min(info.fps ?? 15, 20)
        struct Rung { let fps: Double; let scale: Double; let colors: Int }
        let ladder: [Rung] = [
            Rung(fps: fps0, scale: 1.0, colors: 256), Rung(fps: min(fps0, 15), scale: 0.85, colors: 256),
            Rung(fps: min(fps0, 12), scale: 0.7, colors: 192), Rung(fps: 10, scale: 0.6, colors: 128),
            Rung(fps: 10, scale: 0.5, colors: 128), Rung(fps: 8, scale: 0.4, colors: 96),
            Rung(fps: 8, scale: 0.32, colors: 64), Rung(fps: 6, scale: 0.25, colors: 48),
        ]
        func args(_ r: Rung) -> [String] {
            let filter = "fps=\(r.fps),scale=trunc(iw*\(r.scale)/2)*2:-2:flags=lanczos,split[a][b];"
                + "[a]palettegen=max_colors=\(r.colors):stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4"
            return ["-vf", filter, "-loop", "0"]
        }
        var lo = 0, hi = ladder.count - 1, best: Int?
        var tries = 0.0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let done = tries
            let size = try await encode(src, args(ladder[mid]), out: out, duration: info.duration) { p in
                progress(p.map { min(0.95, (done + $0) / 4) })
            }
            tries += 1
            if size <= target { best = mid; hi = mid - 1 } else { lo = mid + 1 }
        }
        _ = try await encode(src, args(ladder[best ?? ladder.count - 1]), out: out, duration: info.duration) { _ in progress(0.97) }
    }
}
