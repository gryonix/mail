#if os(macOS)
import AppKit
import PencilKit
import SwiftUI

/// What the mouse draws with on the Mac. PencilKit has its strokes and inks there, but neither its canvas nor its tools.
@MainActor @Observable
final class MacPen {
    static let shared = MacPen()

    enum Tool: String, CaseIterable, Identifiable {
        case pen, pencil, marker, eraser
        var id: Self { self }
        var title: String {
            switch self {
            case .pen: String(localized: "Перо")
            case .pencil: String(localized: "Карандаш")
            case .marker: String(localized: "Маркер")
            case .eraser: String(localized: "Ластик")
            }
        }
        var symbol: String {
            switch self {
            case .pen: "pencil.tip"
            case .pencil: "pencil"
            case .marker: "highlighter"
            case .eraser: "eraser"
            }
        }
        var ink: PKInk.InkType { switch self { case .pencil: .pencil; case .marker: .marker; default: .pen } }
        /// Thin, middling, thick.
        var widths: [CGFloat] { switch self { case .marker: [10, 18, 30]; case .pencil: [2, 4, 8]; default: [2, 4, 9] } }
    }

    var tool = Tool.pen
    /// 0…2, thin to thick.
    var step = 1
    /// As on white paper: on a dark page black is drawn white, as PencilKit does.
    var color = Color.black
    var width: CGFloat { tool.widths[min(max(step, 0), 2)] }
}

/// The tools under the note while something is drawn.
struct MacDrawingBar: View {
    let done: () -> Void
    @State private var pen = MacPen.shared
    private static let colors: [Color] = [.black, .blue, .green, .yellow, .red]

