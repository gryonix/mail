import SwiftUI

/// Events a letter is about, above its text: an invitation read from the `.ics`
/// part, or a date and time found in the words. "В календарь" puts it in the
/// app's own calendar (which needs no access to anything), and the person can
/// change it there.
struct MailEventCards: View {
    let message: MessageHeader
    let letter: MessageBody?

    @Environment(MailStore.self) private var store
    @State private var found: [DetectedEvent] = []
    @State private var inCalendar: Set<String> = []
    @State private var tickets: [WalletTicket] = []
    @State private var walletLinks: [WalletLink] = []
    /// The calendar's own event for each one found, whatever it is called there.
    @State private var held: [String: CalEvent] = [:]
    @State private var opened: CalEvent?
    /// The languages a title can be written in, that of the letter first; empty when there is no choice.
    @State private var languages: [String] = []
    /// The title as the letter has it, and the language chosen for it, by event.
    @State private var written: [String: String] = [:]
    @State private var chosen: [String: String] = [:]
    @State private var translating = false
    @State private var untranslated = false
    /// Events that an earlier letter of the same conversation (or order) put in the
    /// calendar at another time: the calendar's event, to be moved to the new time.
    @State private var changed: [String: EventChange] = [:]

    @State private var failed = false
    /// Invitations from this letter as the calendar keeps them (with the person's answer).
    @State private var kept: [String: CalEvent] = [:]
    @State private var answering: String?
    @State private var problem: String?
    @AppStorage(ClosedCards.key) private var closedRaw = ""

    private var key: String { "\(message.accountId)|\(message.mailbox)|\(message.uid)" }

    /// What is known of the letter already stands from the first picture on.
    init(message: MessageHeader, letter: MessageBody?) {
        self.message = message
        self.letter = letter
        guard let letter, let s = LetterCards.known(message, letter) else { return }
        _found = State(initialValue: s.events)
        _tickets = State(initialValue: s.tickets)
        _walletLinks = State(initialValue: s.links)
        _kept = State(initialValue: s.kept)
        _languages = State(initialValue: s.languages)
        _held = State(initialValue: s.calendar.held)
        _inCalendar = State(initialValue: s.calendar.there)
        _changed = State(initialValue: s.calendar.changed)
    }

