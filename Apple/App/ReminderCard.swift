import SwiftUI
import UserNotifications

/// A reminder opened from the calendar, as Apple's Calendar shows it: its round box and title, the
/// day and time, its list, the hour it lies in, when it was done, "Show in Reminders" and "Delete
/// Reminder"; "Edit" opens its details.
struct ReminderCard: View {
    let reminderID: String
    let done: () -> Void
    /// In a popover beside it (Mac): small, and a click elsewhere closes it.
    var beside = false

    @State private var model = RemindersStore.shared
    @State private var editing = false
    @State private var confirmDelete = false
    @State private var snoozing: SnoozeTarget?
    @Environment(\.colorScheme) private var scheme

    private var reminder: Reminder? { model.reminder(id: reminderID) }

    var body: some View {
        if let r = reminder {
            if beside {
                #if os(macOS)
                besideCard(r)
                #endif
            } else if editing {
                ReminderEditorView(draft: r, done: done)
            } else {
                NavigationStack { card(r) }
            }
        } else {
            Color.clear.onAppear(perform: done)
        }
    }

    #if os(macOS)
    private func besideCard(_ r: Reminder) -> some View {
        let list = model.list(r.listKey), writable = list?.writable ?? true
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Button { withAnimation(Motion.smooth) { model.toggle(r) } } label: {
                        Image(systemName: r.completed ? "circle.inset.filled" : "circle").font(.title2).foregroundStyle(list?.color ?? .blue).contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.plain)
                    .disabled(!writable)
                    .accessibilityLabel(r.completed ? "Не выполнено" : "Выполнено")
                    Text(r.title.isEmpty ? String(localized: "Новое напоминание") : r.title).font(.title3.weight(.semibold))
                        .foregroundStyle(r.completed ? .secondary : .primary).frame(maxWidth: .infinity, alignment: .leading)
                    if let list { Text(list.title).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                }
                Divider()
                if let due = r.due {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(due, format: r.dueAllDay ? .dateTime.weekday(.wide).day().month(.wide).year() : .dateTime.weekday(.wide).day().month(.wide).year().hour().minute())
                        if !r.repeatText.isEmpty { Label(r.repeatText, systemImage: "repeat").foregroundStyle(.secondary) }
                    }
                }
                if !r.notes.isEmpty { ExpandableNotes(text: r.notes) }
                if let letter = r.letterID { LetterLinkButton(messageID: letter, color: .accentColor, leave: done) }
                HStack(spacing: 8) {
                    if !r.completed, writable { Button { snoozing = SnoozeTarget(r) } label: { Label("Отложить", systemImage: "timer") } }
                    Button("Показать в Напоминаниях") { model.pendingOpen = r.id; done() }
                }
            }
            .padding(16)
            Divider()
            HStack(spacing: 8) {
                if writable {
                    Button(role: .destructive) { confirmDelete = true } label: { Text("Удалить").foregroundStyle(.red) }
                    Spacer()
                    Button("Изменить") { done(); MacCalState.shared.editing = r }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .snoozeWheel($snoozing)
        .confirmationDialog("Удалить напоминание?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить напоминание", role: .destructive) { model.delete(r); done() }
        }
    }
    #endif

    private func card(_ r: Reminder) -> some View {
        let list = model.list(r.listKey)
        let color = list?.color ?? .blue
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    Button { model.toggle(r) } label: {
                        Image(systemName: r.completed ? "circle.inset.filled" : "circle")
                            .font(.system(size: 30, weight: .regular))
                            .foregroundStyle(color)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(r.completed ? "Не выполнено" : "Выполнено")
                    Text(r.title.isEmpty ? String(localized: "Новое напоминание") : r.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(r.completed ? .secondary : .primary)
                }
                .padding(.horizontal, 16)

                if let due = r.due {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(due, format: .dateTime.weekday(.wide).day().month(.abbreviated).year())
                        if !r.dueAllDay { Text(due, format: .dateTime.hour().minute()) }
                        if !r.repeatText.isEmpty { Label(r.repeatText, systemImage: "repeat").labelStyle(.titleAndIcon) }
                    }
                    .font(.body).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                }

                if let list {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Список").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        Text(list.title).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                }

                if !r.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Заметки").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        Text(r.notes).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                }

                if let letter = r.letterID {
                    LetterLinkButton(messageID: letter, color: .blue, leave: done).padding(.horizontal, 16)
                }

                if let due = r.due, !r.dueAllDay { hourStrip(r, due: due, color: color) }

                if r.completed, let at = r.completedAt {
                    Text("Выполнено: \(at.formatted(.dateTime.weekday(.wide).day().month(.wide).year())) в \(at.formatted(.dateTime.hour().minute()))")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.vertical, 14)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }

                if !r.completed, list?.writable ?? true {
                    Button { snoozing = SnoozeTarget(r) } label: {
                        Label("Отложить", systemImage: "timer").frame(maxWidth: .infinity).padding(.vertical, 14).contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
                }

                Button {
                    model.pendingOpen = r.id
                    done()
                } label: {
                    Text("Показать в Напоминаниях").frame(maxWidth: .infinity).padding(.vertical, 14)
                }
                .buttonStyle(.plain)
                .background(Color.secondary.opacity(0.14), in: Capsule())

                Button(role: .destructive) { confirmDelete = true } label: {
                    Text("Удалить напоминание").foregroundStyle(.red).frame(maxWidth: .infinity).padding(.vertical, 14)
                }
                .buttonStyle(.plain)
                .background(Color.secondary.opacity(0.14), in: Capsule())
                .confirmationDialog("Удалить напоминание?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Удалить напоминание", role: .destructive) { model.delete(r); done() }
                }
                .padding(.top, 14)
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 30)
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                CloseButton { done() }.accessibilityLabel("Закрыть")
            }
            if list?.writable ?? true {
                // A sheet on the Mac shows only its cancelling and confirming buttons.
                #if os(macOS)
                ToolbarItem(placement: .confirmationAction) { Button("Изменить") { editing = true } }
                #else
                ToolbarItem(placement: .primaryAction) { Button("Изменить") { editing = true } }
                #endif
            }
        }
        .snoozeWheel($snoozing)
    }

    /// The hour before and after the reminder, with the reminder laid on it, as the card in Apple's Calendar.
    private func hourStrip(_ r: Reminder, due: Date, color: Color) -> some View {
        let cal = Calendar.current
        let hourStart = cal.dateInterval(of: .hour, for: due)?.start ?? due
        let hours = (-1...1).compactMap { cal.date(byAdding: .hour, value: $0, to: hourStart) }
        let rowH: CGFloat = 62
        let offset = CGFloat(due.timeIntervalSince(hours[0]) / 3600) * rowH
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ForEach(hours, id: \.self) { h in
                    HStack(alignment: .top, spacing: 10) {
                        Text(h, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
                        Rectangle().fill(Color.secondary.opacity(0.3)).frame(height: 0.5).padding(.top, 7)
                    }
                    .frame(height: rowH, alignment: .top)
                }
            }
            HStack(spacing: 6) {
                Image(systemName: r.completed ? "circle.inset.filled" : "circle").foregroundStyle(color)
                Text(r.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(scheme == .dark ? Color(white: 0.36) : Color(white: 0.86), in: RoundedRectangle(cornerRadius: 6))
            .padding(.leading, 66).padding(.trailing, 10)
            .offset(y: offset + 7)
        }
        .padding(.vertical, 12)
        .frame(height: rowH * 2.2, alignment: .top)
        .clipped()
        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 26))
    }
}

