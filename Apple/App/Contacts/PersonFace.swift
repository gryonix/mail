import PhotosUI
import SwiftUI

/// A picture made here: letters or an emoji on one of the gradients.
struct PersonFace: Equatable {
    enum Style: String, CaseIterable, Identifiable {
        case rounded, plain, serif, mono
        var id: String { rawValue }
        var design: Font.Design { switch self { case .rounded: .rounded; case .plain: .default; case .serif: .serif; case .mono: .monospaced } }
    }
    var text = ""
    var emoji = false
    var style = Style.rounded
    var color = 0

    static let colors: [[Color]] = [
        Monogram.colors, pair(0xFFB35C, 0xF07A1F), pair(0xB4B8C0, 0x7C818B), pair(0xC79BF2, 0x8A55D6), pair(0xFF9EC4, 0xEB5A94), pair(0xC9A37E, 0x8F6844),
        pair(0x7CB8FF, 0x2F78E8), pair(0x74D6CB, 0x259A92), pair(0x6C7FB8, 0x2B3A73), pair(0xFF8A80, 0xD93A35), pair(0x8ADDF7, 0x30A5D3), pair(0xE3D2AC, 0xB59B68),
        pair(0xB4BE74, 0x77843A), pair(0x8FDC8B, 0x3DA84A), pair(0xFFDD70, 0xEDB01E),
    ]
    private static func pair(_ a: UInt32, _ b: UInt32) -> [Color] {
        [a, b].map { Color(red: Double($0 >> 16 & 255) / 255, green: Double($0 >> 8 & 255) / 255, blue: Double($0 & 255) / 255) }
    }
}

struct PersonFaceView: View {
    let face: PersonFace
    let size: CGFloat

    var body: some View {
        ZStack {
            LinearGradient(colors: PersonFace.colors[face.color], startPoint: .top, endPoint: .bottom)
            Text(face.text).font(.system(size: size * (face.emoji ? 0.56 : 0.42), weight: .semibold, design: face.style.design)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.3).padding(size * 0.08)
        }
        .frame(width: size, height: size)
    }

    /// Square, as the address book keeps pictures; whoever shows it cuts the circle.
    @MainActor static func data(_ face: PersonFace) -> Data? {
        let r = ImageRenderer(content: PersonFaceView(face: face, size: 300))
        r.scale = 2
        return r.cgImage.flatMap(jpeg)
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let to = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(to) ? out as Data : nil
    }
}

/// "Choose an Avatar": a photo, the initials or an emoji, and ready suggestions.
struct PersonFacePage: View {
    let initials: String
    let done: (Data) -> Void
    @State private var picking = false
    @State private var item: PhotosPickerItem?
    @State private var cropping: Crop?
    @State private var making: PersonFace?
    @Environment(\.dismiss) private var dismiss

    private struct Crop: Identifiable, Hashable {
        let id = UUID()
        let image: CGImage
        static func == (a: Self, b: Self) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    HStack(spacing: 26) {
                        way("Фото", "photo.fill", .blue) { picking = true }
                        way("Монограмма", "textformat", .green) { making = PersonFace(text: initials) }
                        way("Эмодзи", "face.smiling.fill", .yellow) { making = PersonFace(text: "🙂", emoji: true, color: 6) }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Предложения").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 16)], spacing: 16) {
                            ForEach(PersonFace.colors.indices, id: \.self) { i in
                                let face = PersonFace(text: initials.isEmpty ? "🙂" : initials, emoji: initials.isEmpty, color: i)
                                Button { Haptics.play(.selection); making = face } label: { PersonFaceView(face: face, size: 84).clipShape(.circle) }.buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle("Выбор аватара").inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } } }
            .navigationDestination(item: $cropping) { c in PersonCropPage(image: c.image, done: finish) }
            .navigationDestination(isPresented: $making.shown()) { if let making { PersonFaceMaker(face: making, done: finish) } }
        }
        .photosPicker(isPresented: $picking, selection: $item, matching: .images)
        .onChange(of: item) { _, chosen in
            guard let chosen else { return }
            item = nil
            Task {
                guard let data = try? await chosen.loadTransferable(type: Data.self) else { return }
                let image = await Task.detached { () -> CGImage? in
                    // Turned upright, and no larger than a card can use.
                    guard let from = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(from, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 2000] as CFDictionary)
                }.value
                if let image { cropping = Crop(image: image) }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 560)
        #endif
    }

    private func finish(_ data: Data) { Haptics.play(.success); done(data); dismiss() }

    private func way(_ title: LocalizedStringKey, _ symbol: String, _ color: Color, _ run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.tap); run() } label: {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title).foregroundStyle(.white).frame(width: 72, height: 72).background(color.gradient, in: .circle)
                Text(title).font(.subheadline)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct PersonFaceMaker: View {
    @State var face: PersonFace
    let done: (Data) -> Void
    @FocusState private var writing: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                PersonFaceView(face: face, size: 200).clipShape(.circle).animation(Motion.smooth, value: face.color)
                field.padding(.vertical, 8).frame(width: 150).background(.quaternary.opacity(0.7), in: .capsule)
                    .onChange(of: face.text) { _, new in
                        let cut = face.emoji ? String(new.suffix(1)) : String(new.prefix(3))
                        if cut != new { face.text = cut }
                    }
                if !face.emoji {
                    HStack(spacing: 12) {
                        ForEach(PersonFace.Style.allCases) { style in
                            let on = face.style == style
                            Button { Haptics.play(.selection); withAnimation(Motion.smooth) { face.style = style } } label: {
                                Text(verbatim: "Aa").font(.system(size: 20, weight: .semibold, design: style.design)).foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                                    .frame(width: 56, height: 40).background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary.opacity(0.7)), in: .capsule).contentShape(.capsule)
                            }
                            .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: 14)], spacing: 14) {
                    ForEach(PersonFace.colors.indices, id: \.self) { i in
                        Button { Haptics.play(.selection); face.color = i } label: {
                            Circle().fill(LinearGradient(colors: PersonFace.colors[i], startPoint: .top, endPoint: .bottom)).frame(width: 46, height: 46)
                                .overlay { if face.color == i { Circle().strokeBorder(.tint, lineWidth: 3).padding(-5) } }
                        }
                        .buttonStyle(.plain).accessibilityLabel("Цвет \(i + 1)").accessibilityAddTraits(face.color == i ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 8)
            }
            .padding(20)
        }
        .navigationTitle(face.emoji ? "Эмодзи" : "Монограмма").inlineNavigationTitle()
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Выбрать") { if let d = PersonFaceView.data(face) { done(d) } }.disabled(face.text.trimmed.isEmpty) } }
        #if os(macOS)
        .task { if face.emoji { try? await Task.sleep(for: .milliseconds(500)); writing = true } }
        #endif
    }

    @ViewBuilder private var field: some View {
        #if os(iOS)
        if face.emoji { EmojiField(text: $face.text).frame(height: 28) } else { letters }
        #else
        letters
        #endif
    }

    private var letters: some View {
        TextField(face.emoji ? "Эмодзи" : "Инициалы", text: $face.text).multilineTextAlignment(.center).font(.title2).focused($writing).textFieldStyle(.plain)
    }
}

