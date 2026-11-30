import Foundation

enum ConversionEngine {

    /// Produces the converted file in a scratch folder on the same volume, then swaps it in for the original
    /// (the original goes to the Trash). Returns the final URL.
    static func convertAndReplace(_ file: URL, to format: TargetFormat, batch: UUID = UUID(),
                                  progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        let fm = FileManager.default
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer { try? fm.removeItem(at: work) }
        let produced = try await produce(file, to: format, outDir: work, progress: progress)
        return try replace(original: file, with: produced, batch: batch)
    }

    static func produce(_ file: URL, to format: TargetFormat, outDir: URL,
                        progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        let base = file.deletingPathExtension().lastPathComponent
        switch FileCategory.of(file) {
        case .image:
            return try ImageConverter.convert(file, to: format, outDir: outDir, base: base)
        case .document:
            return try DocumentConverter.convert(file, to: format, outDir: outDir, base: base)
        case .pdf:
            if format.group == .image {
                return try PDFConverter.toImages(file, format: format, outDir: outDir, base: base, progress: progress)
            }
            return try PDFConverter.toDocument(file, format: format, outDir: outDir, base: base, progress: progress)
        case .audio, .video:
            return try await MediaConverter.convert(file, to: format, outDir: outDir, base: base, progress: progress)
        default:
            throw HaloError("This file can't be converted.")
        }
    }

    static func replace(original: URL, with produced: URL, batch: UUID = UUID()) throws -> URL {
        let fm = FileManager.default
        let dir = original.deletingLastPathComponent()
        let base = original.deletingPathExtension().lastPathComponent
        let ext = produced.pathExtension
        let meta = FileMeta.capture(original)
        var trashedURL: NSURL?
        do {
            try fm.trashItem(at: original, resultingItemURL: &trashedURL)
        } catch {
            // Couldn't trash (e.g. a network volume): keep both rather than lose anything.
            Log.write("trash failed: \(error.localizedDescription)")
            let dest = FileNaming.unique(in: dir, base: base, ext: ext)
            try fm.moveItem(at: produced, to: dest)
            meta.apply(to: dest)
            return dest
        }
        let dest = FileNaming.unique(in: dir, base: base, ext: ext)
        try fm.moveItem(at: produced, to: dest)
        meta.apply(to: dest)
        if let trashed = trashedURL as URL? {
            UndoStore.shared.push(.init(original: original, trashed: trashed, output: dest, meta: meta, date: Date(), batch: batch))
        }
        return dest
    }
}

enum FolderActions {
    /// Same as Finder's “Compress”: a .zip beside the item, via ditto (what Archive Utility uses).
    static func compress(_ urls: [URL]) async throws -> URL {
        if urls.count == 1 { return try await compress(urls[0]) }
        // Several items → "Archive.zip", like Finder.
        let dir = urls[0].deletingLastPathComponent()
        let dest = FileNaming.unique(in: dir, base: "Archive", ext: "zip")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            p.currentDirectoryURL = dir
            p.arguments = ["-r", "-y", "-q", dest.path] + urls.map(\.lastPathComponent)
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { proc in
                proc.terminationStatus == 0 ? cont.resume() : cont.resume(throwing: HaloError("Compression failed."))
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
        return dest
    }

    /// Like Archive Utility: a zip holding one item unpacks to that item; anything else unpacks
    /// into a folder named after the zip. The zip itself is kept.
    static func unzip(_ zip: URL) async throws -> URL {
        let fm = FileManager.default
        let dir = zip.deletingLastPathComponent()
        let work = dir.appendingPathComponent(".orbit-unzip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", zip.path, work.path]
            p.standardOutput = FileHandle.nullDevice
            let err = Pipe()
            p.standardError = err
            p.terminationHandler = { proc in
                if proc.terminationStatus == 0 { cont.resume() }
                else {
                    let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    cont.resume(throwing: HaloError(msg.isEmpty ? "This zip couldn't be opened." : msg))
                }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
        try? fm.removeItem(at: work.appendingPathComponent("__MACOSX"))
        let items = try fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != ".DS_Store" }
        guard !items.isEmpty else { throw HaloError("This zip is empty.") }
        let dest: URL
        if items.count == 1 {
            let item = items[0]
            let ext = item.pathExtension
            let base = ext.isEmpty ? item.lastPathComponent : item.deletingPathExtension().lastPathComponent
            dest = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && ext.isEmpty
                ? FileNaming.unique(in: dir, base: base, ext: "")
                : FileNaming.unique(in: dir, base: base, ext: ext)
            try fm.moveItem(at: item, to: dest)
        } else {
            dest = FileNaming.unique(in: dir, base: zip.deletingPathExtension().lastPathComponent, ext: "")
            try fm.createDirectory(at: dest, withIntermediateDirectories: false)
            for item in items { try fm.moveItem(at: item, to: dest.appendingPathComponent(item.lastPathComponent)) }
        }
        return dest
    }

    static func compress(_ url: URL) async throws -> URL {
        let dir = url.deletingLastPathComponent()
        let dest = FileNaming.unique(in: dir, base: url.lastPathComponent, ext: "zip")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", url.path, dest.path]
            p.standardOutput = FileHandle.nullDevice
            let err = Pipe()
            p.standardError = err
            p.terminationHandler = { proc in
                if proc.terminationStatus == 0 { cont.resume() }
                else {
                    let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    cont.resume(throwing: HaloError(msg.isEmpty ? "Compression failed." : msg))
                }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
        return dest
    }
}
