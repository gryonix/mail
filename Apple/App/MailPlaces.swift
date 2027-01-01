import SwiftUI

/// "Return to where I stopped", for Mail: how far a list and a letter were scrolled, also after the app was closed.
/// Only where it was turned on in the settings of the list; without it everything opens at its top, as before.
@MainActor
enum MailPlaces {
    nonisolated static let key = "mailKeepsScroll"
    /// It belongs to this device and does not travel: the numbers of letters are of its own database.
    nonisolated static let placesKey = "mailScrollPlaces"
    /// A list left longer ago has new letters on top, and those are what one looks for.
    static let listLasts: TimeInterval = 3600

    static var on: Bool { UserDefaults.standard.bool(forKey: key) }

    struct Place: Codable, Equatable {
        /// List: the letter at its top.
        var row: String?
        /// List: how high on the screen that row stood. Letter: how far down, and how large the page was, so that it is found again on a page of another size.
        var y = 0.0, height = 0.0
        /// The newest letter of the conversation: with another one on top the page is another.
        var top: String?
        var date = Date.now
    }

    static func list(_ id: String) -> Place? {
        read("l|" + id).flatMap { -$0.date.timeIntervalSinceNow < listLasts ? $0 : nil }
    }
    static func letter(_ id: String) -> Place? { read("m|" + id) }
    static func keep(list id: String, _ place: Place?) { write("l|" + id, place) }
    static func keep(letter id: String, _ place: Place?) { write("m|" + id, place) }

    private static func all() -> [String: Place] {
        UserDefaults.standard.data(forKey: placesKey).flatMap { try? JSONDecoder().decode([String: Place].self, from: $0) } ?? [:]
    }

    private static func read(_ id: String) -> Place? { on ? all()[id] : nil }

    private static func write(_ id: String, _ place: Place?) {
        guard on else { return }
        var now = all()
        guard place != nil || now[id] != nil else { return }
        now[id] = place
        if now.count > 200 { for old in now.sorted(by: { $0.value.date < $1.value.date }).prefix(now.count - 200) { now[old.key] = nil } }
        UserDefaults.standard.set(try? JSONEncoder().encode(now), forKey: placesKey)
    }
}

/// The system's own table behind a list. It knows to the point where its rows stand; SwiftUI does not say it, and measuring
/// every row from there took the taps from them (2026-12-30).
@MainActor
final class ListTable {
    #if os(iOS)
    final class Probe: UIView {}
    fileprivate weak var probe: Probe?
    private var table: UICollectionView? { nearest() }

    /// The first row that begins under the bars, and how far below the list's upper edge it stands.
    func top() -> (row: Int, y: Double)? {
        guard let table else { return nil }
        let edge = table.contentOffset.y + table.adjustedContentInset.top - 8
        return table.indexPathsForVisibleItems.filter { $0.section == 0 }.sorted()
            .compactMap { table.layoutAttributesForItem(at: $0) }.first { $0.frame.minY >= edge }
            .map { ($0.indexPath.item, $0.frame.minY - table.contentOffset.y) }
    }

    /// The rows above it are only as tall as they are thought to be until they were drawn: whether it stands there now.
    func bring(_ row: Int, to y: Double) -> Bool {
        guard let table, table.numberOfSections > 0, row < table.numberOfItems(inSection: 0),
              let frame = table.layoutAttributesForItem(at: IndexPath(item: row, section: 0))?.frame else { return false }
        let last = table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height
        let to = max(min(frame.minY - y, last), -table.adjustedContentInset.top)
        if abs(to - table.contentOffset.y) < 1 { return true }
        table.setContentOffset(CGPoint(x: table.contentOffset.x, y: to), animated: false)
        table.layoutIfNeeded()
        return false
    }
    #else
    final class Probe: NSView {}
    fileprivate weak var probe: Probe?
    private var table: NSTableView? { nearest() }

    func top() -> (row: Int, y: Double)? {
        guard let table, let clip = table.enclosingScrollView?.contentView else { return nil }
        let seen = clip.bounds, edge = seen.minY + clip.contentInsets.top - 8
        let rows = table.rows(in: seen)
        return (rows.lowerBound..<rows.upperBound).first { table.rect(ofRow: $0).minY >= edge }.map { ($0, table.rect(ofRow: $0).minY - seen.minY) }
    }

    func bring(_ row: Int, to y: Double) -> Bool {
        guard let table, row < table.numberOfRows, let scroll = table.enclosingScrollView else { return false }
        let clip = scroll.contentView, to = table.rect(ofRow: row).minY - y
        if abs(to - clip.bounds.minY) < 1 { return true }
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: CGPoint(x: clip.bounds.minX, y: to), size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
        return false
    }
    #endif

