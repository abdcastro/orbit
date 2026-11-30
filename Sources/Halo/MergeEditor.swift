import AppKit
import SwiftUI
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// "Merge into PDF": put the selected files in order, name the result, merge.
@MainActor
final class MergeModel: ObservableObject {
    struct Item: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let detail: String
    }

    @Published var items: [Item]
    @Published var thumbs: [URL: NSImage] = [:]
    @Published var name = "Merged"
    @Published var status: SaveStatusView.Phase?
    var close: (() -> Void)?

    init(urls: [URL]) {
        let sorted = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        items = sorted.map { Item(url: $0, detail: Self.detail(for: $0)) }
    }

    var isBusy: Bool { if case .working = status { return true } else { return false } }

    var pagesLabel: String {
        let counts = items.map { PDFMerger.pageCount($0.url) }
        let known = counts.compactMap { $0 }.reduce(0, +)
        let docs = counts.filter { $0 == nil }.count
        let pages = "\(known) page\(known == 1 ? "" : "s")"
        return "\(items.count) files · " + (docs > 0 ? "\(pages) + \(docs) document\(docs == 1 ? "" : "s")" : pages)
    }

    private static func detail(for url: URL) -> String {
        let type = (try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription) ?? url.pathExtension.uppercased()
        if let n = PDFMerger.pageCount(url), FileCategory.of(url) == .pdf { return "\(type) · \(n) page\(n == 1 ? "" : "s")" }
        return type
    }

    func loadThumbnails() {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        for item in items {
            let request = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: 40, height: 40),
                                                       scale: scale, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
                guard let image = rep?.nsImage else { return }
                Task { @MainActor in self?.thumbs[item.url] = image }
            }
        }
    }

    // MARK: Edits (⌘Z undoes)

    private var history: [[Item]] = []

    private func remember() {
        history.append(items)
        if history.count > 60 { history.removeFirst() }
    }

    func undo() {
        switch status {   // merging or merged: too late to edit
        case .working, .done: return
        default: break
        }
        while history.last == items { history.removeLast() }
        guard let last = history.popLast() else { NSSound.beep(); return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { items = last }
    }

    func move(from: IndexSet, to: Int) {
        remember()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { items.move(fromOffsets: from, toOffset: to) }
    }

    func moveItem(_ id: Item.ID, by delta: Int) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard items.indices.contains(j) else { return }
        remember()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { items.swapAt(i, j) }
    }

    func remove(_ id: Item.ID) {
        guard items.count > 2 else { NSSound.beep(); return }
        remember()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { items.removeAll { $0.id == id } }
    }

    func sortByName() {
        remember()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            items.sort { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        }
    }

    func reverse() {
        remember()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { items.reverse() }
    }

    func merge() {
        guard !isBusy, items.count > 1, let first = items.first else { return }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var base = cleaned.isEmpty ? "Merged" : cleaned
        if base.lowercased().hasSuffix(".pdf") { base = String(base.dropLast(4)) }
        let dest = FileNaming.unique(in: first.url.deletingLastPathComponent(), base: base, ext: "pdf")
        let files = items.map(\.url)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { status = .working(nil) }
        Log.write("merging \(files.count) files → \(dest.path)")
        Task.detached(priority: .userInitiated) {
            do {
                try PDFMerger.merge(files, to: dest) { p in
                    Task { @MainActor in self.status = .working(p) }
                }
                await MainActor.run {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.62)) { self.status = .done("Saved \(dest.lastPathComponent)") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { self.close?() }
                }
            } catch {
                Log.write("merge failed: \(error.localizedDescription)")
                await MainActor.run {
                    NSSound.beep()
                    withAnimation { self.status = .failed(error.localizedDescription) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { self.status = nil } }
                }
            }
        }
    }
}

@MainActor
enum MergeEditor {
    static let rowHeight: CGFloat = 50

    @discardableResult
    static func show(for urls: [URL], anchor: NSPoint) -> MergeModel {
        let model = MergeModel(urls: urls)
        let listHeight = min(CGFloat(urls.count) * rowHeight + 8, 330)
        let window = HaloWindow(size: NSSize(width: 520, height: listHeight + 290), anchor: anchor) { fx in
            MergeEditorView(model: model, fx: fx, listHeight: listHeight)
        }
        model.close = { [weak window] in window?.close() }
        window.isBusy = { model.isBusy }
        window.onUndo = { model.undo() }
        window.onKey = { e in
            switch e.keyCode {
            case 36, 76: model.merge(); return true
            default: return false
            }
        }
        window.show()
        model.loadThumbnails()
        return model
    }
}

struct MergeEditorView: View {
    @ObservedObject var model: MergeModel
    @ObservedObject var fx: CardFX
    let listHeight: CGFloat
    @State private var hovered: MergeModel.Item.ID?

    var body: some View {
        HaloCard(fx: fx, width: 460) {
            VStack(spacing: 14) {
                header
                ZStack {
                    list
                    if let s = model.status { SaveStatusView(state: s).transition(.blurReplace) }
                }
                .frame(height: listHeight)
                HStack(spacing: 8) {
                    Button { model.sortByName() } label: { Label("Sort by name", systemImage: "textformat.abc") }
                    Button { model.reverse() } label: { Label("Reverse", systemImage: "arrow.up.arrow.down") }
                    Spacer()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                nameField
                footer
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            HaloIcon(name: "halo.merge", size: 13)
                .frame(width: 30, height: 30)
                .haloGlass(in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text("Merge into one PDF")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                Text("Drag to set the order · \(model.pagesLabel)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            Spacer()
        }
    }

    private var list: some View {
        List {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { i, item in
                row(item, number: i + 1)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
            }
            .onMove { model.move(from: $0, to: $1) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, MergeEditor.rowHeight - 4)
    }

    private func row(_ item: MergeModel.Item, number: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Group {
                if let t = model.thumbs[item.url] {
                    Image(nsImage: t).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable()
                }
            }
            .frame(width: 34, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 1) {
                Text(item.url.lastPathComponent)
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .lineLimit(1).truncationMode(.middle)
                Text(item.detail)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if hovered == item.id {
                HStack(spacing: 2) {
                    iconButton("chevron.up") { model.moveItem(item.id, by: -1) }
                        .disabled(number == 1)
                    iconButton("chevron.down") { model.moveItem(item.id, by: 1) }
                        .disabled(number == model.items.count)
                    iconButton("xmark") { model.remove(item.id) }
                        .disabled(model.items.count <= 2)
                }
                .transition(.opacity)
            }
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: MergeEditor.rowHeight - 4)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.primary.opacity(hovered == item.id ? 0.1 : 0.05)))
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovered = h ? item.id : (hovered == item.id ? nil : hovered) } }
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .background(Circle().fill(Color.primary.opacity(0.08)))
    }

    private var nameField: some View {
        HStack(spacing: 6) {
            Text("Name")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
            TextField("Merged", text: $model.name)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.07)))
            Text(".pdf")
                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("Saved next to “\(model.items.first?.url.lastPathComponent ?? "")”")
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Cancel") { model.close?() }
                .keyboardShortcut(.cancelAction)
            Button { model.merge() } label: { Text("Merge").fontWeight(.semibold) }
                .disabled(model.items.count < 2 || model.isBusy)
        }
        .buttonStyle(.glass)
    }
}
