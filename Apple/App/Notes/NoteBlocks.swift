import AVFoundation
import PencilKit
import QuickLookThumbnailing
import SwiftUI
#if os(iOS)
import UIKit
typealias NotePlatformView = UIView
#else
import AppKit
typealias NotePlatformView = NSView
#endif

/// A picture, a table, a drawing, a file or a recording: one character of the text, over which its view stands.
final class NoteBlock: NSTextAttachment {
    let model: NoteBlockModel

    init(_ line: NoteLine) {
        model = NoteBlockModel(line)
        super.init(data: nil, ofType: nil)
        #if os(macOS)
        attachmentCell = NoteBlockCell(self)
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a file") }

    func box(width: CGFloat) -> CGSize {
        MainActor.assumeIsolated {
            if model.hidden { return CGSize(width: 0.01, height: 0.01) }
            return CGSize(width: max(width - 1, 10), height: model.height(width: width))
        }
    }

    #if os(iOS)
    override func attachmentBounds(for box: NSTextContainer?, proposedLineFragment line: CGRect, glyphPosition: CGPoint, characterIndex: Int) -> CGRect {
        CGRect(origin: .zero, size: self.box(width: line.width))
    }
    override func image(forBounds bounds: CGRect, textContainer: NSTextContainer?, characterIndex: Int) -> UIImage? { Self.nothing }
    private static let nothing = UIImage()
    #endif
}

#if os(macOS)
private final class NoteBlockCell: NSTextAttachmentCell {
    private unowned let block: NoteBlock
    init(_ block: NoteBlock) {
        self.block = block
        super.init()
    }
    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not from a file") }

    override func cellFrame(for textContainer: NSTextContainer, proposedLineFragment line: NSRect, glyphPosition: NSPoint, characterIndex: Int) -> NSRect {
        NSRect(origin: .zero, size: block.box(width: line.width))
    }
    override func draw(withFrame frame: NSRect, in view: NSView?) {}
}
#endif

@MainActor @Observable
final class NoteBlockModel {
    enum Act { case open, rename, share, say(String) }

    var line: NoteLine
    /// Folded away under a heading.
    var hidden = false
    /// The finger or the pencil draws in it.
    var drawing = false
    /// As high as its content said it is.
    @ObservationIgnored var measured: CGFloat?
    @ObservationIgnored weak var writer: NoteWriter?

    nonisolated init(_ line: NoteLine) { _line = line }

    func height(width: CGFloat) -> CGFloat {
        if let measured { return measured }
        return switch line.kind {
        case .picture: picture(width: width).height
        case .table: CGFloat(line.cells?.count ?? 1) * 42 + 10
        case .drawing: drawingHeight(width: width)
        case .divider: 20
        default: line.size == "s" ? 76 : 240
        }
    }

    func picture(width: CGFloat) -> CGSize {
        let size = CGSize(width: line.width ?? 4, height: line.height ?? 3), ratio = size.height / max(size.width, 1)
        let widest: CGFloat = switch line.size { case "s": 130; case "m": 280; default: 560 }
        let w = min(max(width, 40), size.width, widest)
        // A tall screenshot does not fill three pages.
        let h = min(w * ratio, line.size == "s" ? 170 : 620)
        return CGSize(width: h / max(ratio, 0.01), height: h)
    }

    func drawingHeight(width: CGFloat) -> CGFloat { (line.height ?? 260) * width / max(line.width ?? width, 1) }

    func change(_ edit: (inout NoteLine) -> Void) {
        edit(&line)
        writer?.changed(self)
    }

    func ask(_ act: Act) { writer?.onAsk?(self, act) }
    func remove() { withAnimation(Motion.smooth) { writer?.remove(self) } }
}

/// Keeps the views of the blocks where the text has left room for them.
@MainActor
final class NoteBlockViews {
    private unowned let writer: NoteWriter
    private var views: [ObjectIdentifier: NotePlatformView] = [:]
    private var width: CGFloat = 0
    private var due = true

    init(_ writer: NoteWriter) { self.writer = writer }

    /// The text has changed: they are put right with the next layout.
    func wait() {
        due = true
        #if os(iOS)
        writer.view?.setNeedsLayout()
        #else
        writer.view?.needsLayout = true
        #endif
    }

