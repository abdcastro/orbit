import Foundation
import Darwin

/// The bits of a file's identity that Finder views sort and filter on.
/// Carrying them over keeps a converted file in the same spot in Downloads (Date Added),
/// Recents (last-opened date, via Spotlight) and date-sorted folders, with its tags intact.
struct FileMeta {
    var created: Date?
    var modified: Date?
    var added: Date?
    var xattrs: [String: Data] = [:]

    static let keptAttributes = [
        "com.apple.lastuseddate#PS",            // Recents / "Last Opened"
        "com.apple.metadata:_kMDItemUserTags",  // Finder tags
        "com.apple.metadata:kMDItemWhereFroms", // "Where from" (downloads)
        "com.apple.metadata:kMDItemDownloadedDate",
    ]

    static func capture(_ url: URL) -> FileMeta {
        let v = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .addedToDirectoryDateKey])
        var meta = FileMeta(created: v?.creationDate, modified: v?.contentModificationDate, added: v?.addedToDirectoryDate)
        for name in keptAttributes {
            let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size > 0 else { continue }
            var data = Data(count: size)
            let read = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
            if read == size { meta.xattrs[name] = data }
        }
        return meta
    }

    func apply(to url: URL) {
        for (name, data) in xattrs {
            _ = data.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        }
        var attrs: [FileAttributeKey: Any] = [:]
        if let created { attrs[.creationDate] = created }
        if let modified { attrs[.modificationDate] = modified }
        if !attrs.isEmpty { try? FileManager.default.setAttributes(attrs, ofItemAtPath: url.path) }
        if let added { Self.setAddedDate(added, on: url) }
    }

    static func setAddedDate(_ date: Date, on url: URL) {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
        let t = date.timeIntervalSince1970
        var ts = timespec(tv_sec: Int(t), tv_nsec: Int((t - floor(t)) * 1_000_000_000))
        let rc = setattrlist(url.path, &list, &ts, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW))
        if rc != 0 { Log.write("setattrlist(added) failed: \(errno)") }
    }
}

/// Remembers recent conversions so they can be undone (the original is still in the Trash).
final class UndoStore: @unchecked Sendable {
    static let shared = UndoStore()

    struct Record {
        let original: URL   // where the original lived
        let trashed: URL    // where it is now
        let output: URL     // what Halo put in its place
        let meta: FileMeta
        let date: Date
        var batch = UUID()   // files converted together are undone together
    }

    /// ⌘Z in Finder only reaches back this far, so it doesn't steal Finder's own undo for long.
    static let keyboardWindow: TimeInterval = 10 * 60

    private let lock = NSLock()
    private var records: [Record] = []

    func push(_ r: Record) {
        lock.lock(); defer { lock.unlock() }
        records.append(r)
        if records.count > 30 { records.removeFirst(records.count - 30) }
    }

    func record(forOutput url: URL) -> Record? {
        let path = url.standardizedFileURL.path
        lock.lock(); defer { lock.unlock() }
        return records.last { $0.output.standardizedFileURL.path == path }
    }

    /// Every record converted together with `r`, oldest first.
    func batch(of r: Record) -> [Record] {
        lock.lock(); defer { lock.unlock() }
        return records.filter { $0.batch == r.batch }
    }

    var last: Record? {
        lock.lock(); defer { lock.unlock() }
        return records.last
    }

    /// Whether ⌘Z in Finder should undo a Halo conversion right now.
    var hasKeyboardUndo: Bool {
        guard let r = last else { return false }
        return Date().timeIntervalSince(r.date) < Self.keyboardWindow
    }

    private func remove(_ r: Record) {
        lock.lock(); defer { lock.unlock() }
        records.removeAll { $0.output == r.output && $0.date == r.date }
    }

    /// Puts the original back where it was and sends the converted file to the Trash.
    @discardableResult
    func undo(_ r: Record) throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: r.trashed.path) else {
            remove(r)
            throw HaloError("The original is no longer in the Trash.")
        }
        if fm.fileExists(atPath: r.output.path) {
            try fm.trashItem(at: r.output, resultingItemURL: nil)
        }
        var dest = r.original
        if fm.fileExists(atPath: dest.path) {
            dest = FileNaming.unique(in: dest.deletingLastPathComponent(),
                                     base: dest.deletingPathExtension().lastPathComponent, ext: dest.pathExtension)
        }
        try fm.moveItem(at: r.trashed, to: dest)
        r.meta.apply(to: dest)
        remove(r)
        Log.write("undid conversion → \(dest.path)")
        return dest
    }
}