    /// The table the probe lies behind: the nearest one up the tree of views.
    private func nearest<T>() -> T? {
        func first(_ v: Tree) -> T? { v as? T ?? v.subviews.lazy.compactMap(first).first }
        var at = probe?.superview
        while let here = at {
            if let found = first(here) { return found }
            at = here.superview
        }
        return nil
    }
}

#if os(iOS)
private typealias Tree = UIView
private struct TableProbe: UIViewRepresentable {
    let table: ListTable
    func makeUIView(context: Context) -> ListTable.Probe { let v = ListTable.Probe(); table.probe = v; return v }
    func updateUIView(_ v: ListTable.Probe, context: Context) { table.probe = v }
}
#else
private typealias Tree = NSView
private struct TableProbe: NSViewRepresentable {
    let table: ListTable
    func makeNSView(context: Context) -> ListTable.Probe { let v = ListTable.Probe(); table.probe = v; return v }
    func updateNSView(_ v: ListTable.Probe, context: Context) { table.probe = v }
}
#endif

/// Keeps the letter at the top of a list, and brings the list back to it once.
struct KeepsListPlace: ViewModifier {
    @AppStorage(MailPlaces.key) private var on = false
    let identity: String
    let rows: [MessageRowItem]
    let now: () -> [MessageRowItem]
    let more: () -> Void
    @State private var table = ListTable()
    @State private var asked: String?
    @State private var touched = false

    func body(content: Content) -> some View {
        content
            .background { if on { TableProbe(table: table).frame(width: 0, height: 0) } }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting { touched = true }
                guard on, phase == .idle, touched else { return }
                let from = context.geometry.contentOffset.y + context.geometry.contentInsets.top
                let top = from < 60 ? nil : table.top().flatMap { t in rows.indices.contains(t.row) ? MailPlaces.Place(row: rows[t.row].id, y: t.y) : nil }
                MailPlaces.keep(list: identity, top)
            }
            .task(id: "\(identity)|\(rows.isEmpty)") {
                guard on, asked != identity, !rows.isEmpty else { return }
                asked = identity
                touched = false
                guard let place = MailPlaces.list(identity), let row = place.row else { return }
                await go(to: row, place.y)
            }
    }

    private func go(to row: String, _ y: Double) async {
        // The search field folds itself away first.
        try? await Task.sleep(for: .milliseconds(250))
        for _ in 0..<30 {
            guard !Task.isCancelled, !touched else { return }
            // As the list has it now, not as it was when this began.
            if let at = now().firstIndex(where: { $0.id == row }) {
                if table.bring(at, to: y) { return await stay(row, y, at) }
            } else {
                // Further down than the first page. What is on the device comes at once.
                more()
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Letters that came while the app was away arrive a moment later, above: the list does not move for them.
    private func stay(_ row: String, _ y: Double, _ at: Int) async {
        var last = at
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, !touched else { return }
            if let at = now().firstIndex(where: { $0.id == row }), at != last, table.bring(at, to: y) { last = at }
        }
    }
}

/// Keeps how far a letter was read, and opens it there.
struct KeepsLetterPlace: ViewModifier {
    @AppStorage(MailPlaces.key) private var on = false
    let letter: String
    /// The newest letter on the page; nil until it is known what the page shows.
    let top: String?
    @Binding var touched: Bool
    @State private var position = ScrollPosition()
    @State private var size = ScrollGeometry(contentOffset: .zero, contentSize: .zero, contentInsets: .init(), containerSize: .zero)

    func body(content: Content) -> some View {
        if on {
            content
                .scrollPosition($position)
                .onScrollGeometryChange(for: CGSize.self) { CGSize(width: $0.containerSize.height, height: $0.contentSize.height) } action: { _, now in
                    size = .init(contentOffset: .zero, contentSize: .init(width: 0, height: now.height), contentInsets: .init(), containerSize: .init(width: 0, height: now.width))
                }
                .onScrollPhaseChange { _, phase, context in
                    guard phase == .idle, touched, let top else { return }
                    let y = context.geometry.contentOffset.y + context.geometry.contentInsets.top
                    MailPlaces.keep(letter: letter, y < 60 ? nil : .init(y: y, height: context.geometry.contentSize.height, top: top))
                }
                .task(id: "\(letter)|\(top ?? "")") { await go() }
        } else {
            content
        }
    }

    /// The page is still growing while the letter loads: it is moved once it is as tall as it was, or has stopped growing.
    private func go() async {
        guard let top, let place = MailPlaces.letter(letter), place.top == top, place.height > 0 else { return }
        var last = 0.0, still = 0
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, !touched else { return }
            let now = size.contentSize.height
            if abs(now - place.height) < 4 { break }
            still = now == last ? still + 1 : 0
            last = now
            if now > size.containerSize.height, still >= 9 { break }
        }
        guard !touched else { return }
        let now = size.contentSize.height
        let y = min(place.y / place.height * now, now - size.containerSize.height)
        if y > 0 { position.scrollTo(y: y) }
    }
}
