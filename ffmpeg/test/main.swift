// Runs Orbit's own convert, compress, crop and cut code on test files with the bundled ffmpeg.
//   MediaTest <folder of test media> <scratch folder>
import Foundation
import AVFoundation

let dir = URL(fileURLWithPath: CommandLine.arguments[1]), scratch = URL(fileURLWithPath: CommandLine.arguments[2])
try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
setvbuf(stdout, nil, _IONBF, 0)
var pass = 0, failed: [String] = []
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    if ok { pass += 1 } else { failed.append(name); print("FAIL", name, detail) }
}
func kb(_ u: URL) -> Int { Int(SizeCompressor.fileSize(u) / 1000) }
/// Full decode with no errors.
func decodes(_ u: URL) -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: MediaCapabilities.ffmpegPath!)
    p.arguments = ["-v", "error", "-nostdin", "-i", u.path, "-map", "0:v:0?", "-map", "0:a:0?", "-c:v", "wrapped_avframe", "-c:a", "pcm_s16le", "-f", "null", "/dev/null"]
    let e = Pipe(); p.standardError = e; try! p.run()
    let d = e.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return p.terminationStatus == 0 && d.isEmpty ? "" : String(decoding: d.prefix(160), as: UTF8.self) + " exit \(p.terminationStatus)"
}
func plays(_ u: URL) async -> Bool { (try? await AVURLAsset(url: u).load(.isPlayable)) == true }

Task {
    print("ffmpeg:", MediaCapabilities.ffmpegPath ?? "none", "| encoders:", MediaCapabilities.encoders.count)
    for f in [Formats.mp3, Formats.wav, Formats.m4a, Formats.aac, Formats.flac, Formats.aiff, Formats.ogg, Formats.opus, Formats.alac, Formats.wma, Formats.mp4, Formats.mov, Formats.m4v, Formats.mkv, Formats.webm, Formats.avi, Formats.wmv, Formats.vgif] { check("offers \(f.id)", MediaCapabilities.canProduce(f)) }
    let files = (try! FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)).sorted { $0.path < $1.path }
    for src in files {
        let n = src.lastPathComponent, ext = Formats.normalizedExt(src), cat = FileCategory.of(src)
        guard cat == .audio || cat == .video || ext == "gif" else { continue }
        let info = FFmpeg.probe(src)
        check("\(n) probe", info.duration != nil || ext == "gif")
        let targets = ext == "gif" ? [] : Formats.audioTargets(excluding: ext) + (cat == .video ? Formats.videoTargets(excluding: ext) : [])
        for f in targets where !(f.group == .audio && info.audioCodec == nil) {
            do {
                let out = try await MediaConverter.convert(src, to: f, outDir: scratch, base: "c-\(n)-\(f.id)", progress: { _ in })
                let bad = decodes(out); check("\(n) → \(f.id)", bad.isEmpty, bad)
                let d = FFmpeg.probe(out).duration ?? 0
                if f.id != "vgif" { check("\(n) → \(f.id) length", abs(d - info.duration!) < 0.35, "\(d) vs \(info.duration!)") }
                if ["mp4", "mov", "m4v", "m4a", "alac", "mp3"].contains(f.id) { let pl = await plays(out); check("\(n) → \(f.id) plays in macOS", pl) }
            } catch { check("\(n) → \(f.id)", false, error.localizedDescription) }
        }
        if let r = SizeCompressor.range(for: src) {
            for frac in [0.6, 0.3, 0.0] {
                let target = max(r.minimum, Int64(Double(r.original) * frac)), out = scratch.appendingPathComponent("s\(frac)-\(n)")
                do {
                    let t0 = Date()
                    try await SizeCompressor.compress(src, to: target, out: out, work: scratch, progress: { _ in })
                    let bad = decodes(out); check("\(n) compress \(frac)", bad.isEmpty, bad)
                    let got = SizeCompressor.fileSize(out)
                    check("\(n) compress \(frac) fits", got <= target, "\(got / 1000) KB > \(target / 1000) KB")
                    print("  size \(n): \(kb(src)) → \(got / 1000) KB (asked \(target / 1000)) \(String(format: "%.1fs", Date().timeIntervalSince(t0)))")
                } catch { check("\(n) compress \(frac)", false, error.localizedDescription) }
            }
        }
        guard let kind = MediaEditor.cropKind(of: src) else { continue }
        if kind == .image {
            let out = scratch.appendingPathComponent("x-\(n)")
            do { try await MediaEditor.cropImage(src, rect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5), out: out); let b = decodes(out); check("\(n) crop", b.isEmpty, b) }
            catch { check("\(n) crop", false, error.localizedDescription) }
            continue
        }
        let d = info.duration ?? 2
        do {
            let out = scratch.appendingPathComponent("t-\(n)")
            try await MediaEditor.cut(src, keep: [0.2...0.8, 1.2...(d - 0.3)], out: out, progress: { _ in })
            let b = decodes(out), got = FFmpeg.probe(out).duration ?? 0, want = 0.6 + d - 1.5
            check("\(n) cut", b.isEmpty, b); check("\(n) cut length", abs(got - want) < 0.35, "\(got) vs \(want)")
        } catch { check("\(n) cut", false, error.localizedDescription) }
        if kind == .video {
            do {
                let size = await MediaEditor.displaySize(of: src) ?? .zero
                let r = MediaEditor.pixelRect(CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.6), width: Int(size.width), height: Int(size.height), even: true)
                let out = scratch.appendingPathComponent("v-\(n)")
                try await MediaEditor.cropVideo(src, rect: r, out: out, progress: { _ in })
                let i = FFmpeg.probe(out), b = decodes(out)
                check("\(n) crop", b.isEmpty, b); check("\(n) crop size", i.width == Int(r.width) && i.height == Int(r.height), "\(i.width ?? 0)x\(i.height ?? 0)")
            } catch { check("\(n) crop", false, error.localizedDescription) }
        }
        do { let u = try await MediaEditor.playableURL(for: src, isVideo: kind == .video); let pl = await plays(u); check("\(n) preview", pl); if u != src { print("  preview made for \(n)") }; MediaEditor.discardPreview(u) }
        catch { check("\(n) preview", false, error.localizedDescription) }
        if info.audioCodec != nil { let pk = (try? await MediaEditor.peaks(src, perSecond: 50)) ?? []; check("\(n) waveform", (pk.max() ?? 0) > 0.01) }
    }
    print("passed \(pass), failed \(failed.count)"); exit(failed.isEmpty ? 0 : 1)
}
dispatchMain()