// MARK: - Snooze

/// What is put off: a reminder (its due time moves), or the alert of one occurrence of an event (the
/// event stays where it is, it only rings again).
struct SnoozeTarget: Identifiable {
    var title: String
    var reminderID: String?
    /// "<event id>|<start>"
    var eventKey: String?
    var id: String { reminderID ?? eventKey ?? title }

    init(_ r: Reminder) { title = r.title; reminderID = r.id }
    init(_ e: CalEvent) { title = e.title; eventKey = EventSkips.key(e) }
}

@MainActor @Observable
final class SnoozeDesk {
    static let shared = SnoozeDesk()
    /// The wheel is asked for from outside the pages: the island or a notification.
    var open: SnoozeTarget?

    func target(reminder id: String) async -> SnoozeTarget? {
        let store = RemindersStore.shared
        await ReminderNotifier.wake()
        if store.reminder(id: id) == nil { await store.reload(network: false) }
        return store.reminder(id: id).map(SnoozeTarget.init)
    }

    /// An event by its key, or by the name of its alert's island.
    func target(event id: String) async -> SnoozeTarget? {
        await calendarReady()
        return CalendarStore.shared.event(islandID: id).map(SnoozeTarget.init)
    }

    private func calendarReady() async {
        await ReminderNotifier.wake()
        guard CalendarStore.shared.loadedYears == nil else { return }
        Task { await CalendarStore.shared.start() }
        for _ in 0..<40 where CalendarStore.shared.loadedYears == nil { try? await Task.sleep(for: .milliseconds(250)) }
    }

    func snooze(_ t: SnoozeTarget, minutes: Int) async {
        // On the full minute, as every reminder is.
        let at = Date(timeIntervalSince1970: ((Date.now.timeIntervalSince1970 + Double(minutes) * 60) / 60).rounded() * 60)
        if let id = t.reminderID {
            await RemindersStore.shared.snooze(id: id, until: at)
        } else if let key = t.eventKey {
            EventSnoozes.set(key, at: at)
            #if os(iOS)
            await LiveEvents.endAlerts(of: key)
            #endif
            CalendarStore.shared.refreshAlerts()
        }
        #if os(iOS)
        // Told now, not a second later: the app may be put to sleep right after.
        await LiveEvents.syncNow()
        #endif
        DebugLog.write("snoozed \(t.reminderID != nil ? "reminder" : "event") by \(minutes) min to \(at)")
    }

