import SwiftUI

/// How fast a note goes on under the finger that pulls the selection to the edge, in points a second.
/// The system speeds up to well over a thousand, and the line one wanted is long gone.
enum NoteScrollPace {
    static let key = "notesSelectPace"
    static let range: ClosedRange<Double> = 60...1200
    static let usual: Double = 260

    static var now: CGFloat {
        let kept = UserDefaults.standard.double(forKey: key)
        return CGFloat(kept > 0 ? min(max(kept, range.lowerBound), range.upperBound) : usual)
    }

    /// Where a pace stands on the slider: each step makes it faster by the same part.
    static func place(of pace: Double) -> Double { log(min(max(pace, range.lowerBound), range.upperBound) / range.lowerBound) / log(range.upperBound / range.lowerBound) }
    static func pace(at place: Double) -> Double { range.lowerBound * pow(range.upperBound / range.lowerBound, place) }
}

struct NoteScrollPaceRow: View {
    @AppStorage(NoteScrollPace.key) private var pace = NoteScrollPace.usual

    var body: some View {
        Section {
            Slider(value: Binding(get: { NoteScrollPace.place(of: pace) }, set: { pace = NoteScrollPace.pace(at: $0) }), in: 0...1) {
                Text("Листание при выделении")
            } minimumValueLabel: { Image(systemName: "tortoise").foregroundStyle(.secondary) } maximumValueLabel: { Image(systemName: "hare").foregroundStyle(.secondary) }
                .labelsHidden()
                .accessibilityIdentifier("notes.select.pace")
        } header: { Text("Листание при выделении") } footer: {
            Text("С какой скоростью заметка листается, когда вы тянете выделение к краю экрана.")
        }
    }
}

#if os(iOS)
/// Moves the text on, evenly, for as long as the system asks for it.
@MainActor
final class NoteDrift {
    private weak var view: NoteTextView?
    private var link: CADisplayLink?, asked: CFTimeInterval = 0, began: CFTimeInterval = 0
    private var y: CGFloat = 0, end: CGFloat = 0

    init(_ view: NoteTextView) { self.view = view }

    /// Asked again every few hundredths of a second while the finger is at the edge.
    func go(to end: CGFloat) {
        guard let view else { return }
        asked = CACurrentMediaTime()
        if link != nil, (end > y) != (self.end > y) { stop() }
        self.end = end
        guard link == nil else { return }
        (y, began) = (view.contentOffset.y, asked)
        let link = CADisplayLink(target: Step(self), selector: #selector(Step.step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stop() { link?.invalidate(); link = nil }

    private func step(_ time: CFTimeInterval) {
        let now = CACurrentMediaTime()
        guard let view, view.window != nil, now - asked < 0.2, abs(end - y) > 0.1 else { return stop() }
        // Not at full pace from the first frame.
        let part = min(1, 0.25 + (now - began) / 0.5), way = NoteScrollPace.now * CGFloat(part * min(time, 1.0 / 30))
        y = end > y ? min(end, y + way) : max(end, y - way)
        view.contentOffset.y = y
    }

    private final class Step {
        weak var drift: NoteDrift?
        init(_ drift: NoteDrift) { self.drift = drift }
        @MainActor @objc func step(_ link: CADisplayLink) { if let drift { drift.step(link.targetTimestamp - link.timestamp) } else { link.invalidate() } }
    }
}
#endif
