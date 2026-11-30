import Foundation
import AVFoundation

// MARK: - Capabilities

enum MediaCapabilities {
    /// The ffmpeg inside Orbit.app, so every Mac behaves the same. The others are only for running
    /// Orbit's sources outside the app (like the film stage).
    static let ffmpegPath: String? = {
        [Bundle.main.bundlePath + "/Contents/Helpers/ffmpeg",
         "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    static let encoders: Set<String> = {
        guard let path = ffmpegPath else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-hide_banner", "-encoders"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var set = Set<String>()
        var started = false
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("------") { started = true; continue }
            guard started else { continue }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count >= 2 { set.insert(String(parts[1])) }
        }
        return set
    }()

    static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = encoders }
    }

    static var hasFFmpeg: Bool { ffmpegPath != nil }
    static func has(_ encoder: String) -> Bool { encoders.contains(encoder) }

    static func canProduce(_ f: TargetFormat) -> Bool {
        guard hasFFmpeg else {
            // Native AVFoundation fallback.
            return ["m4a", "mp4", "mov", "m4v"].contains(f.id)
        }
        switch f.id {
        case "mp3": return has("libmp3lame")
        case "ogg": return has("libvorbis") || has("vorbis")
        case "opus": return has("libopus")
        case "wma": return has("wmav2")
        case "flac": return has("flac")
        case "alac": return has("alac") || has("alac_at")
        case "m4a", "aac": return has("aac") || has("aac_at")
        case "wav", "aiff": return true
        case "mp4", "mov", "m4v", "mkv": return has("libx264") || has("h264_videotoolbox")
        case "webm": return has("libvpx-vp9") || has("libvpx")
        case "avi": return has("mpeg4")
        case "wmv": return has("wmv2")
        case "vgif": return has("gif")
        default: return false
        }
    }
}

// MARK: - Converter

enum MediaConverter {

    static func convert(_ src: URL, to format: TargetFormat, outDir: URL, base: String,
                        progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        let out = outDir.appendingPathComponent(base).appendingPathExtension(format.ext)
        if MediaCapabilities.hasFFmpeg {
            try await FFmpeg.convert(src, to: format, out: out, progress: progress)
        } else {
            try await NativeMedia.convert(src, to: format, out: out, progress: progress)
        }
        return out
    }
}

// MARK: - ffmpeg

enum FFmpeg {
    struct Probe {
        var duration: Double?
        var videoCodec: String?
        var audioCodec: String?
        var width: Int?
        var height: Int?
        var fps: Double?
        var sampleRate: Int?
        var channels: Int?
        var audioKbps: Int?
        var totalKbps: Int?
    }