    func place() {
        guard let text = writer.view else { return }
        let w = writer.container.size.width
        guard due || w != width, w > 20 else { return }
        due = false
        width = w
        let origin = text.textStart
        var seen = Set<ObjectIdentifier>()
        writer.storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: writer.storage.length)) { v, r, _ in
            guard let block = v as? NoteBlock else { return }
            let id = ObjectIdentifier(block.model)
            seen.insert(id)
            let view = views[id] ?? add(block.model, to: text)
            view.isHidden = block.model.hidden
            if block.model.hidden { return }
            let at = writer.layout.boundingRect(forGlyphRange: writer.layout.glyphRange(forCharacterRange: r, actualCharacterRange: nil), in: writer.container)
            let frame = CGRect(x: at.minX + origin.x, y: at.minY + origin.y, width: max(at.width, 10), height: max(at.height, 1))
            if view.frame != frame { view.frame = frame }
        }
        for (id, view) in views where !seen.contains(id) { view.removeFromSuperview(); views[id] = nil }
    }

    /// The content of a block says how high it is.
    fileprivate func measured(_ model: NoteBlockModel, _ height: CGFloat) {
        guard height > 1, abs((model.measured ?? model.height(width: width)) - height) > 0.5 else { return }
        model.measured = height
        refit(model)
    }

    func refit(_ model: NoteBlockModel) {
        guard let r = writer.place(of: model) else { return }
        writer.layout.invalidateLayout(forCharacterRange: r, actualCharacterRange: nil)
        writer.layout.invalidateDisplay(forCharacterRange: r)
        wait()
    }

    private func add(_ model: NoteBlockModel, to text: NoteTextView) -> NotePlatformView {
        let content = NoteBlockView(model: model) { [weak self] in self?.measured(model, $0) }
        #if os(iOS)
        let view = UIHostingConfiguration { content }.margins(.all, 0).makeContentView()
        view.backgroundColor = .clear
        #else
        let view = NSHostingView(rootView: content)
        view.sizingOptions = []
        #endif
        text.addSubview(view)
        views[ObjectIdentifier(model)] = view
        return view
    }

    func contains(_ point: CGPoint) -> Bool { views.values.contains { !$0.isHidden && $0.frame.contains(point) } }
}

// MARK: - What they look like

private struct NoteBlockView: View {
    let model: NoteBlockModel
    let measured: (CGFloat) -> Void

    var body: some View {
        Group {
            switch model.line.kind {
            case .picture: NotePictureView(model: model)
            case .table: NoteTable(model: model)
            case .drawing: NoteDrawingView(model: model)
            case .file: NoteFileCard(model: model)
            case .audio: NoteAudioCard(model: model)
            default: Rectangle().fill(.tertiary).frame(height: 1).padding(.vertical, 9).contentShape(Rectangle()).contextMenu { delete }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var delete: some View { Button(role: .destructive) { model.remove() } label: { Label("Удалить", systemImage: "trash") } }
}

/// What can be done with a picture or a file: the menu under a long touch.
private struct NoteBlockMenu: View {
    let model: NoteBlockModel

    var body: some View {
        Button { model.ask(.open) } label: { Label("Быстрый просмотр", systemImage: "eye") }
        Button { model.ask(.share) } label: { Label("Поделиться", systemImage: "square.and.arrow.up") }
        if model.line.kind == .picture {
            Button { copy() } label: { Label("Скопировать", systemImage: "doc.on.doc") }
        } else {
            Button { model.ask(.rename) } label: { Label("Переименовать вложение", systemImage: "pencil") }
        }
        if [.picture, .file].contains(model.line.kind) {
            Picker(selection: Binding(get: { model.line.size ?? "l" }, set: { size in
                model.measured = nil
                model.change { $0.size = size == "l" ? nil : size }
                model.writer?.blocks.refit(model)
            })) {
                Text("Малый").tag("s")
                if model.line.kind == .picture { Text("Средний").tag("m") }
                Text("Крупный").tag("l")
            } label: { Label("Размер", systemImage: "rectangle.expand.diagonal") }
                .pickerStyle(.menu)
        }
        Divider()
        Button(role: .destructive) { model.remove() } label: { Label("Удалить", systemImage: "trash") }
    }

    private func copy() {
        guard let file = model.line.file, let image = NotePictures.image(file) else { return }
        #if os(iOS)
        UIPasteboard.general.image = image
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        #endif
    }
}

private struct NotePictureView: View {
    let model: NoteBlockModel
    @State private var width: CGFloat = 320
    @State private var tick = 0

    var body: some View {
        let size = model.picture(width: width)
        Group {
            if let file = model.line.file, let image = NotePictures.image(file) { Image(note: image).resizable() } else { Rectangle().fill(.quaternary) }
        }
        .id(tick)
        .frame(width: size.width, height: size.height)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .previewShape(.rect(cornerRadius: 12, style: .continuous))
        .onTapGesture { model.ask(.open) }
        .contextMenu { NoteBlockMenu(model: model) }
        .accessibilityLabel("Изображение").accessibilityAddTraits(.isButton)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NotePictures.arrivedName)) { _ in tick += 1 }
    }
}

/// A document: small as a line with its sign, large as its first page.
private struct NoteFileCard: View {
    let model: NoteBlockModel
    @State private var page: CGImage?
    @State private var about = ""

