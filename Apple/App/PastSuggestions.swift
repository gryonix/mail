import EventKit
import SwiftUI

/// "Autofill from past events", as in the system Calendar: while the title is typed, a glass card under it offers
/// what was called so before. The same card serves reminders, which Apple leaves without one.
struct PastChoice: Identifiable {
    let id: String
    let title: String
    let detail: String
    let color: Color
    let pick: () -> Void
}

/// Finds old titles: what is typed has to begin a word of them, whatever the case and the accents.
enum PastTitles {
    static func plain(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One letter says little, except where a letter is a word.
    static func isEnough(_ query: String) -> Bool {
        query.count > 1 || query.unicodeScalars.contains { $0.value > 0x2E80 }
    }

    static func matches(_ title: String, _ query: String) -> Bool {
        guard let first = title.range(of: query) else { return false }
        var found: Range<String.Index>? = first
        while let r = found {
            if r.lowerBound == title.startIndex || !title[title.index(before: r.lowerBound)].isLetter && !title[title.index(before: r.lowerBound)].isNumber { return true }
            found = title.range(of: query, range: title.index(after: r.lowerBound)..<title.endIndex)
        }
        return false
    }

    /// The latest of each title, the newest first; those beginning with the text before the others.
    static func latest<T>(_ all: [T], query typed: String, limit: Int = 4, title: (T) -> String, date: (T) -> Date) -> [T] {
        let query = plain(typed)
        guard isEnough(query) else { return [] }
        var best: [String: T] = [:]
        for item in all {
            let name = plain(title(item))
            guard matches(name, query) else { continue }
            if let known = best[name], date(known) >= date(item) { continue }
            best[name] = item
        }
        return best.sorted { a, b in
            let first = a.key.hasPrefix(query), second = b.key.hasPrefix(query)
            return first != second ? first : date(a.value) > date(b.value)
        }.prefix(limit).map(\.value)
    }
}

/// Where the field stands and what was chosen last, shared by the field and the card above the page.
@MainActor @Observable
final class PastField {
    fileprivate(set) var frame: CGRect = .zero
    /// The title a choice put in: nothing is offered for it until something else is typed.
    var picked: String?
}

extension View {
    /// Marks the title field that the card stands under.
    func pastField(_ field: PastField) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { field.frame = $0 }
    }

    /// The card over the page; `choices` is empty when there is nothing to offer.
    func pastCard(_ field: PastField, title: LocalizedStringKey, query: String, choices: [PastChoice]) -> some View {
        overlay(alignment: .top) { PastCard(field: field, title: title, query: query, choices: choices) }
    }
}