    /// Apple's switch draws every symbol equally large: the dots are pictures.
    private static let dots: [NSImage] = [5, 9, 14].map { d in
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { r in
            NSBezierPath(ovalIn: r.insetBy(dx: (16 - d) / 2, dy: (16 - d) / 2)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    var body: some View {
        tools
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 14)
    }

    var tools: some View {
        HStack(spacing: 14) {
            Picker("Инструмент", selection: $pen.tool) {
                ForEach(MacPen.Tool.allCases) { Label($0.title, systemImage: $0.symbol).labelStyle(.iconOnly).help($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Толщина", selection: $pen.step) {
                ForEach(0..<3) { n in Image(nsImage: Self.dots[n]).tag(n) }
            }
            .pickerStyle(.segmented)
            .disabled(pen.tool == .eraser)
            HStack(spacing: 8) {
                ForEach(Self.colors, id: \.self) { c in
                    Button { pen.color = c } label: {
                        Circle().fill(c == .black ? Color.primary : c).frame(width: 18, height: 18).padding(3)
                            .overlay { if pen.color == c { Circle().strokeBorder(.secondary, lineWidth: 2) } }
                    }
                    .buttonStyle(.plain)
                }
                ColorPicker("Цвет", selection: $pen.color, supportsOpacity: false)
            }
            .disabled(pen.tool == .eraser)
            Button("Готово", action: done).keyboardShortcut(.cancelAction).buttonStyle(.glassProminent).tint(.notes)
        }
        .labelsHidden()
        .fixedSize()
    }
}

struct NoteCanvas: NSViewRepresentable {
    let model: NoteBlockModel
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> MacCanvas { MacCanvas(model) }

    func updateNSView(_ c: MacCanvas, context: Context) {
        let logical = model.line.width ?? width
        c.show(file: model.line.file, scale: width / max(logical, 1), dark: scheme == .dark)
        guard c.on != model.drawing else { return }
        c.on = model.drawing
        if model.drawing {
            Task { c.window?.makeFirstResponder(c) }
            model.writer?.tools.drawing = model
        } else {
            c.save()
            if model.writer?.tools.drawing === model { model.writer?.tools.drawing = nil }
        }
    }
}

/// The strokes are kept in the drawing's own measure, so that a page of another width shows them in their places.
final class MacCanvas: NSView {
    private let model: NoteBlockModel
    private(set) var drawing = PKDrawing()
    private var file: String?, scale: CGFloat = 1, dark = false, read = false, touched = false
    private var picture: NSImage?
    private var line: [PKStrokePoint] = [], began: TimeInterval = 0
    private let undoing = UndoManager()
    private var erasing = false
    var on = false { didSet { window?.invalidateCursorRects(for: self) } }

    init(_ model: NoteBlockModel) {
        self.model = model
        super.init(frame: .zero)
        // One step is one line, or all that one movement of the eraser took.
        undoing.groupsByEvent = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { on }
    override var mouseDownCanMoveWindow: Bool { false }
    override var undoManager: UndoManager? { undoing }
    /// Not being drawn in, it lets the touch through to the note.
    override func hitTest(_ point: NSPoint) -> NSView? { on ? super.hitTest(point) : nil }
    override func resetCursorRects() { if on { addCursorRect(bounds, cursor: .crosshair) } }

    func show(file: String?, scale: CGFloat, dark: Bool) {
        if !read || file != self.file {
            // What was just written comes back under its new name.
            if !touched { drawing = NoteDrawings.drawing(model.line) }
            (self.file, read, picture) = (file, true, nil)
        }
        if self.scale != scale || self.dark != dark { (self.scale, self.dark, picture) = (scale, dark, nil) }
        needsDisplay = true
    }

    override func setFrameSize(_ size: NSSize) {
        if size != frame.size { picture = nil }
        super.setFrameSize(size)
    }

    override func draw(_ dirty: NSRect) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        if picture == nil, !drawing.strokes.isEmpty {
            let box = CGRect(x: 0, y: 0, width: bounds.width / scale, height: bounds.height / scale)
            picture = NoteDrawings.image(drawing, box, dark: dark, scale: scale * (window?.backingScaleFactor ?? 2))
        }
        if !drawing.strokes.isEmpty { picture?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
        guard let first = line.first else { return }
        // The line under the mouse, until it is a stroke like the others.
        let path = NSBezierPath(), pen = MacPen.shared
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.lineWidth = pen.width * scale
        path.move(to: CGPoint(x: first.location.x * scale, y: first.location.y * scale))
        for p in line { path.line(to: CGPoint(x: p.location.x * scale, y: p.location.y * scale)) }
        let ink = NSColor(pen.color)
        (dark ? Self.onDark(ink) : ink).withAlphaComponent(pen.tool == .marker ? 0.5 : 1).setStroke()
        path.stroke()
    }

    /// Black and grey turn round on a dark page, colours stay; the finished stroke PencilKit turns by itself.
    private static func onDark(_ c: NSColor) -> NSColor {
        guard let c = c.usingColorSpace(.sRGB), c.saturationComponent < 0.15 else { return c }
        return NSColor(white: 1 - c.brightnessComponent, alpha: 1)
    }

    // MARK: The mouse

    private func point(_ e: NSEvent) -> PKStrokePoint {
        let p = convert(e.locationInWindow, from: nil), w = MacPen.shared.width
        // A trackpad and a tablet tell how hard they are pressed, a mouse does not.
        let force = e.subtype == .tabletPoint ? CGFloat(max(e.pressure, 0.2)) : 1
        return PKStrokePoint(location: CGPoint(x: p.x / scale, y: p.y / scale), timeOffset: e.timestamp - began,
                             size: CGSize(width: w * force, height: w * force), opacity: 1, force: force, azimuth: 0, altitude: .pi / 2)
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        began = e.timestamp
        if MacPen.shared.tool == .eraser { erasing = true; erase(at: point(e).location) } else { line = [point(e)] }
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        if MacPen.shared.tool == .eraser { return erase(at: point(e).location) }
        let p = point(e)
        guard let last = line.last, hypot(p.location.x - last.location.x, p.location.y - last.location.y) > 0.6 else { return }
        line.append(p)
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        if MacPen.shared.tool == .eraser { endErasing(); return save() }
        guard let first = line.first else { return }
        // A curve needs a few points; a dot has one.
        while line.count < 4 { line.append(line.last ?? first) }
        let stroke = PKStroke(ink: PKInk(MacPen.shared.tool.ink, color: NSColor(MacPen.shared.color)), path: PKStrokePath(controlPoints: line, creationDate: .now))
        line = []
        change(PKDrawing(strokes: drawing.strokes + [stroke]))
        // Near the lower edge it makes room for more.
        let low = drawing.bounds.maxY
        if low > bounds.height / scale - 40, low < 3000 { model.line.height = low + 160 }
        save()
    }

    private func erase(at p: CGPoint) {
        let near = 8 / scale
        let left = drawing.strokes.filter { s in
            guard s.renderBounds.insetBy(dx: -near, dy: -near).contains(p) else { return true }
            return !s.path.interpolatedPoints(by: .distance(3)).contains {
                let at = $0.location.applying(s.transform)
                return hypot(at.x - p.x, at.y - p.y) < near + $0.size.width / 2
            }
        }
        if left.count != drawing.strokes.count { change(PKDrawing(strokes: left)) }
    }

    private func endErasing() {
        erasing = false
        if undoing.groupingLevel > 0 { undoing.endUndoGrouping() }
    }

    private func change(_ new: PKDrawing) {
        let old = drawing, opens = undoing.groupingLevel == 0
        if opens { undoing.beginUndoGrouping() }
        defer { if opens, !erasing { undoing.endUndoGrouping() } }
        undoing.registerUndo(withTarget: self) { c in MainActor.assumeIsolated { c.change(old); c.save() } }
        (drawing, touched, picture) = (new, true, nil)
        needsDisplay = true
    }

    func save() {
        guard touched, line.isEmpty else { return }
        NoteDrawings.keep(drawing, model, model.writer?.locked == true) { [weak self] in
            guard let self else { return }
            (file, touched) = (model.line.file, false)
        }
    }
}
#endif