    #if os(iOS)
    func target(_ islandID: String) async -> SnoozeTarget? {
        guard let digest = ReminderIsland.digest(in: islandID) else { return await target(event: islandID) }
        await ReminderNotifier.wake()
        let store = RemindersStore.shared
        if !store.loaded { await store.reload(network: false) }
        if let r = store.items.first(where: { ShortIsland.digest($0.id) == digest }) { return SnoozeTarget(r) }
        // Made on another device a moment ago: the relay knew it, this one not yet.
        await store.reload()
        return store.items.first { ShortIsland.digest($0.id) == digest }.map(SnoozeTarget.init)
    }

    /// Buttons pressed while the app's code was not there to answer: done now, counted from the press.
    func takePresses() {
        for p in IslandPresses.take() {
            let left = p.minutes.map { max(1, Int((p.at.addingTimeInterval(Double($0) * 60).timeIntervalSinceNow / 60).rounded(.up))) }
            DebugLog.write("island button, kept from \(p.at): \(left.map { "snooze \($0)" } ?? "done")")
            Task { await fromIsland(p.id, title: p.title, minutes: left) }
        }
    }

    /// A button on the island: done (no minutes), or put off; for all it stands for.
    func fromIsland(_ id: String, title: String, minutes: Int?) async {
        for one in LiveEvents.groups[id] ?? [id] { await answer(one, title: title, minutes: minutes) }
    }

    private func answer(_ id: String, title: String, minutes: Int?) async {
        LateNotice.drop(id)
        guard let t = await target(id) else {
            DebugLog.write("island button: nothing found for it")
            AnsweredRings.add(island: id)
            // Not lost: it rings again even so. (Not under the name of the events' alerts: those are planned anew
            // all the time, and it went with them.)
            if let minutes {
                let c = UNMutableNotificationContent()
                c.title = title
                c.sound = .default
                c.userInfo = [ReminderNotifier.againFor: id]
                try? await UNUserNotificationCenter.current().add(UNNotificationRequest(
                    identifier: ReminderNotifier.againPrefix + ShortIsland.digest(id),
                    content: NoticeIcon.dress(c, ReminderIsland.digest(in: id) != nil ? .reminder : .event, id: id, rgb: nil),
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: Double(minutes) * 60, repeats: false)))
            }
            return
        }
        if let minutes { await snooze(t, minutes: minutes) }
        else if let r = t.reminderID {
            await ReminderNotifier.handle(action: ReminderNotifier.completeAction, reminderID: r)
            await LiveEvents.syncNow()
        }
    }
    #endif
}

/// How long to wait, on the wheel of Apple's timer: hours and minutes.
private struct SnoozeWheel: View {
    let target: SnoozeTarget
    let done: () -> Void
    @State private var hours = 0
    @State private var minutes = 15

    private var total: Int { hours * 60 + minutes }

    var body: some View {
        VStack(spacing: 14) {
            Text(target.title).font(.headline).lineLimit(2).multilineTextAlignment(.center).padding(.top, 24)
            HStack(spacing: 0) {
                wheel($hours, 0..<24, unit: .hours)
                wheel($minutes, 0..<60, unit: .minutes)
            }
            TimelineView(.everyMinute) { t in
                Label { Text(t.date.addingTimeInterval(Double(total) * 60), format: .dateTime.weekday(.abbreviated).hour().minute()) }
                    icon: { Image(systemName: "bell") }
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button { done() } label: { Text("Отмена").frame(maxWidth: .infinity).padding(.vertical, 6) }
                    .buttonStyle(.bordered)
                Button {
                    let t = target, m = total
                    Haptics.play(.success)
                    Task { await SnoozeDesk.shared.snooze(t, minutes: m) }
                    done()
                } label: { Text("Отложить").fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 6) }
                    .buttonStyle(.borderedProminent)
                    .disabled(total == 0)
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 16)
        .presentationDetents([.height(380)])
        #if os(macOS)
        .frame(width: 320)
        #endif
    }

    private func wheel(_ value: Binding<Int>, _ range: Range<Int>, unit: Duration.UnitsFormatStyle.Unit) -> some View {
        Picker("", selection: value) {
            ForEach(range, id: \.self) { n in
                Text(Duration.seconds(unit == .hours ? n * 3600 : n * 60)
                    .formatted(.units(allowed: [unit], width: .abbreviated, zeroValueUnits: .show(length: 1)))).tag(n)
            }
        }
        .labelsHidden()
        #if os(iOS)
        .pickerStyle(.wheel)
        #endif
        .frame(maxWidth: .infinity)
    }
}

extension View {
    func snoozeWheel(_ target: Binding<SnoozeTarget?>) -> some View {
        sheet(item: target) { t in SnoozeWheel(target: t) { target.wrappedValue = nil } }
    }
}
