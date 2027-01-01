#if os(macOS)
import SwiftUI

/// The event beside its place in the calendar, as the Mac's own calendar has it: every word is
/// changed where it stands, with a click and no button "Edit"; it is kept when the popover closes. "Delete" is at the
/// bottom. What only our events have (the letter, tickets, people, files, skip and snooze) stands in between.
extension EventDetailView {
    func macPage<Extra: View>(
        when: String, repeatTitle: String?, calendarName: String, canEdit: Bool, canDelete: Bool, url: String?, isRemoteEvent: Bool,
        extra: () -> Extra
    ) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    head(canEdit, calendarName)
                    Divider()
                    if event.cancelled {
                        Label("Организатор отменил это событие.", systemImage: "xmark.octagon").foregroundStyle(.red)
                    }
                    time(when, repeatTitle, canEdit)
                    if !event.location.isEmpty { EventLocationCard(address: event.location) }
                    if let phone = EventText.phone(in: [event.location, event.notes]) { EventPhoneCard(number: phone) }
                    skipButton
                    extra()
                    notes(canEdit)
                    link(canEdit, url)
                    optionsCard(canEdit: canEdit, isRemoteEvent: isRemoteEvent)
                    if isRemoteEvent { remoteFiles }
                    if answers { commentCard }
                }
                .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            foot(canEdit, canDelete)
        }
        .onAppear { take() }
        .onDisappear { keep(futures: false) }
    }

    // MARK: The parts

    private func head(_ canEdit: Bool, _ calendar: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule().fill(event.color).frame(width: 5)
            VStack(alignment: .leading, spacing: 2) {
                if canEdit {
                    TextField("Название", text: text(\.title), axis: .vertical).font(.title3.weight(.semibold)).modifier(InPlace()).accessibilityIdentifier("event.title")
                    TextField("Добавить место", text: text(\.location), axis: .vertical).lineLimit(1...3).modifier(InPlace())
                } else {
                    Text(event.title.isEmpty ? String(localized: "Без названия") : event.title).font(.title3.weight(.semibold)).textSelection(.enabled)
                }
            }
            .textFieldStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            if canEdit {
                Menu {
                    ForEach(model.writableSources) { source in
                        Section(source.title) {
                            ForEach(source.calendars) { c in
                                Toggle(isOn: Binding(get: { c.id == event.calendarID }, set: { _ in keep(futures: false); changeCalendar(to: c.id) })) { Text(model.menuTitle(c, in: source)) }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(event.color).frame(width: 12, height: 12)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .padding(6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(calendar)
                .accessibilityLabel(Text("Календарь"))
            } else if !calendar.isEmpty {
                Text(calendar).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func time(_ when: String, _ repeats: String?, _ canEdit: Bool) -> some View {
        if whenOpen, canEdit, words != nil {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Весь день").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    Toggle("", isOn: value(\.allDay, false).animation(Motion.smooth)).labelsHidden().toggleStyle(.checkbox)
                }
                GridRow {
                    Text("Начало").foregroundStyle(.secondary)
                    DatePicker("", selection: Binding(get: { words?.start ?? event.start }, set: { new in
                        guard var w = words else { return }
                        // The end keeps its distance from the start.
                        w.end = new.addingTimeInterval(max(w.end.timeIntervalSince(w.start), 0))
                        w.start = new
                        words = w
                    }), displayedComponents: words?.allDay == true ? .date : [.date, .hourAndMinute]).labelsHidden()
                }
                GridRow {
                    Text("Конец").foregroundStyle(.secondary)
                    DatePicker("", selection: value(\.end, event.end), in: (words?.start ?? event.start)..., displayedComponents: words?.allDay == true ? .date : [.date, .hourAndMinute]).labelsHidden()
                }
                GridRow {
                    Text("Повтор").foregroundStyle(.secondary)
                    let now = words?.repeatChoice ?? .never
                    Picker("", selection: value(\.repeatChoice, .never)) {
                        ForEach(now == .other ? RepeatChoice.choosable + [.other] : RepeatChoice.choosable) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                if let zoneName { GridRow { Text("Часовой пояс").foregroundStyle(.secondary); Text(zoneName) } }
            }
        } else {
            let lines = VStack(alignment: .leading, spacing: 3) {
                Text(when).frame(maxWidth: .infinity, alignment: .leading)
                if let repeats { Label(repeats, systemImage: "repeat").foregroundStyle(.secondary) }
                if let zoneName { Label(zoneName, systemImage: "globe").foregroundStyle(.secondary) }
            }
            if canEdit {
                Button { withAnimation(Motion.smooth) { whenOpen = true } } label: { lines.contentShape(Rectangle()) }.buttonStyle(.plain).modifier(InPlace())
                    .accessibilityIdentifier("event.when")
            } else { lines.textSelection(.enabled) }
        }
    }

    @ViewBuilder private func notes(_ canEdit: Bool) -> some View {
        let now = words?.notes ?? event.notes
        if canEdit, notesOpen || now.isEmpty {
            TextField("Добавить заметки", text: text(\.notes), axis: .vertical).lineLimit(1...14).textFieldStyle(.plain).modifier(InPlace())
        } else if !now.isEmpty {
            // Links are to be clicked; a click beside them writes.
            ExpandableNotes(text: now).modifier(InPlace(on: canEdit))
                .simultaneousGesture(TapGesture().onEnded { if canEdit, NSCursor.current != .pointingHand { notesOpen = true } })
        }
    }

    @ViewBuilder private func link(_ canEdit: Bool, _ url: String?) -> some View {
        if let link = url.flatMap(URL.init(string:)), let letter = LetterLink.messageID(in: link) {
            LetterLinkButton(messageID: letter, color: .accentColor) { done() }
        } else if canEdit || url != nil {
            HStack(spacing: 6) {
                if canEdit { TextField("Добавить ссылку", text: text(\.url)).textFieldStyle(.plain).modifier(InPlace()) } else { Text(url ?? "").lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading) }
                if let to = URL(string: words?.url ?? url ?? ""), to.scheme != nil {
                    Link(destination: to) { Image(systemName: "arrow.up.forward.square") }.help(to.absoluteString)
                }
            }
        }
    }

    private func foot(_ canEdit: Bool, _ canDelete: Bool) -> some View {
        HStack(spacing: 8) {
            if canEdit, before?.isRepeating == true, changed {
                Text("Изменить").foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Только это событие") { keep(futures: false); done() }
                Button("Это и все будущие") { keep(futures: true); done() }
            } else {
                if canDelete, !answers {
                    Button(role: .destructive) { words = before; confirmDelete = true } label: { Text("Удалить").foregroundStyle(.red) }.accessibilityIdentifier("event.delete")
                        .confirmationDialog("Удалить событие?", isPresented: $confirmDelete, titleVisibility: .visible) { deleteChoices }
                }
                Spacer()
                if canEdit {
                    Button("Ещё…") {
                        // Everything the big page has: files, a time zone.
                        guard let d = draft else { return }
                        words = before
                        editing = d
                    }
                }
                if !beside { Button("Готово") { done() }.keyboardShortcut(.defaultAction) }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    // MARK: Changing in place

    /// The event as it is now, with what was typed.
    private var draft: EventDraft? {
        guard var d = fresh else { return nil }
        apply(&d)
        return d
    }

    private var fresh: EventDraft? {
        if event.remote != nil { return EventDraft(remote: model.current(event)) }
        return (real ?? model.ekEvent(for: event)).map { EventDraft($0, occurrence: event.start) }
    }

    private func take() {
        guard words == nil else { return }
        words = fresh
        before = words
    }

    private func text(_ path: WritableKeyPath<EventDraft, String>) -> Binding<String> { value(path, "") }
    private func value<T>(_ path: WritableKeyPath<EventDraft, T>, _ none: T) -> Binding<T> {
        Binding(get: { words?[keyPath: path] ?? none }, set: { words?[keyPath: path] = $0 })
    }

    private var changed: Bool {
        guard let w = words, let b = before else { return false }
        return w.title != b.title || w.location != b.location || w.notes != b.notes || w.url != b.url || w.allDay != b.allDay || w.start != b.start || w.end != b.end
            || w.repeatChoice != b.repeatChoice
    }

    /// Only what was changed here is put on the event; the rest stays as it stands there now.
    private func apply(_ d: inout EventDraft) {
        guard let w = words, let b = before else { return }
        if w.title != b.title { d.title = w.title }
        if w.location != b.location { d.location = w.location }
        if w.notes != b.notes { d.notes = w.notes }
        if w.url != b.url { d.url = w.url }
        if w.allDay != b.allDay { d.allDay = w.allDay }
        if w.start != b.start { d.start = w.start }
        if w.end != b.end { d.end = w.end }
        if w.repeatChoice != b.repeatChoice { d.repeatChoice = w.repeatChoice }
    }

    private func keep(futures: Bool) {
        guard changed, let d = draft, d.end >= d.start else { return }
        before = words
        let model = model
        Task {
            var problem: String?
            if d.remote != nil { problem = await model.saveRemote(d, futures: futures) } else if !model.save(d, futures: futures) {
                problem = String(localized: "Календарь не принял изменения. Проверьте, что в нём можно писать.")
            }
            // The popover may be gone by now: the calendar tells of it.
            MacCalState.shared.problem = problem
        }
    }
}

/// A text that is changed where it stands: a light field appears under the pointer and stays while it is written in.
private struct InPlace: ViewModifier {
    var on = true
    @State private var over = false
    @FocusState private var writing: Bool

    func body(content: Content) -> some View {
        content
            .focused($writing)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.primary.opacity(!on ? 0 : writing ? 0.09 : over ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, -6)
            .onHover { over = $0 }
            .animation(Motion.smooth, value: over)
            .animation(Motion.smooth, value: writing)
    }
}

/// Who was asked, each with the answer.
struct MacEventPeople: View {
    let organizer: EventPerson?
    let people: [EventPerson]
    let others: [String]
    let leave: () -> Void

    var body: some View {
        if organizer != nil || !people.isEmpty {
            EditorCard {
                if let organizer { row(organizer, under: String(localized: "Организатор")) }
                ForEach(Array(people.enumerated()), id: \.offset) { i, p in
                    if i > 0 || organizer != nil { Divider().padding(.leading, 36) }
                    row(p, under: nil)
                }
                if !others.isEmpty {
                    Divider()
                    Button {
                        leave()
                        Task { try? await Task.sleep(for: .milliseconds(300)); MailStore.shared.compose(to: others) }
                    } label: { Label("Написать всем", systemImage: "envelope").frame(maxWidth: .infinity, minHeight: PageLook.row, alignment: .leading).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    private func row(_ p: EventPerson, under: String?) -> some View {
        HStack(spacing: 10) {
            AvatarCircle(address: p.email, name: p.name, diameter: 26, person: true)
            VStack(alignment: .leading, spacing: 0) {
                Text(p.title).lineLimit(1)
                if let under { Text(under).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            if under == nil { Image(systemName: p.symbol).foregroundStyle(p.tint) }
        }
        .frame(minHeight: 38)
        .help(p.email)
    }
}
#endif
