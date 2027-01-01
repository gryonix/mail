#if os(iOS)
import SwiftUI
import UIKit

/// The bar of the sections before iOS 26: Apple's holds five there, and this one lies over it, as wide, on the same
/// ground, with a button for every section, and is scrolled with the finger.
@MainActor
final class PlainSectionBar: UIView {
    private let ground = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial)), line = UIView()
    private let scroll = UIScrollView(), row = UIStackView()
    private var names: [String] = [], chosen = ""
    private var onSelect: ((String) -> Void)?, onAgain: (() -> Void)?

    private init(bar: UITabBar) {
        super.init(frame: bar.bounds)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Its own ground: Apple's goes away over a page that seems to end above the bar, and the calendar was seen through.
        ground.frame = bounds
        ground.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        line.backgroundColor = .separator
        addSubview(ground)
        addSubview(line)
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.frame = bounds
        scroll.addSubview(row)
        addSubview(scroll)
        bar.addSubview(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    static func on(_ bar: UITabBar) -> PlainSectionBar { shown(in: bar) ?? PlainSectionBar(bar: bar) }
    static func shown(in bar: UITabBar) -> PlainSectionBar? { bar.subviews.lazy.compactMap { $0 as? PlainSectionBar }.first }

    func show(_ names: [String], chosen: String, select: @escaping (String) -> Void, again: @escaping () -> Void) {
        (onSelect, onAgain) = (select, again)
        guard let bar = superview as? UITabBar else { return }
        isHidden = names.count <= 5
        for v in bar.subviews where v is UIControl { v.isHidden = !isHidden }
        guard !isHidden else { return }
        if bar.subviews.last !== self { bar.bringSubviewToFront(self) }
        if names != self.names {
            self.names = names
            row.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for name in names { row.addArrangedSubview(button(name)) }
            self.chosen = ""
            setNeedsLayout()
        }
        guard chosen != self.chosen else { return }
        let first = self.chosen.isEmpty
        self.chosen = chosen
        for (name, v) in zip(names, row.arrangedSubviews) {
            v.tintColor = name == chosen ? tintColor : .secondaryLabel
            v.accessibilityTraits = name == chosen ? [.button, .selected] : .button
        }
        layoutIfNeeded()
        reveal(animated: !first && !Motion.reduces)
    }

    private func button(_ name: String) -> UIButton {
        var look = UIButton.Configuration.plain()
        look.image = UIImage(systemName: TabBarLayout.symbol[name] ?? "circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        look.imagePlacement = .top
        look.imagePadding = 3
        look.contentInsets = .init(top: 5, leading: 4, bottom: 2, trailing: 4)
        look.attributedTitle = AttributedString(TabBarLayout.title[name] ?? name, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 10, weight: .medium)]))
        look.titleLineBreakMode = .byTruncatingTail
        let b = UIButton(configuration: look, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            if name == self.chosen { self.onAgain?() } else { self.onSelect?(name) }
        })
        b.accessibilityLabel = TabBarLayout.title[name] ?? name
        return b
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !names.isEmpty, bounds.width > 0 else { return }
        line.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1 / max(traitCollection.displayScale, 1))
        // Half a button at the edge says that there is more.
        let height = min(49, bounds.height), step = max(bounds.width / 5.5, 68)
        row.distribution = .fillEqually
        row.frame = CGRect(x: 0, y: 0, width: step * CGFloat(names.count), height: height)
        scroll.contentSize = CGSize(width: row.frame.width, height: height)
    }

    private func reveal(animated: Bool) {
        guard let i = names.firstIndex(of: chosen), row.arrangedSubviews.indices.contains(i) else { return }
        row.layoutIfNeeded()
        let v = row.arrangedSubviews[i].frame, most = max(0, scroll.contentSize.width - scroll.bounds.width)
        scroll.setContentOffset(CGPoint(x: min(max(v.midX - scroll.bounds.width / 2, 0), most), y: 0), animated: animated)
    }

    /// The button at a point of the bar, for the menu of a long touch.
    func held(at p: CGPoint) -> (name: String, box: CGRect)? {
        guard !isHidden else { return nil }
        for (name, v) in zip(names, row.arrangedSubviews) {
            let box = row.convert(v.frame, to: self)
            if box.contains(p) { return (name, box.intersection(bounds)) }
        }
        return nil
    }
}

/// Words side by side that are scrolled with the finger, before iOS 26.
struct PlainStripBar: View {
    let titles: [String]
    let chosen: Int
    let select: (Int) -> Void

    var body: some View {
        ScrollViewReader { to in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(titles.indices, id: \.self) { i in
                        Button { select(i) } label: {
                            Text(titles[i]).font(.subheadline.weight(.medium)).padding(.horizontal, 14).frame(height: 36)
                                .foregroundStyle(i == chosen ? Color.accentColor : .primary)
                                .background { if i == chosen { Capsule().fill(.quaternary) } }
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(i == chosen ? .isSelected : [])
                        .id(i)
                    }
                }
                .padding(4)
            }
            .clipShape(.capsule)
            .background(.regularMaterial, in: .capsule)
            .onChange(of: chosen) { _, now in withAnimation(Motion.smooth) { to.scrollTo(now, anchor: .center) } }
        }
        .accessibilityIdentifier("search.kinds")
    }
}
#endif
