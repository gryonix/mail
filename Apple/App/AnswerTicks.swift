import Observation

/// Tells the view that shows one answer (a photo, a logo, a gist) that this one has come, and no other view.
/// With a single counter for all of them, every row of the list was drawn anew for each answer to one letter.
@MainActor
final class AnswerTicks {
    @MainActor @Observable
    fileprivate final class Tick { var n = 0 }

    private var all: [String: Tick] = [:]

    /// Called while drawing: this view is drawn again once `changed` is said of the same key.
    func watch(_ key: String) {
        let tick = all[key] ?? Tick()
        all[key] = tick
        _ = tick.n
    }

    func changed(_ key: String) { all[key]?.n += 1 }
    func allChanged() { for tick in all.values { tick.n += 1 } }
}
