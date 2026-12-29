import SwiftUI

/// The look of the app's AI work, after Apple Intelligence: a glow in its
/// colours that turns round the edge of whatever the model is working on, text
/// that comes in softly glyph by glyph, and lines that shimmer while there is
/// nothing to show yet. With reduced motion everything stands still.
enum Intelligence {
    /// Apple Intelligence's own colours, in the order they go round.
    static let colors: [Color] = [
        Color(red: 0.74, green: 0.51, blue: 0.95),   // violet
        Color(red: 0.96, green: 0.73, blue: 0.92),   // pink
        Color(red: 0.55, green: 0.62, blue: 1.00),   // blue
        Color(red: 1.00, green: 0.40, blue: 0.47),   // red
        Color(red: 1.00, green: 0.73, blue: 0.44),   // orange
        Color(red: 0.78, green: 0.53, blue: 1.00),   // violet again, so the ring closes
    ]

    static func gradient(angle: Angle) -> AngularGradient {
        AngularGradient(colors: colors + [colors[0]], center: .center, angle: angle)
    }

    /// The icon for "made by AI": Apple's own when Apple's model made it.
    static var symbol: String { "apple.intelligence" }
}

// MARK: The glow

private struct IntelligenceGlow: ViewModifier {
    let active: Bool
    let cornerRadius: CGFloat
    /// A quiet ring in the same colours stays when the work is done.
    let settled: Bool

    func body(content: Content) -> some View {
        content.overlay {
            ZStack {
                if active {
                    TimelineView(.animation(paused: Motion.reduces)) { context in
                        let turn = context.date.timeIntervalSinceReferenceDate
                        let angle = Angle.degrees(turn.truncatingRemainder(dividingBy: 4) / 4 * 360)
                        ZStack {
                            shape.stroke(Intelligence.gradient(angle: angle), lineWidth: 6).blur(radius: 10).opacity(0.75)
                            shape.stroke(Intelligence.gradient(angle: angle), lineWidth: 3).blur(radius: 3)
                            shape.stroke(Intelligence.gradient(angle: angle), lineWidth: 1.5)
                        }
                    }
                    .transition(.opacity)
                } else if settled {
                    shape.stroke(Intelligence.gradient(angle: .degrees(20)), lineWidth: 1)
                        .opacity(0.7)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.6), value: active)
            .allowsHitTesting(false)
        }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: cornerRadius, style: .continuous) }
}

extension View {
    /// The Apple Intelligence glow round this view while `active`.
    func intelligenceGlow(_ active: Bool, cornerRadius: CGFloat = 14, settled: Bool = false) -> some View {
        modifier(IntelligenceGlow(active: active, cornerRadius: cornerRadius, settled: settled))
    }
}

// MARK: Text coming in

/// Draws a text with each glyph in turn coming out of a blur, from a little
/// below, in the gradient's colours, and settling into the text's own colour.
private struct RevealRenderer: TextRenderer, Animatable {
    var elapsed: Double
    let step: Double
    static let glyphTime = 0.5

    var animatableData: Double {
        get { elapsed }
        set { elapsed = newValue }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        var index = 0
        for line in layout {
            for run in line {
                for glyph in run {
                    let start = Double(index) * step
                    index += 1
                    let t = min(max((elapsed - start) / Self.glyphTime, 0), 1)
                    guard t > 0 else { continue }
                    let eased = 1 - pow(1 - t, 3)
                    var copy = context
                    copy.opacity = eased
                    if eased < 1 {
                        copy.addFilter(.blur(radius: (1 - eased) * 5))
                        copy.translateBy(x: 0, y: (1 - eased) * 5)
                    }
                    copy.draw(glyph)
                    // A wash of colour over the glyph as it arrives, fading away.
                    if eased < 1 {
                        var tint = context
                        tint.opacity = (1 - eased) * 0.9
                        tint.translateBy(x: 0, y: (1 - eased) * 5)
                        let hue = Intelligence.colors[(index / 6) % Intelligence.colors.count]
                        tint.addFilter(.colorMultiply(hue))
                        tint.draw(glyph)
                    }
                }
            }
        }
    }
}

/// A text that comes in glyph by glyph the first time it is shown and every
/// time it changes; at once with reduced motion.
struct RevealText: View {
    let text: String
    @State private var elapsed: Double = 0

    var body: some View {
        Text(text)
            .textRenderer(RevealRenderer(elapsed: elapsed, step: step))
            .onAppear { play() }
            .onChange(of: text) { play() }
    }

    /// The whole text in at most about a second and a half, however long it is.
    private var step: Double { min(0.02, 1.0 / Double(max(text.count, 1))) }
    private var total: Double { Double(text.count) * step + RevealRenderer.glyphTime }

    private func play() {
        guard !Motion.reduces else { elapsed = 1_000; return }
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { elapsed = 0 }
        withAnimation(.linear(duration: total)) { elapsed = total }
    }
}

// MARK: Waiting

/// Grey lines with the intelligence colours sweeping across them: the shape of
/// an answer that is on its way.
struct ShimmerLines: View {
    var lines = 3

    var body: some View {
        TimelineView(.animation(paused: Motion.reduces)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
            VStack(alignment: .leading, spacing: 8) {
                ForEach(0..<lines, id: \.self) { i in
                    Capsule()
                        .fill(.quaternary)
                        .overlay {
                            GeometryReader { geo in
                                LinearGradient(
                                    colors: [.clear] + Intelligence.colors.map { $0.opacity(0.55) } + [.clear],
                                    startPoint: .leading, endPoint: .trailing)
                                .frame(width: geo.size.width * 0.8)
                                .offset(x: (phase * 2.2 - 0.9 - Double(i) * 0.12) * geo.size.width)
                            }
                            .clipShape(Capsule())
                        }
                        .frame(height: 9)
                        .frame(maxWidth: i == lines - 1 ? 180 : .infinity, alignment: .leading)
                }
            }
        }
        .accessibilityHidden(true)
    }
}
