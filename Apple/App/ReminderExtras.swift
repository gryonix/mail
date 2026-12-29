import Foundation
import SwiftUI

/// What Apple's Reminders keeps about lists and reminders that neither CalDAV nor EventKit carries:
/// a list's icon and type, lists pinned on top, sections and columns, "Urgent", templates and the
/// reminders deleted in the last 30 days. Kept on this device.
@Observable @MainActor
final class ReminderExtras {
    static let shared = ReminderExtras()

    struct Section: Codable, Hashable, Identifiable, Sendable {
        var id = UUID().uuidString
        var title: String
    }

    struct TemplateItem: Codable, Hashable, Sendable {
        var title: String
        var notes = ""
        var section = ""
    }

    struct Template: Codable, Hashable, Identifiable, Sendable {
        var id = UUID().uuidString
        var title: String
        var rgb: [Double]
        var icon: String
        var sections: [String] = []
        var items: [TemplateItem] = []
    }

    /// A reminder deleted lately, to be put back from "Recently Deleted".
    struct Deleted: Codable, Hashable, Identifiable, Sendable {
        var id = UUID().uuidString
        var listKey: String
        var title: String
        var notes: String
        var due: Date?
        var dueAllDay: Bool
        var priority: Int
        var rrule: String
        var url: String
        var deletedAt: Date
    }

