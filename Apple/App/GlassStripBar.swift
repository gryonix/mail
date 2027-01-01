#if os(iOS)
import SwiftUI

/// Words side by side in Apple's own bar of glass, scrolled with the finger as the bar at the bottom is (`TabStrip`).
struct GlassStripBar: View {
    let titles: [String]
    let chosen: Int
    let select: (Int) -> Void

    var body: some View {
        if #available(iOS 26.0, *) { Bar(bar: self).frame(height: 44) } else { PlainStripBar(titles: titles, chosen: chosen, select: select) }
    }

    @available(iOS 26.0, *)
    private struct Bar: UIViewRepresentable {
        let bar: GlassStripBar

        func makeUIView(context: Context) -> GlassStripView { GlassStripView() }
        func updateUIView(_ view: GlassStripView, context: Context) {
            view.strip.onSelect = bar.select
            view.show(bar.titles, chosen: bar.chosen)
        }
    }
}

/// Gives `TabStrip` its place and its buttons.
@available(iOS 26.0, *)
final class GlassStripView: UIView {
    let strip = TabStrip()
    private var titles: [String] = [], chosen = 0
    private var built = CGSize.zero
    private var settling: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Apple's low bar: the words beside the picture, here alone.
        strip.traitOverrides.verticalSizeClass = .compact
        strip.spoken.accessibilityIdentifier = "search.kinds"
        addSubview(strip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    func show(_ titles: [String], chosen: Int) {
        if titles != self.titles { self.titles = titles; built = .zero; setNeedsLayout() }
        self.chosen = chosen
        guard built != .zero, strip.chosen != chosen else { return }
        strip.chosen = chosen
        strip.reveal(chosen, animated: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, !titles.isEmpty, built != bounds.size else { return }
        built = bounds.size
        UIView.performWithoutAnimation {
            strip.fill(titles.map { TabStrip.Button(title: $0, iconName: "", identifier: "") }, width: max(700, 170 * CGFloat(titles.count)), margin: 42, height: 83)
            place()
            strip.chosen = chosen
            strip.reveal(chosen, animated: false)
        }
        // Apple's bar builds its parts over several frames.
        settling?.cancel()
        settling = Task { [weak self] in
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self else { return }
                if !self.strip.isMoving { self.place() }
            }
        }
    }

    /// No wider than the buttons: they stand close together.
    private func place() {
        guard let row = strip.rowWidth else { return }
        let width = min(row, bounds.width)
        let frame = CGRect(x: (bounds.width - width) / 2, y: 0, width: width, height: bounds.height).insetBy(dx: 0, dy: -TabStrip.rise)
        if strip.frame != frame { strip.frame = frame }
        strip.settle()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { strip.frame.insetBy(dx: 0, dy: TabStrip.rise).contains(point) }
}
#endif