    private var small: Bool { model.line.size == "s" }
    private var name: String { model.line.name ?? String(localized: "Вложение") }

    var body: some View {
        VStack(spacing: 0) {
            if !small, let page {
                Color.clear.frame(height: 190).overlay(alignment: .top) { Image(decorative: page, scale: 1).resizable().scaledToFill() }.clipped()
                    .background(.white)
                Divider()
            }
            HStack(spacing: 12) {
                if small || page == nil {
                    Group {
                        if let page { Image(decorative: page, scale: 1).resizable().scaledToFill() } else { Image(systemName: Self.symbol(model.line)).font(.title2).foregroundStyle(Color.notes) }
                    }
                    .frame(width: 44, height: 52).clipShape(.rect(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text(about).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
        }
        .frame(maxWidth: 460)
        .background(NoteLook.card)
        .clipShape(.rect(cornerRadius: 14, style: .continuous))
        // A white page on white paper has to end somewhere.
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 1) }
        .previewShape(.rect(cornerRadius: 14, style: .continuous))
        .onTapGesture { model.ask(.open) }
        .contextMenu { NoteBlockMenu(model: model) }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: model.line.file) { await look() }
    }

    private func look() async {
        guard let url = NoteFileAccess.url(model.line) else { return }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let type = (try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]))?.localizedTypeDescription ?? url.pathExtension.uppercased()
        about = [type, Int64(size).formatted(.byteCount(style: .file))].joined(separator: " · ")
        let ask = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 460, height: 600), scale: 2, representationTypes: .thumbnail)
        page = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: ask).cgImage
    }

    static func symbol(_ line: NoteLine) -> String {
        switch ((line.name ?? line.file ?? "") as NSString).pathExtension.lowercased() {
        case "pdf": "doc.richtext"
        case "zip", "gz", "tar": "doc.zipper"
        case "xls", "xlsx", "csv", "numbers": "tablecells"
        case "mov", "mp4", "m4v": "video"
        default: "doc"
        }
    }
}

// MARK: - A recording

private struct NoteAudioCard: View {
    let model: NoteBlockModel
    @State private var player = NotePlayer.shared

    private var mine: Bool { player.file == model.line.file && player.file != nil }
    private var length: Double { model.line.seconds ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.line.name ?? String(localized: "Новая запись")).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(Self.time(mine ? player.at : length)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 0)
                Button { Haptics.play(.tap); player.toggle(model.line) } label: {
                    Image(systemName: mine && player.plays ? "pause.fill" : "play.fill").font(.title3).foregroundStyle(Color.notes)
                        .contentTransition(.symbolEffect(.replace)).frame(width: 44, height: 44).background(.quaternary, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mine && player.plays ? "Приостановить" : "Воспроизвести")
            }
            if mine {
                Slider(value: Binding(get: { player.at }, set: { player.jump($0) }), in: 0...max(length, 0.1)).controlSize(.mini).tint(.notes).transition(.opacity)
            }
        }
        .padding(12)
        .frame(maxWidth: 460)
        .background(NoteLook.card, in: .rect(cornerRadius: 14, style: .continuous))
        .previewShape(.rect(cornerRadius: 14, style: .continuous))
        .contextMenu {
            Button { Task { await NoteTranscript.add(model) } } label: { Label("Добавить расшифровку в заметку", systemImage: "text.quote") }
            NoteBlockMenu(model: model)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(Motion.smooth, value: mine)
    }

    static func time(_ s: Double) -> String { Duration.seconds(s).formatted(.time(pattern: s >= 3600 ? .hourMinuteSecond : .minuteSecond)) }
}