    enum ListKind: String, Codable, CaseIterable, Identifiable, Sendable {
        case standard, groceries
        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: String(localized: "Стандартный")
            case .groceries: String(localized: "Продукты")
            }
        }
    }

    private struct Saved: Codable {
        var icons: [String: String] = [:]
        var kinds: [String: ListKind] = [:]
        var pinned: [String] = []
        var urgent: Set<String> = []
        var flagged: Set<String> = []
        var sections: [String: [Section]] = [:]
        var placement: [String: String] = [:]
        var columns: Set<String> = []
        var collapsed: Set<String> = []
        var templates: [Template] = []
        var trash: [Deleted] = []
        /// Early alerts of reminders in Apple's lists, in minutes. Optional: files written before it have none.
        var early: [String: Int]?
        /// Lists that are not for groceries because the person said so. (`kinds` says "standard" also of lists only looked at.)
        var plain: Set<String>?
    }

    private var saved: Saved {
        didSet { write() }
    }

    private static let url: URL = {
        #if DEBUG
        // A UI test leaves nothing behind: its sections were still there for the next one.
        if UITest.server != nil { return SharedEngine.folder.appendingPathComponent("reminder-extras.json") }
        #endif
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("reminder-extras.json")
    }()

    init() {
        var s = (try? Data(contentsOf: Self.url)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        // Apple keeps deleted reminders for 30 days.
        s.trash.removeAll { $0.deletedAt < Date.now.addingTimeInterval(-30 * 86_400) }
        saved = s
    }

    private func write() {
        let data = try? JSONEncoder().encode(saved)
        let url = Self.url
        Task.detached(priority: .utility) { try? data?.write(to: url, options: .atomic) }
    }

    // MARK: To another device

    func carried() -> Data? { try? JSONEncoder().encode(saved) }

    /// What another device had, joined with what is here.
    func adopt(_ data: Data) {
        guard let mine = carried(), let both = TransferSettings.joined(mine, data) as? Data,
              let all = try? JSONDecoder().decode(Saved.self, from: both) else { return }
        saved = all
    }

    // MARK: Lists

    /// The list's glyph: an SF Symbol name, or one emoji.
    func icon(_ key: String) -> String { saved.icons[key] ?? "list.bullet" }
    func setIcon(_ key: String, _ icon: String) { saved.icons[key] = icon }
    /// As the person said; else a list that Apple's Reminders sorts, or that is called "Shopping", is one for groceries.
    func kind(_ list: ReminderList) -> ListKind {
        if saved.kinds[list.id] == .groceries { return .groceries }
        if saved.plain?.contains(list.id) == true { return .standard }
        return list.isSystem && SystemReminders.groceries.contains(list.listID) || Groceries.isNamed(list.title) ? .groceries : .standard
    }
    func setKind(_ key: String, _ kind: ListKind) {
        saved.kinds[key] = kind
        saved.plain = kind == .standard ? (saved.plain ?? []).union([key]) : saved.plain?.subtracting([key])
    }

    var pinned: [String] { saved.pinned }
    func isPinned(_ key: String) -> Bool { saved.pinned.contains(key) }
    func togglePin(_ key: String) {
        if let i = saved.pinned.firstIndex(of: key) { saved.pinned.remove(at: i) } else { saved.pinned.append(key) }
    }

    func viewsAsColumns(_ key: String) -> Bool { saved.columns.contains(key) }
    func setColumns(_ key: String, _ on: Bool) {
        if on { saved.columns.insert(key) } else { saved.columns.remove(key) }
    }

    func forget(list key: String) {
        saved.icons[key] = nil
        saved.kinds[key] = nil
        saved.plain?.remove(key)
        saved.pinned.removeAll { $0 == key }
        saved.sections[key] = nil
        saved.columns.remove(key)
    }

    // MARK: Reminders

    func isUrgent(_ id: String) -> Bool { saved.urgent.contains(id) }
    func setUrgent(_ id: String, _ on: Bool) {
        if on { saved.urgent.insert(id) } else { saved.urgent.remove(id) }
    }
    func isFlagged(_ id: String) -> Bool { saved.flagged.contains(id) }
    func setFlagged(_ id: String, _ on: Bool) {
        guard saved.flagged.contains(id) != on else { return }
        if on { saved.flagged.insert(id) } else { saved.flagged.remove(id) }
    }
    /// The early alert of a reminder in one of Apple's lists, which this app rings itself.
    func early(_ id: String) -> Int? { saved.early?[id] }
    func setEarly(_ id: String, _ minutes: Int?) {
        let minutes = minutes.flatMap { $0 > 0 ? $0 : nil }
        guard saved.early?[id] != minutes else { return }
        saved.early = (saved.early ?? [:]).merging([id: minutes ?? 0]) { _, new in new }.filter { $0.value > 0 }
    }
    /// A reminder's id changed (saved for the first time, moved): what is kept about it follows.
    func rename(_ old: String, to new: String) {
        guard old != new else { return }
        if saved.urgent.remove(old) != nil { saved.urgent.insert(new) }
        if saved.flagged.remove(old) != nil { saved.flagged.insert(new) }
        if let s = saved.placement.removeValue(forKey: old) { saved.placement[new] = s }
        if let m = early(old) { setEarly(old, nil); setEarly(new, m) }
    }

    /// One turn became a reminder of its own: what is kept about the repeating one holds for it too.
    func copy(_ id: String, to new: String) {
        guard id != new else { return }
        if saved.urgent.contains(id) { saved.urgent.insert(new) }
        if saved.flagged.contains(id) { saved.flagged.insert(new) }
        if let s = saved.placement[id] { saved.placement[new] = s }
    }

    // MARK: Sections

    func sections(_ key: String) -> [Section] { saved.sections[key] ?? [] }
    func addSection(_ key: String, title: String) -> Section {
        let s = Section(title: title)
        saved.sections[key, default: []].append(s)
        return s
    }
    func renameSection(_ key: String, _ id: String, title: String) {
        guard let i = saved.sections[key]?.firstIndex(where: { $0.id == id }) else { return }
        saved.sections[key]?[i].title = title
    }
    func deleteSection(_ key: String, _ id: String) {
        saved.sections[key]?.removeAll { $0.id == id }
        saved.placement = saved.placement.filter { $0.value != id }
    }
    func moveSections(_ key: String, from: IndexSet, to: Int) {
        saved.sections[key]?.move(fromOffsets: from, toOffset: to)
    }
    /// One place up (-1) or down (1).
    func canMove(_ key: String, _ id: String, by step: Int) -> Bool {
        guard let i = sections(key).firstIndex(where: { $0.id == id }) else { return false }
        return sections(key).indices.contains(i + step)
    }
    func moveSection(_ key: String, _ id: String, by step: Int) {
        guard canMove(key, id, by: step), let i = saved.sections[key]?.firstIndex(where: { $0.id == id }) else { return }
        saved.sections[key]?.swapAt(i, i + step)
    }
    func section(of id: String) -> String? { saved.placement[id] }
    func place(_ id: String, in section: String?) { saved.placement[id] = section }
    func isCollapsed(_ id: String) -> Bool { saved.collapsed.contains(id) }
    func toggleCollapsed(_ id: String) {
        if saved.collapsed.contains(id) { saved.collapsed.remove(id) } else { saved.collapsed.insert(id) }
    }

    // MARK: Templates

    var templates: [Template] { saved.templates }
    func addTemplate(_ t: Template) { saved.templates.append(t) }
    func deleteTemplate(_ id: String) { saved.templates.removeAll { $0.id == id } }

    // MARK: Recently deleted

    var trash: [Deleted] { saved.trash.sorted { $0.deletedAt > $1.deletedAt } }
    func remember(_ r: Reminder) {
        saved.trash.append(Deleted(listKey: r.listKey, title: r.title, notes: r.notes, due: r.due, dueAllDay: r.dueAllDay,
                                   priority: r.priority.rawValue, rrule: r.rrule, url: r.url, deletedAt: .now))
    }
    func dropFromTrash(_ ids: Set<String>) { saved.trash.removeAll { ids.contains($0.id) } }

    /// The glyphs of Apple's list editor, in its order, after the emoji button.
    static let symbols = [
        "list.bullet", "bookmark.fill", "mappin", "gift.fill", "birthday.cake.fill", "graduationcap.fill",
        "backpack.fill", "pencil.and.ruler.fill", "doc.fill", "book.fill", "wallet.bifold.fill", "creditcard.fill",
        "banknote.fill", "dumbbell.fill", "figure.run", "fork.knife", "wineglass.fill", "pills.fill",
        "stethoscope", "chair.fill", "house.fill", "building.2.fill", "building.columns.fill", "tent.fill",
        "tv.fill", "music.note", "desktopcomputer", "gamecontroller.fill", "headphones", "leaf.fill",
        "carrot.fill", "figure.stand", "figure.2", "figure.2.and.child.holdinghands", "pawprint.fill", "teddybear.fill",
        "fish.fill", "basket.fill", "cart.fill", "bag.fill", "shippingbox.fill", "soccerball",
        "baseball.fill", "basketball.fill", "football.fill", "tennis.racket", "tram.fill", "airplane",
        "sailboat.fill", "car.fill", "beach.umbrella.fill", "sun.max.fill", "moon.fill", "drop.fill",
        "snowflake", "flame.fill", "suitcase.fill", "wrench.and.screwdriver.fill", "scissors", "compass.drawing",
        "curlybraces", "lightbulb.fill", "bubble.left.fill", "exclamationmark.2", "asterisk", "square.fill",
        "circle.fill", "triangle.fill", "diamond.fill", "heart.fill", "star.fill",
    ]

    /// The twelve colours of Apple's list editor.
    static let colors: [[Double]] = [
        [0.94, 0.33, 0.28], [0.95, 0.62, 0.22], [0.97, 0.82, 0.29], [0.38, 0.80, 0.41], [0.54, 0.76, 0.98], [0.20, 0.50, 0.96],
        [0.36, 0.36, 0.86], [0.92, 0.33, 0.47], [0.78, 0.50, 0.92], [0.77, 0.66, 0.49], [0.45, 0.50, 0.56], [0.89, 0.71, 0.70],
    ]
}
