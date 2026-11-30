import AppKit
import SwiftUI

/// Rename several items at once: find text in their names and replace it, with a live preview.
@MainActor
final class RenameModel: ObservableObject {
    struct Row: Identifiable {
        let url: URL
        let old: String
        let new: String
        let problem: String?
        var id: URL { url }
        var changed: Bool { old != new }
    }

    let urls: [URL]
    @Published var find = "" { didSet { refresh() } }
    @Published var replace = "" { didSet { refresh() } }
    @Published var matchCase = false { didSet { refresh() } }
    @Published var includeExtensions = false { didSet { refresh() } }
    @Published private(set) var rows: [Row] = []
    @Published var status: SaveStatusView.Phase?
    var close: (() -> Void)?

    init(urls: [URL]) {
        self.urls = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        refresh()
    }

    var isBusy: Bool { if case .working = status { return true } else { return false } }
    var changedCount: Int { rows.filter(\.changed).count }
    var problemCount: Int { rows.filter { $0.changed && $0.problem != nil }.count }
    var canRename: Bool { changedCount > 0 && problemCount == 0 && !isBusy }

    /// Folders keep their whole name as "the name"; files (and apps) split off their extension.
    private func split(_ url: URL) -> (base: String, ext: String) {
        let name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        let plainFolder = values?.isDirectory == true && values?.isPackage != true
        let ext = url.pathExtension
        if includeExtensions || plainFolder || ext.isEmpty {
            return (name, "")
        }
        return (String(name.dropLast(ext.count + 1)), ext)
    }

    /// The new name, and the part of it that was edited (the name without its extension).
    func newName(for url: URL) -> (full: String, base: String) {
        let (base, ext) = split(url)
        guard !find.isEmpty else { return (url.lastPathComponent, base) }
        let replaced = base.replacingOccurrences(of: find, with: replace, options: matchCase ? [] : [.caseInsensitive])
        return (ext.isEmpty ? replaced : replaced + "." + ext, replaced)
    }

    private func refresh() {
        let results = urls.map(newName(for:))
        let names = results.map(\.full)
        // Names compare case-insensitively, like the disk does.
        var taken: [String: Int] = [:]
        for (u, n) in zip(urls, names) { taken[key(u.deletingLastPathComponent(), n), default: 0] += 1 }
        let selected = Set(urls.map { key($0.deletingLastPathComponent(), $0.lastPathComponent) })
        rows = zip(urls, results).map { u, result in
            let n = result.full, old = u.lastPathComponent
            var problem: String?
            if n != old {
                let k = key(u.deletingLastPathComponent(), n)
                if result.base.trimmingCharacters(in: .whitespaces).isEmpty {
                    problem = "Needs a name"
                } else if n.hasPrefix(".") && !old.hasPrefix(".") {
                    problem = "Would be hidden"
                } else if n.contains("/") || n.contains(":") {
                    problem = "Can't contain / or :"
                } else if n.utf8.count > 255 {
                    problem = "Too long"
                } else if (taken[k] ?? 0) > 1 {
                    problem = "Same as another"
                } else if !selected.contains(k),
                          FileManager.default.fileExists(atPath: u.deletingLastPathComponent().appendingPathComponent(n).path),
                          n.lowercased() != old.lowercased() {
                    problem = "Already exists"
                }
            }
            return Row(url: u, old: old, new: n, problem: problem)
        }
    }

    private func key(_ dir: URL, _ name: String) -> String {
        dir.standardizedFileURL.path.lowercased() + "/" + name.lowercased()
    }