/// One recording plays at a time.
@MainActor @Observable
final class NotePlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = NotePlayer()
    private(set) var file: String?
    private(set) var plays = false
    private(set) var at = 0.0
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var clock: Task<Void, Never>?

    func toggle(_ line: NoteLine) {
        if file == line.file, let player {
            if plays { player.pause(); plays = false; clock?.cancel() } else { start() }
            return
        }
        stop()
        guard let name = line.file, let data = NoteFileAccess.data(name), let p = try? AVAudioPlayer(data: data) else { return }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        p.delegate = self
        (player, file, at) = (p, name, 0)
        start()
    }

    private func start() {
        player?.play()
        plays = true
        clock?.cancel()
        clock = Task {
            while !Task.isCancelled, plays { at = player?.currentTime ?? 0; try? await Task.sleep(for: .milliseconds(100)) }
        }
    }

    func jump(_ to: Double) { player?.currentTime = to; at = to }

    func stop() {
        clock?.cancel()
        player?.stop()
        (player, file, plays, at) = (nil, nil, false, 0)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in withAnimation(Motion.smooth) { stop() } }
    }
}

// MARK: - A drawing

private struct NoteDrawingView: View {
    let model: NoteBlockModel
    @State private var width: CGFloat = 320
    @State private var pull: CGFloat?

    var body: some View {
        let height = model.drawingHeight(width: width)
        NoteCanvas(model: model, width: width)
            .frame(height: height)
            .overlay(alignment: .top) { edge }
            .overlay(alignment: .bottom) { edge.overlay { if model.drawing { handle(height) } } }
            .contentShape(Rectangle())
            .onTapGesture { if !model.drawing, model.writer?.view?.isEditable != false { Haptics.play(.tap); model.drawing = true } }
        .contextMenu(menuItems: { if !model.drawing { Button { model.ask(.share) } label: { Label("Поделиться", systemImage: "square.and.arrow.up") }; Button(role: .destructive) { model.remove() } label: { Label("Удалить", systemImage: "trash") } } })
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityLabel("Рисунок")
    }

    private var edge: some View { Rectangle().fill(Color.notes.opacity(model.drawing ? 0.9 : 0)).frame(height: 1).animation(Motion.smooth, value: model.drawing) }

    /// Pulls the drawing longer or shorter.
    private func handle(_ height: CGFloat) -> some View {
        Capsule().fill(Color.notes).frame(width: 44, height: 5).padding(12).contentShape(Rectangle())
            .highPriorityGesture(DragGesture(coordinateSpace: .global).onChanged { v in
                let start = pull ?? height
                pull = start
                let scale = max(model.line.width ?? width, 1) / max(width, 1)
                model.line.height = min(max(start + v.translation.height, 90), 3000) * scale
            }.onEnded { _ in pull = nil; model.change { _ in } })
            .accessibilityLabel("Размер")
    }
}

struct NoteDrawingImage: View {
    let line: NoteLine
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let image = NoteDrawings.image(line, width: width, dark: scheme == .dark) { Image(note: image).resizable().scaledToFit() } else { Color.clear }
    }
}

@MainActor
enum NoteDrawings {
    static func drawing(_ line: NoteLine) -> PKDrawing { line.file.flatMap(NoteFileAccess.data).flatMap { try? PKDrawing(data: $0) } ?? PKDrawing() }

    static func image(_ line: NoteLine, width: CGFloat, dark: Bool, scale: CGFloat = 2) -> NoteImage? {
        guard width > 1 else { return nil }
        let box = CGRect(x: 0, y: 0, width: line.width ?? 360, height: line.height ?? 260)
        return image(drawing(line), box, dark: dark, scale: scale * width / box.width)
    }