private struct PastCard: View {
    let field: PastField
    let title: LocalizedStringKey
    let query: String
    let choices: [PastChoice]

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let up = !choices.isEmpty && field.frame != .zero
            let below = field.frame.maxY - origin.y + 8
            let over = below + 60 + CGFloat(choices.count) * 52 > geo.size.height && field.frame.minY - origin.y > geo.size.height / 2
            ZStack(alignment: .top) {
                if up {
                    card(choices)
                        .frame(maxWidth: 300)
                        .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
                }
            }
            // Above the field where the keyboard leaves no room under it.
            .frame(width: geo.size.width, height: over ? max(field.frame.minY - origin.y - 8, 0) : nil, alignment: over ? .bottom : .top)
            .offset(y: over ? 0 : below)
            .animation(.smooth(duration: 0.25), value: up)
            .animation(.smooth(duration: 0.25), value: choices.map(\.id))
        }
    }

    private func card(_ list: [PastChoice]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.bottom, 4)
            ForEach(list) { choice in
                Button {
                    Haptics.play(.selection)
                    choice.pick()
                } label: {
                    HStack(spacing: 6) {
                        Capsule().fill(choice.color).frame(width: 3.5)
                        VStack(alignment: .leading, spacing: 2) {
                            marked(choice.title).font(.callout.weight(.semibold)).lineLimit(1)
                            if !choice.detail.isEmpty {
                                Text(choice.detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 19).padding(.top, 16).padding(.bottom, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    /// What was typed stands out dark, the rest is grey.
    private func marked(_ title: String) -> Text {
        var text = AttributedString(title)
        text.foregroundColor = .secondary
        if let r = text.range(of: query.trimmingCharacters(in: .whitespaces), options: [.caseInsensitive, .diacriticInsensitive]) {
            text[r].foregroundColor = .primary
        }
        return Text(text)
    }
}

// MARK: - Events

extension CalendarStore {
    /// Own events of the years at hand called like this. Holidays, birthdays and reminders are no pattern for a new one.
    func pastEvents(like title: String) -> [CalEvent] {
        let all = days.values.joined().filter {
            !$0.isSpecial && !$0.isHoliday && !$0.isBirthday && !$0.isReminder && !$0.cancelled && !$0.title.isEmpty
        }
        // One of tomorrow is a pattern too, but one that was has been tried.
        return PastTitles.latest(Array(all), query: title, title: \.title) { $0.start <= .now ? $0.start : Date.distantPast.addingTimeInterval(-$0.start.timeIntervalSinceNow) }
    }

    /// The old one's name, place, length, calendar, alert and way there; the start stays where the person put it.
    func fill(_ draft: EventDraft, from old: CalEvent) -> EventDraft {
        var pattern: EventDraft
        if old.remote != nil {
            pattern = EventDraft(remote: old)
        } else if let real = ekEvent(for: old) {
            pattern = EventDraft(real, occurrence: old.start)
        } else {
            pattern = EventDraft(start: old.start, end: old.end, calendarID: old.calendarID)
            (pattern.title, pattern.location, pattern.allDay) = (old.title, old.location, old.allDay)
        }
        var new = draft
        new.title = old.title
        new.location = pattern.location
        new.allDay = pattern.allDay
        new.end = new.start.addingTimeInterval(max(pattern.end.timeIntervalSince(pattern.start), 0))
        if (writableCalendars + writableRemoteCalendars).contains(where: { $0.id == old.calendarID }) { new.calendarID = old.calendarID }
        if pattern.alert != .other { new.alert = pattern.alert }
        new.travelMinutes = pattern.travelMinutes
        return new
    }

    /// When the new one would be, with the old one's length.
    func pastDetail(_ draft: EventDraft, from old: CalEvent) -> String {
        let day = draft.start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        let length = old.end.timeIntervalSince(old.start)
        guard !old.allDay, length > 0 else { return day }
        return day + ", " + (draft.start..<draft.start.addingTimeInterval(length)).formatted(date: .omitted, time: .shortened)
    }
}

// MARK: - Reminders

extension RemindersStore {
    func pastReminders(like title: String, but id: String) -> [Reminder] {
        PastTitles.latest(items.filter { $0.id != id && !$0.title.isEmpty && $0.parentUID.isEmpty }, query: title, title: \.title) {
            $0.completedAt ?? $0.createdAt ?? $0.due ?? .distantPast
        }
    }

    /// The old one's note, tags, flag, priority and place, and its time of day when only a day was chosen.
    func fill(_ draft: Reminder, from old: Reminder, list: Bool) -> Reminder {
        var new = draft
        new.title = old.title
        if new.notes.isEmpty { new.notes = old.notes }
        if new.tags.isEmpty { new.tags = old.tags }
        if new.priority == .none { new.priority = old.priority }
        if new.place == nil { new.place = old.place }
        new.flagged = new.flagged || old.flagged
        let cal = Calendar.current
        if old.hasTime, let time = old.due, new.dueAllDay, let day = new.due {
            let parts = cal.dateComponents([.hour, .minute], from: time)
            new.due = cal.date(bySettingHour: parts.hour ?? 9, minute: parts.minute ?? 0, second: 0, of: day)
            new.dueAllDay = false
            new.alertMinutes = old.alertMinutes
        }
        if list, self.list(old.listKey) != nil { (new.accountID, new.listID) = (old.accountID, old.listID) }
        return new
    }

    /// The card's rows for a title being typed.
    func pastChoices(for draft: Reminder, field: PastField, list: Bool, put: @escaping (Reminder) -> Void) -> [PastChoice] {
        guard draft.isNew, field.picked != draft.title else { return [] }
        return pastReminders(like: draft.title, but: draft.id).map { old in
            let home = self.list(old.listKey)
            let time = old.hasTime ? old.due?.formatted(.dateTime.hour().minute()) : nil
            return PastChoice(id: old.id, title: old.title, detail: [home?.title, time].compactMap(\.self).joined(separator: ", "), color: home?.color ?? .blue) {
                field.picked = old.title
                put(self.fill(draft, from: old, list: list))
            }
        }
    }
}