    private static func firstMatch(_ pattern: String, in s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: s).map { String(s[$0]) } }
    }

    static func probe(_ url: URL) -> Probe {
        var info = Probe()
        guard let path = MediaCapabilities.ffmpegPath else { return info }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-hide_banner", "-nostdin", "-i", url.path]
        let pipe = Pipe()
        p.standardError = pipe
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return info }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("Duration:"), info.duration == nil {
                let v = l.dropFirst("Duration:".count).split(separator: ",").first?.trimmingCharacters(in: .whitespaces) ?? ""
                info.duration = parseTime(v)
                if let b = firstMatch("bitrate: (\\d+) kb/s", in: l)?.first { info.totalKbps = Int(b) }
            }
            if l.hasPrefix("Stream #") {
                if let r = l.range(of: "Video: "), info.videoCodec == nil, !l.contains("(attached pic)") {
                    info.videoCodec = codecName(l[r.upperBound...])
                    if let wh = firstMatch(", (\\d{2,5})x(\\d{2,5})", in: l), wh.count == 2 {
                        info.width = Int(wh[0]); info.height = Int(wh[1])
                    }
                    if let f = firstMatch("([\\d.]+) fps", in: l)?.first { info.fps = Double(f) }
                } else if let r = l.range(of: "Audio: "), info.audioCodec == nil {
                    info.audioCodec = codecName(l[r.upperBound...])
                    if let hz = firstMatch("(\\d+) Hz", in: l)?.first { info.sampleRate = Int(hz) }
                    if l.contains(" mono") { info.channels = 1 }
                    else if l.contains(" stereo") { info.channels = 2 }
                    else if let c = firstMatch(" (\\d)\\.(\\d)", in: l), c.count == 2 { info.channels = (Int(c[0]) ?? 2) + (Int(c[1]) ?? 0) }
                    if let b = firstMatch("(\\d+) kb/s", in: l)?.first { info.audioKbps = Int(b) }
                }
            }
        }
        return info
    }

    private static func codecName(_ s: Substring) -> String {
        String(s.prefix { $0 != " " && $0 != "," }).lowercased()
    }

    private static func parseTime(_ s: String) -> Double? {
        let parts = s.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }

    static func convert(_ src: URL, to f: TargetFormat, out: URL, progress: @escaping @Sendable (Double?) -> Void) async throws {
        let info = probe(src)
        let has = MediaCapabilities.has
        let aacEncoder = has("aac_at") ? "aac_at" : "aac"
        let h264 = H264.args(.convert, info: info)
        let vMap = ["-map", "0:v:0", "-map", "0:a?"]
        let v = info.videoCodec ?? "", a = info.audioCodec ?? ""

        var plans: [[String]] = []

        switch f.group {
        case .audio:
            if a.isEmpty && info.videoCodec != nil { throw HaloError("This video has no audio track.") }
            var args = ["-map", "0:a:0", "-vn", "-map_metadata", "0"]
            switch f.id {
            case "mp3": args += ["-c:a", "libmp3lame", "-q:a", "2", "-id3v2_version", "3"]
            case "wav": args += ["-c:a", "pcm_s16le"]
            case "aiff": args += ["-c:a", "pcm_s16be"]
            case "m4a": args += ["-c:a", aacEncoder, "-b:a", "256k", "-movflags", "+faststart"]
            case "aac": args += ["-c:a", aacEncoder, "-b:a", "256k", "-f", "adts"]
            case "flac": args += ["-c:a", "flac"]
            case "ogg":
                args += has("libvorbis") ? ["-c:a", "libvorbis", "-q:a", "6"]
                                         : ["-c:a", "vorbis", "-strict", "-2", "-ac", "2", "-b:a", "224k"]
            case "opus": args += ["-c:a", "libopus", "-b:a", "160k"]
            case "alac": args += ["-c:a", has("alac") ? "alac" : "alac_at"]
            case "wma": args += ["-c:a", "wmav2", "-b:a", "192k"]
            default: throw HaloError("Unsupported audio format.")
            }
            plans = [args]

        case .video:
            switch f.id {
            case "mp4", "m4v":
                let copyable = ["h264", "hevc"].contains(v) && (a.isEmpty || ["aac", "mp3", "alac", "ac3"].contains(a))
                let tag = v == "hevc" ? ["-tag:v", "hvc1"] : []
                let container = ["-f", "mp4", "-movflags", "+faststart"]
                if copyable { plans.append(vMap + ["-c", "copy"] + tag + container) }
                plans.append(vMap + h264 + ["-c:a", aacEncoder, "-b:a", "192k"] + container)
            case "mov":
                let copyable = ["h264", "hevc", "prores", "mjpeg"].contains(v)
                    && (a.isEmpty || a == "aac" || a == "alac" || a == "mp3" || a.hasPrefix("pcm_"))
                let tag = v == "hevc" ? ["-tag:v", "hvc1"] : []
                if copyable { plans.append(vMap + ["-c", "copy"] + tag) }
                plans.append(vMap + h264 + ["-c:a", aacEncoder, "-b:a", "192k"])
            case "mkv":
                plans.append(["-map", "0:v", "-map", "0:a?", "-c", "copy"])
                plans.append(vMap + h264 + ["-c:a", aacEncoder, "-b:a", "192k"])
            case "webm":
                let copyable = ["vp8", "vp9", "av1"].contains(v) && (a.isEmpty || a == "opus" || a == "vorbis")
                if copyable { plans.append(vMap + ["-c", "copy"]) }
                let vp = has("libvpx-vp9")
                    ? ["-c:v", "libvpx-vp9", "-crf", "33", "-b:v", "0", "-deadline", "good", "-cpu-used", "5", "-row-mt", "1"]
                    : ["-c:v", "libvpx", "-crf", "10", "-b:v", "2M"]
                let au = has("libopus") ? ["-c:a", "libopus", "-b:a", "128k"] : ["-c:a", "vorbis", "-strict", "-2", "-ac", "2"]
                plans.append(vMap + vp + au)
            case "avi":
                let au = has("libmp3lame") ? ["-c:a", "libmp3lame", "-q:a", "3"] : ["-c:a", "pcm_s16le"]
                plans.append(vMap + ["-c:v", "mpeg4", "-q:v", "3", "-tag:v", "XVID"] + au)
            case "wmv":
                plans.append(vMap + ["-vf", "crop=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "wmv2", "-b:v", "6M", "-c:a", "wmav2", "-b:a", "192k"])
            case "vgif":
                plans.append(["-map", "0:v:0", "-an", "-vf",
                              "fps=15,scale='min(720,iw)':-2:flags=lanczos,split[s0][s1];[s0]palettegen=stats_mode=diff[p];[s1][p]paletteuse=dither=sierra2_4a",
                              "-loop", "0"])
            default:
                throw HaloError("Unsupported video format.")
            }
        default:
            throw HaloError("Unsupported format.")
        }

        var lastError: Error = HaloError("Conversion failed.")
        for plan in plans {
            try? FileManager.default.removeItem(at: out)
            do {
                try await run(["-hide_banner", "-nostdin", "-y", "-i", src.path] + plan +
                              ["-progress", "pipe:1", "-nostats", out.path],
                              duration: info.duration, progress: progress)
                return
            } catch {
                lastError = error
                Log.write("ffmpeg plan failed: \(plan) — \(error.localizedDescription)")
            }
        }
        throw lastError
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var tail = Data()
        func append(_ d: Data) {
            lock.lock(); defer { lock.unlock() }
            tail.append(d)
            if tail.count > 16_384 { tail = tail.suffix(8_192) }
        }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: tail, as: UTF8.self) }
    }

    static func run(_ args: [String], duration: Double?, progress: @escaping @Sendable (Double?) -> Void) async throws {
        guard let path = MediaCapabilities.ffmpegPath else { throw HaloError("ffmpeg isn't installed.") }
        let errors = Collector()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                guard !d.isEmpty else { return }
                guard let duration, duration > 0 else { progress(nil); return }
                for line in String(decoding: d, as: UTF8.self).split(separator: "\n") {
                    if line.hasPrefix("out_time_us=") || line.hasPrefix("out_time_ms=") {
                        if let us = Double(line.split(separator: "=").last ?? "") {
                            progress(min(1, max(0, us / 1_000_000 / duration)))
                        }
                    }
                }
            }
            err.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if !d.isEmpty { errors.append(d) }
            }
            p.terminationHandler = { proc in
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                if proc.terminationStatus == 0 {
                    cont.resume()
                } else {
                    let lines = errors.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    let meaningful = lines.last { !$0.isEmpty && !$0.hasPrefix("[out#") && !$0.contains("Conversion failed") }
                    cont.resume(throwing: HaloError(meaningful.map { String($0) } ?? "ffmpeg failed."))
                }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }
}