    private func closeButton(ticket: Bool) -> some View {
        Button {
            Haptics.play(.selection)
            Motion.run(Motion.smooth) { closedRaw = ClosedCards.close(message, ticket: ticket, events: found, in: closedRaw) }
        } label: {
            Image(systemName: "xmark").font(.footnote.weight(.bold))
                .frame(width: 30, height: 30).background(.quaternary, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Закрыть")
    }

    var body: some View {
        VStack(spacing: 8) {
            if ClosedCards.isClosed(message, ticket: true, in: closedRaw) {
                EmptyView()
            } else if !tickets.isEmpty {
                WalletTicketsCard(tickets: tickets) { closeButton(ticket: true) }
            } else if !walletLinks.isEmpty {
                WalletLinksCard(links: walletLinks, close: { closeButton(ticket: true) }) { got in
                    tickets = got
                    defer { keep() }
                    // The ticket says exactly what the words of the letter only hint at.
                    let events = WalletTicket.events(got)
                    if !events.isEmpty, found.allSatisfy({ $0.source == .text }) { found = Array(events.prefix(3)); Task { await checkCalendar() } }
                }
            }
            if !ClosedCards.isClosed(message, events: found, in: closedRaw) {
                // Not by the title: with a new one the card went and another came in its place.
                ForEach(found, id: \.place) { event in
                    if event.source == .invitation && event.method == "REPLY" {
                        replyCard(event)
                    } else if event.asks(CalendarStore.myAddresses) {
                        invitationCard(event)
                    } else {
                        card(event)
                    }
                }
            }
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(Motion.smooth, value: found)
        .animation(Motion.smooth, value: walletLinks)
        .animation(Motion.smooth, value: held)
        .animation(Motion.smooth, value: closedRaw)
        .calendarEventSheet(model: CalendarStore.shared, event: $opened)
        .task(id: "\(key)|\(letter?.attachments.count ?? -1)|\(letter == nil)") { await detect() }
        // The calendar may still be reading when a letter is opened at launch: look again when those days change.
        .onChange(of: found.map { CalendarStore.shared.days[Calendar.current.startOfDay(for: $0.start)]?.count ?? 0 }) { _, _ in
            Task { await checkCalendar() }
        }
        .alert("Не получилось сохранить", isPresented: $failed) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text("Календарь не принял изменения. Проверьте, что в нём можно писать.")
        }
        .alert("Название не удалось перевести.", isPresented: $untranslated) {
            Button("Понятно", role: .cancel) {}
        }
        .alert("Не получилось ответить", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    // MARK: Invitation

    /// An invitation that asks the person, as Apple Mail shows one above the letter:
    /// who invites, when, where, who else is asked, and the three answers.
    private func invitationCard(_ e: DetectedEvent) -> some View {
        let held = kept[e.id]
        let reply = held?.reply ?? .pending
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                DayTile(date: e.start)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Приглашение").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    Text(e.title.isEmpty ? String(localized: "Без названия") : e.title).font(.headline)
                    Text(when(e)).font(.callout)
                    if !e.location.isEmpty {
                        Label(e.location, systemImage: "mappin.and.ellipse").font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if let host = URL(string: e.url)?.host(), !e.url.isEmpty {
                        Label(host, systemImage: "video").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if !e.organizer.isEmpty {
                        Label { Text("Организатор: \(e.organizer)") } icon: { Image(systemName: "person.crop.circle") }
                            .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    let others = e.attendees.filter { $0.email.lowercased() != e.organizerEmail.lowercased() }
                    if others.count > 1 {
                        Label { Text("Приглашены: \(others.count)") } icon: { Image(systemName: "person.2") }
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if e.repeatFrequency != nil {
                        Label("Повторяется", systemImage: "repeat").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let held {
                        HStack(spacing: 5) {
                            Circle().fill(held.color).frame(width: 8, height: 8)
                            Text(CalendarStore.shared.sources.flatMap(\.calendars).first { $0.id == held.calendarID }?.title ?? "")
                        }
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if e.isPast {
                Label("Прошло", systemImage: "clock").font(.callout.weight(.medium)).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    answerButton(e, .accepted, "Принять", "checkmark", current: reply)
                    answerButton(e, .tentative, "Возможно", "questionmark", current: reply)
                    answerButton(e, .declined, "Отклонить", "xmark", current: reply)
                }
                if reply != .pending {
                    Text(replyText(reply)).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func replyText(_ r: CalEvent.Reply) -> String {
        switch r {
        case .accepted: String(localized: "Вы приняли приглашение.")
        case .tentative: String(localized: "Вы ответили «возможно».")
        case .declined: String(localized: "Вы отклонили приглашение.")
        default: ""
        }
    }

    /// One of the three answers: filled when it is the one given.
    private func answerButton(_ e: DetectedEvent, _ r: CalEvent.Reply, _ title: LocalizedStringKey, _ symbol: String, current: CalEvent.Reply) -> some View {
        let on = current == r
        let tint: Color = r == .declined ? .red : (r == .tentative ? .orange : .green)
        return Button {
            Task { await answer(e, r) }
        } label: {
            HStack(spacing: 4) {
                if answering == e.id + "\(r)" { ProgressView().controlSize(.small) } else { Image(systemName: symbol).font(.footnote.weight(.bold)).accessibilityHidden(true) }
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .foregroundStyle(on ? Color.white : tint)
            .background(on ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.15)), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(answering != nil)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Keeps the invitation in the calendar (when it is not there yet) and gives the answer;
    /// the organiser hears of it by mail.
    private func answer(_ e: DetectedEvent, _ r: CalEvent.Reply) async {
        Haptics.play(.selection)
        answering = e.id + "\(r)"
        defer { answering = nil }
        let me = CalendarStore.myAddresses
        var held = kept[e.id]
        if held == nil { held = await MailInvitations.keep(e, me: me, account: message.accountId, asked: true) }
        guard let held else { problem = String(localized: "Приглашение не удалось сохранить в календарь."); return }
        let outcome = await CalendarStore.shared.respond(held, r)
        // Also when kept but the letter to the organiser did not go: said here, where it was pressed.
        problem = outcome.problem
        guard outcome.saved else { return }
        kept[e.id] = await CalendarStore.shared.invitations().first { $0.remote?.uid == held.remote?.uid && $0.remote?.accountID == held.remote?.accountID } ?? held
    }

    /// Someone answered the person's own invitation.
    private func replyCard(_ e: DetectedEvent) -> some View {
        let who = e.attendees.first
        let (text, symbol, tint): (String, String, Color) = switch who?.status ?? "" {
        case "ACCEPTED": (String(localized: "\(who?.shown ?? "") принимает приглашение"), "checkmark.circle.fill", .green)
        case "TENTATIVE": (String(localized: "\(who?.shown ?? "") ответил(а) «возможно»"), "questionmark.circle.fill", .orange)
        case "DECLINED": (String(localized: "\(who?.shown ?? "") отклоняет приглашение"), "xmark.circle.fill", .red)
        default: (String(localized: "Ответ на приглашение"), "envelope.circle.fill", .secondary)
        }
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                Text(e.title.isEmpty ? String(localized: "Без названия") : e.title).font(.headline)
                Text(when(e)).font(.callout)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
    }

    // MARK: Card

    private func openButton(_ own: CalEvent) -> some View {
        Button { opened = own } label: {
            HStack(spacing: 6) {
                Label("Уже в календаре", systemImage: "checkmark.circle.fill")
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func card(_ e: DetectedEvent) -> some View {
        let added = inCalendar.contains(e.id)
        let own = added ? held[e.id] : nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: e.source == .invitation ? "calendar.badge.clock" : "calendar.badge.plus")
                    .font(.title2)
                    .foregroundStyle(e.cancelled ? Color.secondary : Color.red)
                VStack(alignment: .leading, spacing: 3) {
                    // A calendar file that asks nobody (a ticket, "save the date") is an event, not an invitation.
                    Text(e.source == .text ? String(localized: "Найдено в письме")
                         : e.source == .ticket ? String(localized: "Событие") : (e.method == "REQUEST" || e.method == "CANCEL") ? String(localized: "Приглашение") : String(localized: "Событие"))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    // One that is in the calendar already goes by the name and the hour it has there.
                    Text(own?.title ?? e.title)
                        .font(.headline)
                        .strikethrough(e.cancelled)
                        .contentTransition(.opacity)
                    Text(own.map { when($0.start, $0.end, allDay: $0.allDay) } ?? when(e))
                        .font(.callout)
                    if !e.location.isEmpty {
                        Label(e.location, systemImage: "mappin.and.ellipse")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if let host = URL(string: e.url)?.host(), !e.url.isEmpty {
                        Label(host, systemImage: "video")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if !e.organizer.isEmpty {
                        Text(e.organizer).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if e.repeatFrequency != nil {
                        Label("Повторяется", systemImage: "repeat").font(.footnote).foregroundStyle(.secondary)
                    }
                    if e.source == .text, !added {
                        Text("Определено по тексту письма. Проверьте дату и время.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if e.source != .invitation { closeButton(ticket: false) }
            }
            HStack {
                if e.cancelled {
                    Label("Отменено", systemImage: "xmark.circle").foregroundStyle(.secondary)
                    if let held = kept[e.id] {
                        Spacer()
                        Button(role: .destructive) {
                            CalendarStore.shared.deleteRemote(held, futures: false)
                            kept[e.id] = nil
                            Haptics.play(.weighty)
                        } label: { Label("Удалить из календаря", systemImage: "trash") }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    } else if let own {
                        // Called off, and still in the calendar: one press away from being taken out.
                        Spacer()
                        openButton(own).foregroundStyle(.orange)
                    }
                } else if added {
                    if let own {
                        openButton(own).foregroundStyle(.green)
                    } else {
                        Label("Уже в календаре", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                } else if let change = changed[e.id] {
                    VStack(alignment: .leading, spacing: 8) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Изменилось: \(change.summary)")
                                if change.time {
                                    Text("В календаре: \(when(change.event.start, change.event.end, allDay: change.event.allDay))")
                                }
                            }
                        } icon: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .font(.footnote).foregroundStyle(.secondary)
                        Button {
                            Task { await update(change, to: e) }
                        } label: {
                            Label("Обновить в календаре", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(.red.opacity(0.18))
                        .foregroundStyle(.red)
                    }
                } else if e.isPast {
                    Label("Прошло", systemImage: "clock").foregroundStyle(.secondary)
                } else {
                    // Always asks which calendar: the person decides where each event goes.
                    Menu {
                        CalendarChoices { id in Task { await add(e, to: id) } }
                    } label: {
                        Label("В календарь", systemImage: "calendar.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(.red.opacity(0.18))
                    .foregroundStyle(.red)
                    .fixedSize()
                    if !languages.isEmpty, e.source != .invitation { languageMenu(e) }
                }
                Spacer()
            }
            .font(.callout.weight(.medium))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // MARK: The language of the title

    /// The same for an event whatever its title is.
    private static func stable(_ e: DetectedEvent) -> String { "\(e.source)|\(e.start.timeIntervalSince1970)|\(e.evidence)" }

    /// The title is in the language of the letter; here it is written in another one before it goes to the calendar.
    private func languageMenu(_ e: DetectedEvent) -> some View {
        let now = chosen[Self.stable(e)] ?? languages[0]
        return Menu {
            Section("Язык названия") {
                ForEach(languages, id: \.self) { code in
                    Toggle(isOn: Binding(get: { now == code }, set: { _ in Task { await write(e, in: code) } })) {
                        Text(TranslateTarget.ownName(of: code))
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if translating { ProgressView().controlSize(.small) } else { Image(systemName: "globe") }
                Text(TranslateTarget.ownName(of: now)).lineLimit(1)
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .fixedSize()
        .disabled(translating)
        .accessibilityLabel("Язык названия")
        .accessibilityValue(TranslateTarget.ownName(of: now))
    }

    private func write(_ e: DetectedEvent, in code: String) async {
        let key = Self.stable(e), plain = written[key] ?? e.title
        Haptics.play(.selection)
        var title: String? = plain
        if code != languages[0] {
            translating = true
            defer { translating = false }
            title = await SystemTranslator.translate([plain], from: languages[0], to: code)?.first
            if title == nil { title = try? await LocalTranslator.translate(plain, into: TranslateTarget.englishName(of: code), code: code) }
            title = title?.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .\"“”«»„")) }
        }
        guard let title, (1...120).contains(title.count) else { untranslated = true; return }
        written[key] = plain
        chosen[key] = code
        guard let i = found.firstIndex(where: { Self.stable($0) == key }) else { return }
        found[i].title = title
        await checkCalendar()
    }

    /// The letter's language, the person's own and those beside "Translate", as far as the device can write them.
    private func findLanguages(_ text: String) async -> [String] {
        guard let own = TranslateTarget.detect(text) else { return [] }
        var out = [own]
        let wanted = [TranslateTarget.code] + TranslateTarget.favourites(UserDefaults.standard.string(forKey: TranslateTarget.favouritesKey) ?? "") + ["en"]
        for code in wanted where !out.contains(where: { TranslateTarget.same($0, code) }) {
            var can = await SystemTranslator.isReady(from: own, to: code)
            if !can { can = LocalTranslator.isAvailable && LocalTranslator.supports(code) && LocalTranslator.supports(own) }
            if can { out.append(code) }
        }
        return out.count > 1 ? out : []
    }

    private func when(_ e: DetectedEvent) -> String {
        when(e.start, e.end, allDay: e.allDay)
    }

    private func when(_ start: Date, _ end: Date, allDay: Bool) -> String { EventWhen.text(start, end, allDay: allDay) }

    // MARK: Finding

    private func detect() async {
        guard let letter else { return }
        let had = LetterCards.known(message, letter)
        let got = await LetterCards.find(message, letter, store: store)
        guard !Task.isCancelled else { return }
        take(got)
        // Seen before: only the calendar may say something else by now.
        if had != nil { await checkCalendar() }
        guard !got.finished, !found.isEmpty else { return }
        if found.allSatisfy({ $0.source == .text }) { await rename() }
        let can = await findLanguages(message.subject + "\n" + MailEvents.words(of: letter))
        guard !Task.isCancelled else { return }
        languages = can
        keep(finished: true)
    }

    private func take(_ s: LetterCards.Shown) {
        (tickets, walletLinks, found, kept, languages) = (s.tickets, s.links, s.events, s.kept, s.languages)
        (held, inCalendar, changed) = (s.calendar.held, s.calendar.there, s.calendar.changed)
    }

    /// For the next opening of this letter.
    private func keep(finished: Bool? = nil) {
        guard let letter, var s = LetterCards.known(message, letter) else { return }
        (s.tickets, s.links, s.kept, s.languages) = (tickets, walletLinks, kept, languages)
        // A title written in another language for the calendar is this opening's own.
        s.events = found.map { e in var e = e; if let plain = written[Self.stable(e)] { e.title = plain }; return e }
        s.calendar = .init(held: held, there: inCalendar, changed: changed)
        if let finished { s.finished = finished }
        LetterCards.keep(s, for: message, letter)
    }

    /// Texts found by guessing get a title thought up by the person's model, when
    /// one is ready. Invitations keep the organiser's own title.
    private func rename() async {
        guard let letter else { return }
        let body = MailEvents.words(of: letter)
        for e in found where e.source == .text && !e.delivery && !inCalendar.contains(e.id) {
            if let title = await reader(letter).title(of: e, body: body), title != e.title { apply(title, to: e.id) }
        }
    }

    private func apply(_ title: String, to id: String) {
        guard let i = found.firstIndex(where: { $0.id == id }) else { return }
        // A title already given to this conversation's event stays, so the two are seen as one.
        if let letter, MailEventLinks.find(keys: reader(letter).keys(found)) != nil { return }
        found[i].title = title
        inCalendar = inCalendar.subtracting([id])
        keep()
        Task { await checkCalendar() }
    }

    // MARK: The calendar

    private func reader(_ letter: MessageBody) -> LetterReader { LetterReader(message: message, letter: letter, store: store) }

    /// Which of them the calendar already has, and whether an earlier letter put one there at another time.
    private func checkCalendar() async {
        guard let letter else { return }
        let now = await reader(letter).compare(found)
        held = now.held
        inCalendar = now.there
        changed = now.changed
        keep()
    }

    private func update(_ change: EventChange, to e: DetectedEvent) async {
        guard let letter else { return }
        Haptics.play(.selection)
        guard await reader(letter).update(change, to: e, among: found) else { failed = true; return }
        changed[e.id] = nil
        inCalendar.insert(e.id)
    }

    private func add(_ e: DetectedEvent, to calendarID: String) async {
        guard let letter else { return }
        Haptics.play(.selection)
        guard await reader(letter).add(e, to: calendarID, among: found, tickets: tickets) else { failed = true; return }
        inCalendar.insert(e.id)
        // Found there again, so that a press opens it.
        await checkCalendar()
        inCalendar.insert(e.id)
    }
}

/// Events put in the calendar from letters, by what ties letters about one thing
/// together, so a later letter of the same conversation or order finds the event
/// and can move it. Kept on the device only, the newest few hundred.
enum MailEventLinks {
    struct Link: Codable, Equatable {
        var title: String
        var start: Date
        var end: Date
        var keys: [String]
        /// What was written to the event, to tell what a newer letter changes.
        var location: String?
        var url: String?
        var notes: String?
        /// When the letter was sent that said so: only a later one can say something new.
        var letter: Int64?
    }

    private static let key = "mailEventLinks"

    private static var all: [Link] {
        get { (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([Link].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(Array(newValue.suffix(300))), forKey: key) }
    }

    /// The newest event any of these keys points to.
    static func find(keys: [String]) -> Link? {
        let wanted = Set(keys)
        guard !wanted.isEmpty else { return nil }
        return all.last { !wanted.isDisjoint(with: $0.keys) }
    }

    static func remember(keys: [String], title: String, start: Date, end: Date, location: String, url: String, notes: String, letter: Int64) {
        guard !keys.isEmpty else { return }
        var list = all
        let wanted = Set(keys)
        // One event per conversation: an older entry that shares a key is merged into this one.
        var merged = Set(keys)
        list.removeAll { link in
            guard !wanted.isDisjoint(with: link.keys) else { return false }
            merged.formUnion(link.keys)
            return true
        }
        list.append(Link(title: title, start: start, end: end, keys: Array(merged).sorted(), location: location, url: url, notes: notes, letter: letter))
        all = list
    }

    /// Order numbers as shops write them: "Order # 306-2704238-5981933", "Bestellnr. 12345678".
    static func orderNumbers(in text: String) -> [String] {
        var out: [String] = []
        let patterns = [
            #"\b\d{3}-\d{7}-\d{7}\b"#,
            #"(?:order|bestell(?:ung|nummer|nr)|auftrag|заказ|commande|ordine|pedido)\s*(?:#|nr\.?|no\.?|number|nummer|№)?\s*:?\s*([A-Z0-9][A-Z0-9-]{5,})"#,
        ]
        for (i, p) in patterns.enumerated() {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { continue }
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let r = i == 0 ? m.range : m.range(at: 1)
                if let range = Range(r, in: text) {
                    let v = String(text[range]).uppercased()
                    // A number, not a word that follows "order" ("Ordered", "ORDERS").
                    if v.contains(where: \.isNumber), !out.contains(v) { out.append(v) }
                }
            }
        }
        return out
    }
}
