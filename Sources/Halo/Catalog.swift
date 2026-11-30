import SwiftUI
import UniformTypeIdentifiers
import ImageIO

enum FileCategory: String {
    case image, pdf, document, audio, video, folder, other

    static let documentExts: Set<String> = ["docx", "doc", "rtf", "odt", "txt", "text", "html", "htm", "md", "markdown",
                                            "webarchive", "xml", "csv"]

    static let audioExts: Set<String> = ["mp3", "wav", "wave", "m4a", "aac", "flac", "aif", "aiff", "aifc", "ogg", "oga",
                                         "opus", "wma", "caf", "amr", "ape", "wv", "mka", "m4b", "m4r", "alac", "ac3"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "3gp",
                                         "3g2", "ts", "mts", "m2ts", "ogv", "vob", "asf", "qt"]
    static let imageExts: Set<String> = ["jpg", "jpeg", "jpe", "png", "heic", "heif", "hif", "webp", "avif", "tif", "tiff",
                                         "gif", "bmp", "jp2", "j2k", "psd", "ico", "icns", "tga", "exr", "dng", "cr2",
                                         "cr3", "nef", "arw", "orf", "raf", "rw2"]

    static func of(_ url: URL) -> FileCategory {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey])
        if values?.isDirectory == true {
            // Apps, bundles and other packages aren't folders as far as Halo is concerned.
            return values?.isPackage == true ? .other : .folder
        }
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return .pdf }
        if documentExts.contains(ext) { return .document }
        if audioExts.contains(ext) { return .audio }
        if videoExts.contains(ext) { return .video }
        if imageExts.contains(ext) { return .image }
        if let t = values?.contentType {
            if t.conforms(to: .pdf) { return .pdf }
            if t.conforms(to: .svg) { return .other }
            if t.conforms(to: .image) { return .image }
            if t.conforms(to: .audio) { return .audio }
            if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
            if t.conforms(to: .rtf) || t.conforms(to: .html) || t.conforms(to: .plainText) { return .document }
        }
        return .other
    }
}

enum FormatGroup: String {
    case image, document, audio, video

    var tint: Color {
        switch self {
        case .image: return Color(red: 0.25, green: 0.72, blue: 1.0)
        case .document: return Color(red: 1.0, green: 0.62, blue: 0.22)
        case .audio: return Color(red: 1.0, green: 0.33, blue: 0.62)
        case .video: return Color(red: 0.62, green: 0.42, blue: 1.0)
        }
    }

    var symbol: String {
        switch self {
        case .image: return "photo"
        case .document: return "doc.text"
        case .audio: return "waveform"
        case .video: return "film"
        }
    }
}

struct TargetFormat: Hashable {
    let id: String
    let ext: String
    let label: String
    let name: String
    let group: FormatGroup
}

enum HaloActionKind: Hashable {
    case convert(TargetFormat)
    case compress, rename, share, undo
    case unzip         // a single .zip: extract it beside itself
    case shrink        // compress a file to a chosen size, keeping its format
    case crop          // crop an image / PDF pages (also page delete)
    case trimAudio     // cut an audio file (trim, split, delete clips)
    case videoMore     // "•••" on videos: reveals cropVideo + trimVideo
    case cropVideo     // crop the picture of a whole video
    case trimVideo     // cut a video's timeline in the audio editor
    case merge         // combine several images / PDFs / documents into one PDF
}

struct HaloAction: Identifiable, Hashable {
    let id: String
    let kind: HaloActionKind
    let title: String
    let caption: String
    let symbol: String?
    let tint: Color

    static func convert(_ f: TargetFormat) -> HaloAction {
        HaloAction(id: "convert.\(f.id)", kind: .convert(f), title: f.label,
                   caption: "Convert to \(f.name)", symbol: nil, tint: f.group.tint)
    }

    var isConvert: Bool { if case .convert = kind { return true } else { return false } }