    static func image(_ drawing: PKDrawing, _ box: CGRect, dark: Bool, scale: CGFloat) -> NoteImage? {
        #if os(iOS)
        var out: UIImage?
        UITraitCollection(userInterfaceStyle: dark ? .dark : .light).performAsCurrent { out = drawing.image(from: box, scale: scale) }
        return out
        #else
        var out: NSImage?
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { out = drawing.image(from: box, scale: scale) }
        return out
        #endif
    }

    /// Under a new name each time: a file with the same name would not go to the other devices.
    static func keep(_ drawing: PKDrawing, _ model: NoteBlockModel, _ locked: Bool, then: (() -> Void)? = nil) {
        let old = model.line.file, name = UUID().uuidString + ".drawing" + (locked ? NoteFileAccess.sealed : "")
        guard let data = NotesLock.shared.sealed(drawing.dataRepresentation(), locked) else { return }
        Task {
            await NotesStore.shared.disk.addPicture(data, name)
            model.change { $0.file = name }
            then?()
            if let old { try? await Task.sleep(for: .seconds(2)); NotesStore.shared.dropFiles([old]) }
        }
    }
}

#if os(iOS)
private struct NoteCanvas: UIViewRepresentable {
    let model: NoteBlockModel
    let width: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeUIView(context: Context) -> PKCanvasView {
        let c = PKCanvasView()
        c.backgroundColor = .clear
        c.isOpaque = false
        c.isScrollEnabled = false
        c.drawingPolicy = .anyInput
        c.delegate = context.coordinator
        c.isUserInteractionEnabled = false
        return c
    }

    func updateUIView(_ c: PKCanvasView, context: Context) {
        let who = context.coordinator, logical = model.line.width ?? width
        let scale = width / max(logical, 1)
        // Another device's page may be wider: the strokes keep their places on it.
        if who.file != model.line.file || abs(who.scale - scale) > 0.001 {
            who.quiet = true
            who.scale = scale
            who.file = model.line.file
            c.drawing = NoteDrawings.drawing(model.line).transformed(using: CGAffineTransform(scaleX: scale, y: scale))
            Task { who.quiet = false }
        }
        guard who.drawing != model.drawing else { return }
        who.drawing = model.drawing
        c.isUserInteractionEnabled = model.drawing
        if model.drawing {
            who.picker.addObserver(c)
            who.picker.setVisible(true, forFirstResponder: c)
            Task { c.becomeFirstResponder() }
        } else {
            who.picker.setVisible(false, forFirstResponder: c)
            c.resignFirstResponder()
            who.save(c)
        }
        if model.drawing { model.writer?.tools.drawing = model } else if model.writer?.tools.drawing === model { model.writer?.tools.drawing = nil }
    }

    @MainActor
    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let model: NoteBlockModel
        let picker = PKToolPicker()
        var file: String?, scale: CGFloat = 0, drawing = false, quiet = true, touched = false
        init(_ model: NoteBlockModel) { self.model = model }

        func canvasViewDrawingDidChange(_ c: PKCanvasView) {
            guard !quiet, drawing else { return }
            touched = true
            // Near the lower edge it makes room for more.
            let low = c.drawing.bounds.maxY
            if low > c.bounds.height - 40, low < 3000 { model.line.height = (low + 160) / max(scale, 0.01) }
        }
        func canvasViewDidEndUsingTool(_ c: PKCanvasView) { if touched { save(c) } }

        func save(_ c: PKCanvasView) {
            guard touched else { return }
            touched = false
            let back = 1 / max(scale, 0.01), name = file
            NoteDrawings.keep(c.drawing.transformed(using: CGAffineTransform(scaleX: back, y: back)), model, model.writer?.locked == true)
            // Our own file: the canvas is not read from it again.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, self.file == name else { return }
                self.file = self.model.line.file
            }
        }
    }
}
#endif

// MARK: - A table

struct NoteTable: View {
    let model: NoteBlockModel
    private struct Place: Hashable { var row: Int, column: Int }
    @FocusState private var here: Place?
    @State private var width: CGFloat = 320
    /// Where each row begins: a row is as high as its longest cell.
    @State private var tops: [Int: CGFloat] = [:]
    private let space = "note.table"

    private var cells: [[String]] { model.line.cells ?? [["", ""], ["", ""]] }
    private var columns: Int { cells.map(\.count).max() ?? 1 }