    func rename() {
        guard canRename else { NSSound.beep(); return }
        let work = rows.filter(\.changed)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { status = .working(nil) }
        // Let the spinner show before the (main-thread) Finder calls.
        DispatchQueue.main.async { [self] in
            let positions = work.map { FinderBridge.iconPosition(of: $0.url) }
            let fm = FileManager.default
            // Two steps (via temporary names) so swaps and case-only changes work.
            var temps: [(from: URL, temp: URL)] = []
            var done: [(from: URL, to: URL)] = []
            do {
                for r in work {
                    let temp = r.url.deletingLastPathComponent().appendingPathComponent(".halo-rename-\(UUID().uuidString)")
                    try fm.moveItem(at: r.url, to: temp)
                    temps.append((r.url, temp))
                }
                for (r, t) in zip(work, temps) {
                    let dest = r.url.deletingLastPathComponent().appendingPathComponent(r.new)
                    try fm.moveItem(at: t.temp, to: dest)
                    done.append((r.url, dest))
                }
            } catch {
                // Put everything back the way it was.
                for d in done.reversed() { try? fm.moveItem(at: d.to, to: d.from) }
                for t in temps where !done.contains(where: { $0.from == t.from }) { try? fm.moveItem(at: t.temp, to: t.from) }
                Log.write("batch rename failed: \(error.localizedDescription)")
                NSSound.beep()
                withAnimation { status = .failed("Couldn't rename: \(error.localizedDescription)") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { self.status = nil } }
                return
            }
            for (d, p) in zip(done, positions) {
                if let p { FinderBridge.setIconPosition(of: d.to, to: p) }
            }
            Log.write("batch renamed \(done.count) item(s): \(find) → \(replace)")
            withAnimation(.spring(response: 0.35, dampingFraction: 0.62)) {
                status = .done("Renamed \(done.count) item\(done.count == 1 ? "" : "s")")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.close?() }
        }
    }
}

@MainActor
enum BatchRename {
    static func show(for urls: [URL], anchor: NSPoint) {
        let model = RenameModel(urls: urls)
        let listHeight = min(CGFloat(urls.count) * 30 + 8, 250)
        let window = HaloWindow(size: NSSize(width: 520, height: listHeight + 300), anchor: anchor) { fx in
            BatchRenameView(model: model, fx: fx, listHeight: listHeight)
        }
        model.close = { [weak window] in window?.close() }
        window.isBusy = { model.isBusy }
        window.onKey = { e in
            switch e.keyCode {
            case 36, 76: model.rename(); return true
            default: return false
            }
        }
        window.show()
    }
}

struct BatchRenameView: View {
    @ObservedObject var model: RenameModel
    @ObservedObject var fx: CardFX
    let listHeight: CGFloat
    @FocusState private var focus: Field?
    enum Field { case find, replace }

    var body: some View {
        HaloCard(fx: fx, width: 460) {
            VStack(spacing: 14) {
                header
                VStack(spacing: 8) {
                    field("Find", text: $model.find, placeholder: "Text in the names", focus: .find)
                    field("Replace", text: $model.replace, placeholder: "Replace with (empty removes it)", focus: .replace)
                }
                HStack(spacing: 14) {
                    Toggle("Match case", isOn: $model.matchCase)
                    Toggle("Include extensions", isOn: $model.includeExtensions)
                    Spacer()
                }
                .toggleStyle(.checkbox)
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                ZStack {
                    preview
                    if let s = model.status { SaveStatusView(state: s).transition(.blurReplace) }
                }
                .frame(height: listHeight)
                footer
            }
        }
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { focus = .find } }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "character.cursor.ibeam")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 30)
                .haloGlass(in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text("Rename \(model.urls.count) items")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                Text(summary)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(model.problemCount > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .contentTransition(.numericText())
            }
            Spacer()
        }
    }

    private var summary: String {
        if model.find.isEmpty { return "Find and replace text in every name" }
        if model.problemCount > 0 { return "\(model.problemCount) name\(model.problemCount == 1 ? "" : "s") can't be used" }
        let n = model.changedCount
        return n == 0 ? "No names contain “\(model.find)”" : "\(n) of \(model.urls.count) names change"
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String, focus f: Field) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .focused($focus, equals: f)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.07)))
        }
    }

    private var preview: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(model.rows) { row in
                    HStack(spacing: 8) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: row.url.path))
                            .resizable()
                            .frame(width: 18, height: 18)
                        if row.changed {
                            Text(row.old)
                                .foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                            Text(row.new)
                                .lineLimit(1).truncationMode(.middle)
                        } else {
                            Text(row.old)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        if let p = row.problem, row.changed {
                            Label(p, systemImage: "exclamationmark.triangle.fill")
                                .labelStyle(.titleAndIcon)
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.primary.opacity(row.changed ? 0.07 : 0.03)))
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.automatic)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            Button("Cancel") { model.close?() }
                .keyboardShortcut(.cancelAction)
            Button { model.rename() } label: { Text("Rename").fontWeight(.semibold) }
                .disabled(!model.canRename)
        }
        .buttonStyle(.glass)
    }
}