    static let compress = HaloAction(id: "compress", kind: .compress, title: "", caption: "Compress",
                                     symbol: "doc.zipper", tint: Color(red: 0.45, green: 0.85, blue: 0.6))
    static let unzip = HaloAction(id: "unzip", kind: .unzip, title: "", caption: "Unzip",
                                  symbol: "halo.unzip", tint: Color(red: 0.45, green: 0.85, blue: 0.6))
    static let rename = HaloAction(id: "rename", kind: .rename, title: "", caption: "Rename",
                                   symbol: "character.cursor.ibeam", tint: Color(red: 0.55, green: 0.7, blue: 1.0))
    static let undo = HaloAction(id: "undo", kind: .undo, title: "", caption: "Undo conversion",
                                 symbol: "arrow.uturn.backward", tint: Color.white)
    static let shrink = HaloAction(id: "shrink", kind: .shrink, title: "", caption: "Compress to size…",
                                   symbol: "halo.compress", tint: Color.white)
    static let crop = HaloAction(id: "crop", kind: .crop, title: "", caption: "Crop…",
                                 symbol: "crop", tint: Color.white)
    static let trimAudio = HaloAction(id: "trimAudio", kind: .trimAudio, title: "", caption: "Crop audio…",
                                      symbol: "halo.audiocrop", tint: Color.white)
    static let videoMore = HaloAction(id: "videoMore", kind: .videoMore, title: "", caption: "More",
                                      symbol: "ellipsis", tint: Color.white)
    static let cropVideo = HaloAction(id: "cropVideo", kind: .cropVideo, title: "", caption: "Crop picture…",
                                      symbol: "crop", tint: Color.white)
    static let trimVideo = HaloAction(id: "trimVideo", kind: .trimVideo, title: "", caption: "Edit video…",
                                      symbol: "halo.audiocrop", tint: Color.white)
    static let merge = HaloAction(id: "merge", kind: .merge, title: "", caption: "Merge into PDF…",
                                  symbol: "halo.merge", tint: Color.white)
    static let share = HaloAction(id: "share", kind: .share, title: "", caption: "Share…",
                                  symbol: "square.and.arrow.up", tint: Color(red: 0.35, green: 0.6, blue: 1.0))
}

// MARK: - Formats

enum Formats {
    static func f(_ id: String, _ ext: String, _ label: String, _ name: String, _ g: FormatGroup) -> TargetFormat {
        TargetFormat(id: id, ext: ext, label: label, name: name, group: g)
    }

    // Images
    static let jpg = f("jpg", "jpg", "JPG", "JPEG", .image)
    static let png = f("png", "png", "PNG", "PNG", .image)
    static let heic = f("heic", "heic", "HEIC", "HEIC", .image)
    static let webp = f("webp", "webp", "WEBP", "WebP", .image)
    static let avif = f("avif", "avif", "AVIF", "AVIF", .image)
    static let tiff = f("tiff", "tiff", "TIFF", "TIFF", .image)
    static let gif = f("gif", "gif", "GIF", "GIF", .image)
    static let bmp = f("bmp", "bmp", "BMP", "BMP", .image)
    static let pdf = f("pdf", "pdf", "PDF", "PDF", .document)

    // Documents
    static let docx = f("docx", "docx", "DOCX", "Word Document", .document)
    static let doc = f("doc", "doc", "DOC", "Word 97 Document", .document)
    static let rtf = f("rtf", "rtf", "RTF", "Rich Text", .document)
    static let txt = f("txt", "txt", "TXT", "Plain Text", .document)
    static let odt = f("odt", "odt", "ODT", "OpenDocument Text", .document)
    static let html = f("html", "html", "HTML", "Web Page", .document)
    static let md = f("md", "md", "MD", "Markdown", .document)

    // Audio
    static let mp3 = f("mp3", "mp3", "MP3", "MP3", .audio)
    static let wav = f("wav", "wav", "WAV", "WAV", .audio)
    static let m4a = f("m4a", "m4a", "M4A", "M4A (AAC)", .audio)
    static let aac = f("aac", "aac", "AAC", "AAC", .audio)
    static let flac = f("flac", "flac", "FLAC", "FLAC", .audio)
    static let aiff = f("aiff", "aiff", "AIFF", "AIFF", .audio)
    static let ogg = f("ogg", "ogg", "OGG", "Ogg Vorbis", .audio)
    static let opus = f("opus", "opus", "OPUS", "Opus", .audio)
    static let alac = f("alac", "m4a", "ALAC", "Apple Lossless", .audio)
    static let wma = f("wma", "wma", "WMA", "Windows Media Audio", .audio)

    // Video
    static let mp4 = f("mp4", "mp4", "MP4", "MP4", .video)
    static let mov = f("mov", "mov", "MOV", "QuickTime Movie", .video)
    static let m4v = f("m4v", "m4v", "M4V", "M4V", .video)
    static let mkv = f("mkv", "mkv", "MKV", "Matroska", .video)
    static let webm = f("webm", "webm", "WEBM", "WebM", .video)
    static let avi = f("avi", "avi", "AVI", "AVI", .video)
    static let wmv = f("wmv", "wmv", "WMV", "Windows Media Video", .video)
    static let vgif = f("vgif", "gif", "GIF", "Animated GIF", .video)