// MARK: - H.264

/// H.264 settings: Apple's encoder in the bundled ffmpeg, x264 if an outside ffmpeg has it.
enum H264 {
    enum Use { case convert, edit, preview }

    static func args(_ use: Use, info: FFmpeg.Probe) -> [String] {
        if MediaCapabilities.has("libx264") {
            let (preset, crf) = switch use {
            case .convert: ("veryfast", "20")
            case .edit: ("medium", "18")
            case .preview: ("ultrafast", "26")
            }
            return ["-c:v", "libx264", "-preset", preset, "-crf", crf, "-pix_fmt", "yuv420p"]
        }
        return apple + rate(use, info) + ["-pix_fmt", "yuv420p"]
    }

    /// `allow_sw`: Macs (and picture sizes) the hardware encoder can't handle use Apple's software one.
    /// The keyframe spacing and B-frames keep sizes close to the bitrate asked for (the default is a keyframe every 12).
    static let apple = ["-c:v", "h264_videotoolbox", "-allow_sw", "1", "-g", "120", "-bf", "2"]

    private static func rate(_ use: Use, _ info: FFmpeg.Probe) -> [String] {
        #if arch(arm64)
        return ["-q:v", use == .preview ? "50" : use == .edit ? "70" : "65"]
        #else
        // Intel's encoder has no constant-quality mode, so pick a bitrate from the picture size.
        let pixels = Double((info.width ?? 1920) * (info.height ?? 1080)) * min(info.fps ?? 30, 60)
        let perPixel = use == .preview ? 0.06 : use == .edit ? 0.2 : 0.15
        return ["-b:v", "\(max(400, Int(pixels * perPixel / 1000)))k"]
        #endif
    }
}

// MARK: - AVFoundation fallback

enum NativeMedia {
    static func convert(_ src: URL, to f: TargetFormat, out: URL, progress: @escaping @Sendable (Double?) -> Void) async throws {
        let asset = AVURLAsset(url: src)
        let preset: String
        let type: AVFileType
        switch f.id {
        case "m4a": preset = AVAssetExportPresetAppleM4A; type = .m4a
        case "mp4": preset = AVAssetExportPresetHighestQuality; type = .mp4
        case "mov": preset = AVAssetExportPresetHighestQuality; type = .mov
        case "m4v": preset = AVAssetExportPresetHighestQuality; type = .m4v
        default: throw HaloError("This copy of Orbit is missing a part it needs for \(f.label). Download it again.")
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw HaloError("This file can't be converted to \(f.label).")
        }
        progress(nil)
        try await session.export(to: out, as: type)
    }
}
