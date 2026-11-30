import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import PDFKit

/// The file operations behind the crop / cut tools. Everything writes a new file in the same
/// format; the caller swaps it in with ConversionEngine.replace (original to the Trash, undoable).
enum MediaEditor {
    enum CropKind { case image, pdf, audio, video }

    static func cropKind(of url: URL) -> CropKind? {
        let ext = Formats.normalizedExt(url)
        switch FileCategory.of(url) {
        case .image:
            guard SizeCompressor.imageExts.contains(ext) else { return nil }
            if ext == "gif", isAnimated(url), !MediaCapabilities.hasFFmpeg { return nil }
            return .image
        case .pdf: return .pdf
        case .audio: return MediaCapabilities.hasFFmpeg && SizeCompressor.audioExts.contains(ext) ? .audio : nil
        case .video: return MediaCapabilities.hasFFmpeg && SizeCompressor.videoExts.contains(ext) ? .video : nil
        default: return nil
        }
    }

    static func isAnimated(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(src) > 1
    }

    /// Writes the result next to the original (same volume) and swaps it in.
    static func produceAndReplace(_ url: URL, _ work: (URL) async throws -> Void) async throws -> URL {
        let fm = FileManager.default
        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: dir) }
        let out = dir.appendingPathComponent(url.lastPathComponent)
        try await work(out)
        guard SizeCompressor.fileSize(out) > 0 else { throw HaloError("Saving produced an empty file.") }
        return try ConversionEngine.replace(original: url, with: out)
    }

    // MARK: Images

    /// `rect` is normalised (0…1) with a top-left origin, in the image as displayed.
    static func cropImage(_ src: URL, rect: CGRect, out: URL) async throws {
        let ext = Formats.normalizedExt(src)
        if ext == "gif", isAnimated(src) {
            let info = FFmpeg.probe(src)
            guard let w = info.width, let h = info.height else { throw HaloError("Couldn't read this GIF.") }
            let px = pixelRect(rect, width: w, height: h, even: false)
            let filter = "crop=\(Int(px.width)):\(Int(px.height)):\(Int(px.minX)):\(Int(px.minY)),"
                + "split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=sierra2_4a"
            try await FFmpeg.run(["-hide_banner", "-nostdin", "-y", "-i", src.path, "-vf", filter, "-loop", "0", out.path],
                                 duration: nil, progress: { _ in })
            return
        }
        let loaded = try ImageConverter.load(src)
        let px = pixelRect(rect, width: loaded.image.width, height: loaded.image.height, even: false)
        guard let cropped = loaded.image.cropping(to: px) else { throw HaloError("Couldn't crop the image.") }
        var meta = loaded.metadata
        if var exif = meta[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = cropped.width
            exif[kCGImagePropertyExifPixelYDimension] = cropped.height
            meta[kCGImagePropertyExifDictionary] = exif
        }
        try ImageConverter.write(cropped, ext: ext, to: out, metadata: meta, dpi: loaded.dpi)
    }

    static func pixelRect(_ r: CGRect, width: Int, height: Int, even: Bool) -> CGRect {
        let W = Double(width), H = Double(height)
        var x = (Double(r.minX) * W).rounded(), y = (Double(r.minY) * H).rounded()
        var w = (Double(r.width) * W).rounded(), h = (Double(r.height) * H).rounded()
        x = min(max(0, x), W - 1); y = min(max(0, y), H - 1)
        w = min(max(1, w), W - x); h = min(max(1, h), H - y)
        if even {
            w = max(2, (w / 2).rounded(.down) * 2); h = max(2, (h / 2).rounded(.down) * 2)
            x = (x / 2).rounded(.down) * 2; y = (y / 2).rounded(.down) * 2
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: PDF

    struct PageEdit {
        let index: Int
        /// Normalised, top-left origin, as the page is displayed (rotation applied).
        let crop: CGRect
    }

    static func editPDF(_ src: URL, pages: [PageEdit], out: URL) throws {
        guard let doc = PDFDocument(url: src) else { throw HaloError("This PDF couldn't be read.") }
        guard !pages.isEmpty else { throw HaloError("A PDF needs at least one page.") }
        let keep = Set(pages.map(\.index))
        for i in stride(from: doc.pageCount - 1, through: 0, by: -1) where !keep.contains(i) {
            doc.removePage(at: i)
        }
        for (j, edit) in pages.sorted(by: { $0.index < $1.index }).enumerated() {
            guard let page = doc.page(at: j) else { continue }
            let full = CGRect(x: 0, y: 0, width: 1, height: 1)
            if edit.crop.insetBy(dx: -0.0005, dy: -0.0005).contains(full) { continue }
            let box = page.bounds(for: .cropBox)
            let r = pageRect(edit.crop, rotation: page.rotation, box: box)
            page.setBounds(r, for: .mediaBox)
            page.setBounds(r, for: .cropBox)
        }
        guard doc.write(to: out) else { throw HaloError("Couldn't save the PDF.") }
    }

    /// Maps a displayed (rotated, top-left origin) normalised rect into the page's own box space.
    static func pageRect(_ r: CGRect, rotation: Int, box: CGRect) -> CGRect {
        func toPage(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            let s: CGFloat, t: CGFloat
            switch ((rotation % 360) + 360) % 360 {
            case 90: s = v; t = u
            case 180: s = 1 - u; t = v
            case 270: s = 1 - v; t = 1 - u
            default: s = u; t = 1 - v
            }
            return CGPoint(x: box.minX + s * box.width, y: box.minY + t * box.height)
        }
        let a = toPage(r.minX, r.minY), b = toPage(r.maxX, r.maxY)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    // MARK: Video picture crop

    /// `rect` is in display pixels (rotation applied), even-sized.
    static func cropVideo(_ src: URL, rect: CGRect, out: URL, progress: @escaping @Sendable (Double?) -> Void) async throws {
        let info = FFmpeg.probe(src)
        let ext = Formats.normalizedExt(src)
        let vf = ["-vf", "crop=\(Int(rect.width)):\(Int(rect.height)):\(Int(rect.minX)):\(Int(rect.minY))"]
        let maps = ["-map", "0:v:0", "-map", "0:a?", "-map_metadata", "0"]
        var plans: [[String]] = [maps + vf + videoArgs(ext, info: info) + ["-c:a", "copy"] + containerArgs(ext)]
        plans.append(maps + vf + videoArgs(ext, info: info) + audioArgs(ext, kbps: 192) + containerArgs(ext))
        var lastError: Error = HaloError("Couldn't crop the video.")
        for plan in plans {
            do {
                try? FileManager.default.removeItem(at: out)
                try await FFmpeg.run(["-hide_banner", "-nostdin", "-y", "-i", src.path] + plan +
                                     ["-progress", "pipe:1", "-nostats", out.path],
                                     duration: info.duration, progress: progress)
                return
            } catch { lastError = error }
        }
        throw lastError
    }

    // MARK: Cutting audio / video

    /// Keeps only `keep` (seconds, in order) and joins them. Same format; video is re-encoded at high quality.
    static func cut(_ src: URL, keep: [ClosedRange<Double>], crop: CGRect? = nil, out: URL,
                    progress: @escaping @Sendable (Double?) -> Void) async throws {
        guard !keep.isEmpty else { throw HaloError("Nothing would be left.") }
        let info = FFmpeg.probe(src)
        let ext = Formats.normalizedExt(src)
        let isVideo = FileCategory.of(src) == .video
        let hasAudio = info.audioCodec != nil
        let hasVideo = isVideo && info.videoCodec != nil
        var graph: [String] = []
        var concatInputs = ""
        let cropFilter = crop.map { ",crop=\(Int($0.width)):\(Int($0.height)):\(Int($0.minX)):\(Int($0.minY))" } ?? ""
        for (i, r) in keep.enumerated() {
            let s = String(format: "%.4f", r.lowerBound), e = String(format: "%.4f", r.upperBound)
            if hasVideo {
                graph.append("[0:v:0]trim=start=\(s):end=\(e),setpts=PTS-STARTPTS\(cropFilter)[v\(i)]")
                concatInputs += "[v\(i)]"
            }
            if hasAudio {
                graph.append("[0:a:0]atrim=start=\(s):end=\(e),asetpts=PTS-STARTPTS[a\(i)]")
                concatInputs += "[a\(i)]"
            }
        }
        var maps: [String] = []
        if keep.count > 1 {
            var outs = ""
            if hasVideo { outs += "[vo]" }
            if hasAudio { outs += "[ao]" }
            graph.append("\(concatInputs)concat=n=\(keep.count):v=\(hasVideo ? 1 : 0):a=\(hasAudio ? 1 : 0)\(outs)")
            if hasVideo { maps += ["-map", "[vo]"] }
            if hasAudio { maps += ["-map", "[ao]"] }
        } else {
            if hasVideo { maps += ["-map", "[v0]"] }
            if hasAudio { maps += ["-map", "[a0]"] }
        }
        var codec: [String] = []
        if hasVideo { codec += videoArgs(ext, info: info) }
        if hasAudio { codec += isVideo ? audioArgs(ext, kbps: 192) : audioOnlyArgs(ext, info: info) }
        if isVideo { codec += containerArgs(ext) }
        let total = keep.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        try? FileManager.default.removeItem(at: out)
        try await FFmpeg.run(["-hide_banner", "-nostdin", "-y", "-i", src.path,
                              "-filter_complex", graph.joined(separator: ";")] + maps + ["-map_metadata", "0"] + codec +
                             ["-progress", "pipe:1", "-nostats", out.path],
                             duration: total, progress: progress)
    }

    private static func has(_ e: String) -> Bool { MediaCapabilities.has(e) }

    /// High-quality video encoder for a container.
    static func videoArgs(_ ext: String, info: FFmpeg.Probe) -> [String] {
        switch ext {
        case "webm":
            return ["-c:v", "libvpx-vp9", "-crf", "30", "-b:v", "0", "-deadline", "good", "-cpu-used", "4", "-row-mt", "1"]
        case "avi": return ["-c:v", "mpeg4", "-q:v", "3", "-tag:v", "XVID"]
        case "wmv": return ["-c:v", "wmv2", "-b:v", "6M"]
        default:
            return H264.args(.edit, info: info)
        }
    }

    static func audioArgs(_ ext: String, kbps: Int) -> [String] {
        let aac = has("aac_at") ? "aac_at" : "aac"
        switch ext {
        case "webm": return ["-c:a", "libopus", "-b:a", "\(min(kbps, 160))k"]
        case "avi": return ["-c:a", "libmp3lame", "-b:a", "\(kbps)k"]
        case "wmv": return ["-c:a", "wmav2", "-b:a", "\(kbps)k"]
        default: return ["-c:a", aac, "-b:a", "\(kbps)k"]
        }
    }

    static func containerArgs(_ ext: String) -> [String] {
        ["mp4", "mov", "m4v"].contains(ext) ? ["-movflags", "+faststart"] : []
    }

    /// Same codec as the source audio file, at about its original quality.
    static func audioOnlyArgs(_ ext: String, info: FFmpeg.Probe) -> [String] {
        let codec = info.audioCodec ?? ""
        switch ext {
        case "wav": return ["-c:a", codec.hasPrefix("pcm_") ? codec : "pcm_s16le"]
        case "aiff": return ["-c:a", codec.hasPrefix("pcm_") ? codec : "pcm_s16be"]
        case "flac": return ["-c:a", "flac"]
        case "m4a" where codec == "alac": return ["-c:a", has("alac") ? "alac" : "alac_at"]
        case "ogg" where has("libvorbis"): return ["-c:a", "libvorbis", "-q:a", "6"]   // any sample rate
        default:
            let kbps = min(320, max(96, info.audioKbps ?? 192))
            return MediaShrink.lossyArgs(ext: ext, kbps: kbps)
        }
    }

    // MARK: Preview helpers

    /// A URL AVPlayer can play: the file itself, or a quick temporary transcode for formats it can't.
    static func playableURL(for url: URL, isVideo: Bool) async throws -> URL {
        let asset = AVURLAsset(url: url)
        if (try? await asset.load(.isPlayable)) == true {
            let tracks = (try? await asset.load(.tracks)) ?? []
            if !tracks.isEmpty { return url }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HaloPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(isVideo ? "mp4" : "m4a")
        let info = FFmpeg.probe(url)
        let args: [String] = isVideo
            ? ["-map", "0:v:0", "-map", "0:a:0?"] + H264.args(.preview, info: info) + ["-c:a", "aac", "-b:a", "160k"]
            : ["-map", "0:a:0", "-vn", "-c:a", "aac", "-b:a", "192k"]
        try await FFmpeg.run(["-hide_banner", "-nostdin", "-y", "-i", url.path] + args +
                             ["-progress", "pipe:1", "-nostats", out.path],
                             duration: info.duration, progress: { _ in })
        return out
    }

    /// Deletes a temporary preview made by playableURL (no-op for the real file).
    static func discardPreview(_ url: URL?) {
        guard let url, url.path.contains("/HaloPreview/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// The picture size as shown (rotation applied).
    static func displaySize(of url: URL) async -> CGSize? {
        let asset = AVURLAsset(url: url)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, t) = try? await track.load(.naturalSize, .preferredTransform) {
            let r = CGRect(origin: .zero, size: size).applying(t)
            return CGSize(width: abs(r.width), height: abs(r.height))
        }
        let info = FFmpeg.probe(url)
        if let w = info.width, let h = info.height { return CGSize(width: w, height: h) }
        return nil
    }

    /// Loudness envelope: the peak of every 1/`perSecond` s, mono. Empty when there is no audio.
    static func peaks(_ url: URL, perSecond: Int) async throws -> [Float] {
        guard let path = MediaCapabilities.ffmpegPath else { throw HaloError("ffmpeg isn't installed.") }
        let samplesPerPeak = 16
        let rate = perSecond * samplesPerPeak
        let collector = PeakCollector(samplesPerPeak: samplesPerPeak)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[Float], Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["-hide_banner", "-nostdin", "-v", "error", "-i", url.path, "-map", "0:a:0", "-vn",
                           "-ac", "1", "-ar", "\(rate)", "-f", "f32le", "pipe:1"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if !d.isEmpty { collector.add(d) }
            }
            p.terminationHandler = { _ in
                out.fileHandleForReading.readabilityHandler = nil
                if let rest = try? out.fileHandleForReading.readToEnd(), !rest.isEmpty { collector.add(rest) }
                cont.resume(returning: collector.finish())
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }

    private final class PeakCollector: @unchecked Sendable {
        private let lock = NSLock()
        private let samplesPerPeak: Int
        private var peaks: [Float] = []
        private var current: Float = 0
        private var count = 0
        private var carry = Data()
        init(samplesPerPeak: Int) { self.samplesPerPeak = samplesPerPeak }

        func add(_ d: Data) {
            lock.lock(); defer { lock.unlock() }
            var data = carry + d
            let usable = data.count / 4 * 4
            carry = data.count > usable ? data.subdata(in: usable..<data.count) : Data()
            data = data.prefix(usable)
            data.withUnsafeBytes { raw in
                for v in raw.bindMemory(to: Float.self) {
                    current = max(current, abs(v))
                    count += 1
                    if count == samplesPerPeak { peaks.append(min(1, current)); current = 0; count = 0 }
                }
            }
        }

        func finish() -> [Float] {
            lock.lock(); defer { lock.unlock() }
            if count > 0 { peaks.append(min(1, current)) }
            return peaks
        }
    }
}