    static func normalizedExt(_ url: URL) -> String {
        let e = url.pathExtension.lowercased()
        switch e {
        case "jpeg", "jpe": return "jpg"
        case "tif": return "tiff"
        case "heif", "hif": return "heic"
        case "aif", "aifc": return "aiff"
        case "wave": return "wav"
        case "htm": return "html"
        case "markdown": return "md"
        case "text": return "txt"
        default: return e
        }
    }

    static let imageIOWritable: Set<String> = {
        Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    }()

    static func imageTargets(excluding ext: String, includePDF: Bool) -> [TargetFormat] {
        var list = [jpg, png, heic, webp, avif, tiff, gif, bmp]
        if !imageIOWritable.contains("public.avif") { list.removeAll { $0.id == "avif" } }
        if !imageIOWritable.contains("public.heic") { list.removeAll { $0.id == "heic" } }
        if includePDF { list.append(pdf) }
        return list.filter { $0.ext != ext }
    }

    static let documentTargets: [TargetFormat] = [docx, doc, rtf, txt, odt, html, md]

    static func documentTargets(excluding ext: String) -> [TargetFormat] {
        (documentTargets + [pdf]).filter { $0.ext != ext }
    }

    static func audioTargets(excluding ext: String) -> [TargetFormat] {
        let all = [mp3, wav, m4a, aac, flac, aiff, ogg, opus, alac, wma]
        return all.filter { MediaCapabilities.canProduce($0) && !($0.ext == ext && $0.id != "alac") }
    }

    static func videoTargets(excluding ext: String) -> [TargetFormat] {
        let all = [mp4, mov, m4v, mkv, webm, avi, wmv, vgif]
        return all.filter { MediaCapabilities.canProduce($0) && $0.ext != ext }
    }
}

// MARK: - Catalog

struct RingSpec: Identifiable {
    let id: Int
    let actions: [HaloAction]
    let title: String?
}

enum ActionCatalog {
    static func rings(for url: URL) -> (FileCategory, [RingSpec]) {
        let category = FileCategory.of(url)
        let ext = Formats.normalizedExt(url)
        func ring(_ id: Int, _ formats: [TargetFormat], _ title: String?) -> RingSpec {
            RingSpec(id: id, actions: formats.map(HaloAction.convert), title: title)
        }
        var rings: [RingSpec]
        switch category {
        case .image:
            rings = [ring(0, Formats.imageTargets(excluding: ext, includePDF: true), nil)]
        case .pdf:
            rings = [ring(0, Formats.imageTargets(excluding: "", includePDF: false), "Images"),
                     ring(1, Formats.documentTargets, "Documents")]
        case .document:
            rings = [ring(0, Formats.documentTargets(excluding: ext), nil)]
        case .audio:
            rings = [ring(0, Formats.audioTargets(excluding: ext), nil)]
        case .video:
            rings = [ring(0, Formats.videoTargets(excluding: ext), "Video"),
                     ring(1, Formats.audioTargets(excluding: ""), "Audio")]
        case .folder, .other:
            // A zip unzips rather than zipping again.
            if ext == "zip" { return (category, [RingSpec(id: 0, actions: [.unzip, .rename, .share], title: nil)]) }
            // Folders, apps and anything Orbit can't convert: compress, rename, share.
            return (category, [itemRing])
        }
        rings = rings.filter { !$0.actions.isEmpty }
        if rings.isEmpty { return (category, [itemRing]) }
        // A file Halo just produced gets an undo button at the top of the inner ring.
        if UndoStore.shared.record(forOutput: url) != nil, let first = rings.first {
            rings[0] = RingSpec(id: first.id, actions: [.undo] + first.actions, title: first.title)
        }
        return (category, rings)
    }

    /// What every item can do, whatever it is (the folder options). With several items,
    /// rename opens find-and-replace and compress makes one archive.
    static let itemRing = RingSpec(id: 0, actions: [.compress, .rename, .share], title: nil)