#if os(iOS)
/// A field that opens on the emoji keyboard.
private struct EmojiField: UIViewRepresentable {
    @Binding var text: String

    final class Field: UITextField {
        override var textInputContextIdentifier: String? { "" }
        override var textInputMode: UITextInputMode? { UITextInputMode.activeInputModes.first { $0.primaryLanguage == "emoji" } ?? super.textInputMode }
    }

    func makeCoordinator() -> Writer { Writer(text: $text) }
    func makeUIView(context: Context) -> Field {
        let f = Field()
        f.textAlignment = .center
        f.font = .preferredFont(forTextStyle: .title2)
        f.text = text
        f.addTarget(context.coordinator, action: #selector(Writer.changed), for: .editingChanged)
        Task { try? await Task.sleep(for: .milliseconds(500)); f.becomeFirstResponder() }
        return f
    }
    func updateUIView(_ f: Field, context: Context) { if f.text != text { f.text = text } }

    @MainActor final class Writer: NSObject {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ f: UITextField) { text.wrappedValue = f.text ?? "" }
    }
}
#endif

/// "Move and Scale": the photo under a round window.
private struct PersonCropPage: View {
    let image: CGImage
    let done: (Data) -> Void
    @State private var zoom: CGFloat = 1
    @State private var from: CGFloat = 1
    @State private var move = CGSize.zero
    @State private var moved = CGSize.zero

    var body: some View {
        GeometryReader { g in
            let side = max(120, min(g.size.width, g.size.height) - 40)
            let fit = side / CGFloat(min(image.width, image.height)), w = CGFloat(image.width) * fit, h = CGFloat(image.height) * fit
            ZStack {
                Color.black
                Image(decorative: image, scale: 1).resizable().frame(width: w * zoom, height: h * zoom).offset(move)
                Color.black.opacity(0.55).mask { Rectangle().overlay { Circle().frame(width: side, height: side).blendMode(.destinationOut) }.compositingGroup() }
                Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1).frame(width: side, height: side)
            }
            // The photo is wider than the page: the round window stays in the middle of the page, not of the photo.
            .frame(width: g.size.width, height: g.size.height).clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture().onChanged { move = CGSize(width: moved.width + $0.translation.width, height: moved.height + $0.translation.height) }.onEnded { _ in settle(side, w, h) })
            .simultaneousGesture(MagnifyGesture().onChanged { zoom = min(6, max(0.7, from * $0.magnification)) }.onEnded { _ in settle(side, w, h) })
            .onTapGesture(count: 2) { withAnimation(Motion.smooth) { zoom = zoom > 1.1 ? 1 : 2 }; settle(side, w, h) }
            .toolbar {
                #if os(iOS)
                // The page is black, the bar's own title would be too.
                ToolbarItem(placement: .principal) { Text("Размер и положение").font(.headline).foregroundStyle(.white) }
                #endif
                ToolbarItem(placement: .confirmationAction) { Button("Выбрать") { if let d = cut(side, fit) { done(d) } } }
            }
        }
        .ignoresSafeArea()
        .navigationTitle("Размер и положение").inlineNavigationTitle()
        #if os(iOS)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .environment(\.colorScheme, .dark)
        #endif
    }

    /// The window is always filled.
    private func settle(_ side: CGFloat, _ w: CGFloat, _ h: CGFloat) {
        withAnimation(Motion.smooth) {
            zoom = max(1, zoom)
            let x = max(0, (w * zoom - side) / 2), y = max(0, (h * zoom - side) / 2)
            move = CGSize(width: min(x, max(-x, move.width)), height: min(y, max(-y, move.height)))
        }
        (from, moved) = (zoom, move)
    }

    private func cut(_ side: CGFloat, _ fit: CGFloat) -> Data? {
        let k = 1 / (fit * zoom), edge = side * k
        let box = CGRect(x: CGFloat(image.width) / 2 - move.width * k - edge / 2, y: CGFloat(image.height) / 2 - move.height * k - edge / 2, width: edge, height: edge)
        return image.cropping(to: box.integral).flatMap(PersonFaceView.jpeg)
    }
}