    var body: some View {
        let cells = cells, w = max(96, (width - 2) / CGFloat(max(columns, 1)))
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(cells.indices, id: \.self) { r in
                    GridRow {
                        ForEach(0..<columns, id: \.self) { c in cell(r, c).frame(width: w) }
                    }
                }
            }
            // As high as its words: with more room every row grew.
            .fixedSize(horizontal: false, vertical: true)
            .overlay { lines(cells.count, w) }
            .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.tertiary, lineWidth: 1) }
            .clipShape(.rect(cornerRadius: 6, style: .continuous))
            .coordinateSpace(.named(space))
            .padding(.top, 14).padding(.leading, 14).padding(.bottom, 2)
            .overlay(alignment: .topLeading) { ZStack(alignment: .topLeading) { handles(w) } }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollClipDisabled()
        .padding(.leading, -14)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: here) { _, on in
            // Two tables: the one left does not speak for the one gone to.
            if on != nil { model.writer?.tools.table = model } else if model.writer?.tools.table === model { model.writer?.tools.table = nil }
        }
        .onDisappear { if model.writer?.tools.table === model { model.writer?.tools.table = nil } }
        .onChange(of: model.writer?.tools.leaveTable) { here = nil }
        .animation(Motion.smooth, value: cells.count)
        .animation(Motion.smooth, value: columns)
        .task { if model.writer?.fresh === model { model.writer?.fresh = nil; try? await Task.sleep(for: .milliseconds(60)); here = Place(row: 0, column: 0) } }
    }

    private func text(_ r: Int, _ c: Int) -> String { cells.indices.contains(r) && cells[r].indices.contains(c) ? cells[r][c] : "" }

    private func cell(_ r: Int, _ c: Int) -> some View {
        TextField("", text: Binding(get: { text(r, c) }, set: { new in
            // Return goes to the row below, as in Apple's Notes; under the last one it makes a new row.
            guard let end = new.firstIndex(of: "\n") else { return set(r, c, new) }
            set(r, c, new.replacingOccurrences(of: "\n", with: ""))
            _ = end
            down(from: r, c)
        }), axis: .vertical)
        .textFieldStyle(.plain)
        .tint(.notes)
        .font(.body)
        .focused($here, equals: Place(row: r, column: c))
        .padding(.horizontal, 9).padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(space)).minY } action: { if c == 0 { tops[r] = $0 } }
        .onTapGesture { here = Place(row: r, column: c) }
        .onKeyPress(.tab) { next(r, c); return .handled }
        .accessibilityLabel("Столбец \(c + 1), строка \(r + 1)")
        .accessibilityIdentifier("note.cell.\(r).\(c)")
    }

    /// Between the rows, where each begins, and between the columns.
    private func lines(_ rows: Int, _ w: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(1..<max(rows, 1), id: \.self) { r in Rectangle().fill(.tertiary).frame(height: 1).padding(.top, max(0, (tops[r] ?? 0) - 1)).opacity(tops[r] == nil ? 0 : 1) }
            ForEach(1..<max(columns, 1), id: \.self) { c in Rectangle().fill(.tertiary).frame(width: 1).padding(.leading, w * CGFloat(c) - 1) }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    /// The three dots over the column and beside the row that are being written in.
    @ViewBuilder private func handles(_ w: CGFloat) -> some View {
        if let here {
            Menu {
                Button { insert(column: here.column) } label: { Label("Добавить столбец слева", systemImage: "arrow.left.to.line") }
                Button { insert(column: here.column + 1) } label: { Label("Добавить столбец справа", systemImage: "arrow.right.to.line") }
                Divider()
                Button { move(column: here.column, by: -1) } label: { Label("Переместить влево", systemImage: "arrow.left") }.disabled(here.column == 0)
                Button { move(column: here.column, by: 1) } label: { Label("Переместить вправо", systemImage: "arrow.right") }.disabled(here.column >= columns - 1)
                Divider()
                Button(role: .destructive) { remove(column: here.column) } label: { Label("Удалить столбец", systemImage: "trash") }
                all
            } label: { dots("ellipsis", 34, 16) }
                .buttonStyle(.plain).padding(.leading, 14 + w * CGFloat(here.column) + w / 2 - 17).padding(.top, 5)
                .accessibilityLabel("Показать меню столбцов")
            Menu {
                Button { insert(row: here.row) } label: { Label("Добавить строку выше", systemImage: "arrow.up.to.line") }
                Button { insert(row: here.row + 1) } label: { Label("Добавить строку ниже", systemImage: "arrow.down.to.line") }
                Divider()
                Button { move(row: here.row, by: -1) } label: { Label("Переместить вверх", systemImage: "arrow.up") }.disabled(here.row == 0)
                Button { move(row: here.row, by: 1) } label: { Label("Переместить вниз", systemImage: "arrow.down") }.disabled(here.row >= cells.count - 1)
                Divider()
                Button(role: .destructive) { remove(row: here.row) } label: { Label("Удалить строку", systemImage: "trash") }
                all
            } label: { dots("ellipsis", 34, 16).rotationEffect(.degrees(90)).frame(width: 16, height: 34) }
                .buttonStyle(.plain).padding(.leading, 5).padding(.top, 14 + (tops[here.row] ?? CGFloat(here.row) * 42) + 4)
                .accessibilityLabel("Показать меню строк")
        }
    }

    @ViewBuilder private var all: some View {
        Divider()
        NoteTableMenu(model: model)
    }

    private func dots(_ symbol: String, _ w: CGFloat, _ h: CGFloat) -> some View {
        Image(systemName: symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(.black).frame(width: w, height: h).background(Color.notes, in: .rect(cornerRadius: 5, style: .continuous))
    }

    // MARK: Changing it

    private func edit(_ body: (inout [[String]]) -> Void) {
        var all = cells.map { $0 + Array(repeating: "", count: columns - $0.count) }
        body(&all)
        if all.isEmpty || all[0].isEmpty { return model.remove() }
        withAnimation(Motion.smooth) { model.change { $0.cells = all } }
    }

    private func set(_ r: Int, _ c: Int, _ s: String) {
        guard text(r, c) != s else { return }
        var all = cells.map { $0 + Array(repeating: "", count: columns - $0.count) }
        guard all.indices.contains(r), all[r].indices.contains(c) else { return }
        all[r][c] = s
        model.change { $0.cells = all }
    }
    private func insert(row: Int) { edit { $0.insert(Array(repeating: "", count: columns), at: row) }; here?.row = row }
    private func insert(column: Int) { edit { for i in $0.indices { $0[i].insert("", at: column) } }; here?.column = column }
    private func remove(row: Int) { here = nil; edit { $0.remove(at: row) } }
    private func remove(column: Int) { here = nil; edit { for i in $0.indices { $0[i].remove(at: column) } } }
    private func move(row: Int, by step: Int) { edit { $0.swapAt(row, row + step) }; here?.row = row + step }
    private func move(column: Int, by step: Int) { edit { for i in $0.indices { $0[i].swapAt(column, column + step) } }; here?.column = column + step }

    private func down(from r: Int, _ c: Int) {
        if r == cells.count - 1 { edit { $0.append(Array(repeating: "", count: columns)) } }
        Task { here = Place(row: r + 1, column: c) }
    }
    private func next(_ r: Int, _ c: Int) {
        if c < columns - 1 { here = Place(row: r, column: c + 1) } else if r < cells.count - 1 { here = Place(row: r + 1, column: 0) } else { down(from: r, 0) }
    }
}

/// What can be done with a table as a whole.
struct NoteTableMenu: View {
    let model: NoteBlockModel
    private var cells: [[String]] { model.line.cells ?? [] }

    var body: some View {
        Button { copy() } label: { Label("Скопировать таблицу", systemImage: "doc.on.doc") }
        Button { model.writer?.replace(model, with: cells.map { NoteLine(.body, $0.filter { !$0.isEmpty }.joined(separator: "\t")) }) } label: { Label("Преобразовать в текст", systemImage: "text.alignleft") }
        Button(role: .destructive) { model.remove() } label: { Label("Удалить таблицу", systemImage: "trash") }
    }

    private func copy() {
        let s = cells.map { $0.joined(separator: "\t") }.joined(separator: "\n")
        #if os(iOS)
        UIPasteboard.general.string = s
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #endif
    }
}

private extension View {
    /// The shape a block has while its menu is open; the Mac shows none.
    @ViewBuilder func previewShape(_ shape: some Shape) -> some View {
        #if os(iOS)
        contentShape(.contextMenuPreview, shape)
        #else
        self
        #endif
    }
}