    /// The small bubbles just outside the halo (single files only): compress-to-size at the
    /// bottom-right and the crop tool at the bottom-left. Returns the bubbles plus, for videos,
    /// the two choices the "•••" bubble opens into.
    static func cornerActions(for urls: [URL]) -> (bubbles: [HaloAction], children: [HaloAction]) {
        if urls.count > 1 {
            // Several files: merge (bottom-right) and, when the circle holds conversions,
            // find-and-replace rename (bottom-left).
            var bubbles: [HaloAction] = canMerge(urls) ? [.merge] : []
            if !rings(forMany: urls).1.flatMap(\.actions).contains(.rename) { bubbles.append(.rename) }
            return (bubbles, [])
        }
        guard urls.count == 1 else { return ([], []) }
        var bubbles: [HaloAction] = []
        let children: [HaloAction] = []
        if SizeCompressor.supports(urls[0]) { bubbles.append(.shrink) }
        switch MediaEditor.cropKind(of: urls[0]) {
        case .image?, .pdf?: bubbles.append(.crop)
        case .audio?: bubbles.append(.trimAudio)
        case .video?:
            bubbles.append(.trimVideo) // one editor: cut by the waveform + crop the picture
        case nil: break
        }
        return (bubbles, children)
    }

    /// Images, PDFs and text documents can be combined into one PDF.
    static func canMerge(_ urls: [URL]) -> Bool {
        urls.count > 1 && urls.allSatisfy { [.image, .pdf, .document].contains(FileCategory.of($0)) }
    }

    /// Every format a category can be offered, ignoring the file's own format.
    static func templateRings(_ c: FileCategory) -> [[TargetFormat]] {
        switch c {
        case .image: return [Formats.imageTargets(excluding: "", includePDF: true)]
        case .pdf: return [Formats.imageTargets(excluding: "", includePDF: false), Formats.documentTargets]
        case .document: return [Formats.documentTargets(excluding: "")]
        case .audio: return [Formats.audioTargets(excluding: "")]
        case .video: return [Formats.videoTargets(excluding: ""), Formats.audioTargets(excluding: "")]
        case .folder, .other: return []
        }
    }

    /// True when `url` is already in format `f` (so it's simply skipped when converting a batch to f).
    static func alreadyIs(_ url: URL, _ f: TargetFormat) -> Bool {
        let ext = Formats.normalizedExt(url)
        if f.id == "alac" { return false }
        if f.id == "vgif" { return ext == "gif" }
        return ext == f.ext
    }

    static func convertTargets(for url: URL) -> Set<String> {
        Set(rings(for: url).1.flatMap(\.actions).compactMap { a -> String? in
            if case .convert(let f) = a.kind { return f.id }
            return nil
        })
    }

    /// Options for a multi-selection: a format is offered when every file can convert to it or
    /// already is it, and at least one file needs converting. No common ground (or folders and
    /// unsupported items in the mix) → the folder options.
    static func rings(forMany urls: [URL]) -> (FileCategory, [RingSpec]) {
        if urls.count == 1 { return rings(for: urls[0]) }
        let categories = urls.map(FileCategory.of)
        if categories.allSatisfy({ $0 == .folder }) { return (.folder, [itemRing]) }
        if categories.contains(where: { $0 == .folder || $0 == .other }) { return (.other, [itemRing]) }

        let targets = urls.map(convertTargets(for:))
        func allowed(_ f: TargetFormat) -> Bool {
            var needsWork = false
            for (u, t) in zip(urls, targets) {
                if t.contains(f.id) { needsWork = true } else if !alreadyIs(u, f) { return false }
            }
            return needsWork
        }

        var result: [RingSpec] = []
        let unique = Set(categories)
        if unique.count == 1, let c = unique.first {
            for (i, ring) in templateRings(c).enumerated() {
                let fs = ring.filter(allowed)
                if !fs.isEmpty { result.append(RingSpec(id: i, actions: fs.map(HaloAction.convert), title: nil)) }
            }
        } else {
            var seen = Set<String>(), flat: [TargetFormat] = []
            for c in [FileCategory.image, .pdf, .document, .video, .audio] {
                for f in templateRings(c).flatMap({ $0 }) where !seen.contains(f.id) && allowed(f) {
                    seen.insert(f.id); flat.append(f)
                }
            }
            if !flat.isEmpty { result = [RingSpec(id: 0, actions: flat.map(HaloAction.convert), title: nil)] }
        }
        // Undo when every selected file came out of the same Halo batch.
        if !result.isEmpty, let first = UndoStore.shared.record(forOutput: urls[0]),
           urls.allSatisfy({ UndoStore.shared.record(forOutput: $0)?.batch == first.batch }) {
            result[0] = RingSpec(id: result[0].id, actions: [.undo] + result[0].actions, title: nil)
        }
        let category: FileCategory = unique.count == 1 ? unique.first! : .other
        // Nothing in common (say a PNG, a PDF and a WAV): the folder options. Merge, when
        // it applies, is still offered as the bubble outside the circle.
        if result.isEmpty { return (category, [itemRing]) }
        return (category, result)
    }
}
