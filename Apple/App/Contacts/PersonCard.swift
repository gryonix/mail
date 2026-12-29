import Contacts
import SwiftUI

/// The card of a person, as Apple's: the picture large on its own colours, four round buttons, and everything known
/// about the person in translucent groups. Under them what the other sections have about the person.
struct PersonCard: View {
    let id: String
    let close: () -> Void
    /// Another card over this one, so that the way back leads here.
    var other: (String) -> Void = { PeopleStore.shared.pendingOpen = $0 }
    @State private var store = PeopleStore.shared
    @State private var card: CNContact?
    @State private var gone = false
    @State private var photo: NoteImage?
    @State private var form: PersonForm?
    @State private var sharing: PersonShare?
    @State private var listing = false
    @State private var uses = PersonEverywhere()
    @State private var event: CalEvent?
    @Environment(\.openURL) private var openURL
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #else
    private let sectionShown = true
    #endif

    private var person: PersonItem? { store.person(id) }

    var body: some View {
        ScrollView {
            if let person {
                VStack(spacing: 6) {
                    head(person)
                    if let card { fields(card) }
                    everywhere(person)
                    actions(person)
                }
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16).padding(.bottom, 32)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background { PersonBackdrop(photo: photo).ignoresSafeArea() }
        .environment(\.colorScheme, .dark)
        .environment(\.personHasPhoto, photo != nil)
        .navigationTitle("")
        .inlineNavigationTitle()
        #if os(iOS)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .background(LightClock())
        #endif
        .toolbar {
            if sectionShown {
                ToolbarItem(placement: .primaryAction) {
                    Button("Править") { if let card { form = PersonForm(card: card, person: id) } }.disabled(card == nil || !ContactsMail.shared.canChange(id)).accessibilityIdentifier("contact.edit")
                }
            }
        }
        .task(id: store.revision) { await read() }
        .task(id: person?.words) { if let person { await uses.look(for: person) } }
        .modifier(EditInPlace(form: $form, deleted: close))
        .sheet(item: $sharing) { PeopleExport(people: $0.ids, name: $0.name) }
        .sheet(isPresented: $listing) { PeopleListChoice(people: [id]) }
        .calendarEventSheet(model: CalendarStore.shared, event: $event)
    }

    private func read() async {
        let found = await store.full(id)
        guard !Task.isCancelled else { return }
        guard let found else {
            // Deleted here or in Apple's app while it was open.
            if store.loaded && store.person(id) == nil && !gone { gone = true; close() }
            return
        }
        let image = found.imageData.flatMap(NoteImage.init(data:))
        withAnimation(card == nil ? nil : Motion.smooth) { card = found; photo = image }
    }

    // MARK: The top

    private func head(_ p: PersonItem) -> some View {
        VStack(spacing: 14) {
            Group {
                if let photo {
                    Image(photo).resizable().scaledToFill().frame(width: 242, height: 242).clipShape(.circle)
                } else {
                    ZStack {
                        if p.initials.isEmpty { Image(systemName: "person.fill").font(.system(size: 132)) } else {
                            Text(p.initials).font(.system(size: 112, weight: .medium, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1).padding(.horizontal, 20)
                        }
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 242, height: 242)
                    .background { PersonLens() }
                }
            }
            .accessibilityHidden(true)
            VStack(spacing: 3) {
                Text(p.title).font(.system(size: 25, weight: .bold)).multilineTextAlignment(.center)
                if let card {
                    let work = [card.jobTitle, card.departmentName, p.detail].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !p.nick.isEmpty && p.nick != p.title { Text("«\(p.nick)»").foregroundStyle(.white.opacity(0.8)) }
                    if !work.isEmpty { Text(work).font(.subheadline).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center) }
                }
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.25), radius: 6, y: 1)
            .textSelection(.enabled)
            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 8) {
                    round("Сообщение", "message.fill", p.phones + p.emails) { PersonDo.message([$0]) }
                    round("Позвонить", "phone.fill", p.phones) { PersonDo.call($0) }
                    round("Видео", "video.fill", p.phones + p.emails) { PersonDo.video($0) }
                    round("\(PersonWords.mail)", "envelope.fill", MailStore.shared.accounts.isEmpty ? [] : p.emails) { MailStore.shared.compose(to: [$0]) }
                }
            }
            .padding(.top, -1)
        }
        .padding(.top, 32).padding(.bottom, 15)
    }

    /// One number or address is used at once; of several one is chosen in a menu that grows out of the button.
    private func round(_ title: LocalizedStringKey, _ symbol: String, _ values: [PersonItem.Value], _ run: @escaping (String) -> Void) -> some View {
        let picture = Image(systemName: symbol).font(.title2).foregroundStyle(.white.opacity(values.isEmpty ? 0.35 : 1)).frame(width: 62, height: 62).contentShape(.circle)
        return Group {
            if values.count > 1 {
                Menu {
                    ForEach(PersonLabels.byUse(values), id: \.self) { v in
                        Button { run(v.text) } label: {
                            if v.label.isEmpty { Text(v.text) } else { Text(v.label); Text(v.text) }
                        }
                    }
                } label: { picture }
                .menuOrder(.fixed)
                .menuIndicator(.hidden)
            } else {
                Button { Haptics.play(.tap); if let v = values.first { run(v.text) } } label: { picture }
            }
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(!values.isEmpty), in: .circle)
        .disabled(values.isEmpty)
        .accessibilityLabel(Text(title))
    }

    // MARK: What is known

    @ViewBuilder private func fields(_ c: CNContact) -> some View {
        if !c.phoneNumbers.isEmpty {
            PersonGroup {
                ForEach(c.phoneNumbers, id: \.identifier) { v in
                    let number = v.value.stringValue
                    line(PersonLabels.name(v.label), number, "phone.fill") { PersonDo.call(number) } menu: {
                        Button { PersonDo.call(number) } label: { Label("Позвонить", systemImage: "phone") }
                        Button { PersonDo.message([number]) } label: { Label("Сообщение", systemImage: "message") }
                        Button { PersonDo.video(number) } label: { Label("Видео", systemImage: "video") }
                    }
                }
            }
        }
        if !c.emailAddresses.isEmpty {
            PersonGroup {
                ForEach(c.emailAddresses, id: \.identifier) { v in
                    let address = v.value as String
                    line(PersonLabels.name(v.label), address, "envelope.fill") { MailStore.shared.compose(to: [address]) } menu: {
                        Button { MailStore.shared.compose(to: [address]) } label: { Label("Написать письмо", systemImage: "envelope") }
                        VIPButton(address: address)
                    }
                }
            }
        }
        if !c.urlAddresses.isEmpty {
            PersonGroup {
                ForEach(c.urlAddresses, id: \.identifier) { v in
                    let text = v.value as String
                    line(PersonLabels.name(v.label), text, "safari.fill") { if let url = URL(string: text.contains(":") ? text : "https://" + text) { openURL(url) } } menu: { EmptyView() }
                }
            }
        }
        if !c.postalAddresses.isEmpty {
            PersonGroup {
                ForEach(c.postalAddresses, id: \.identifier) { v in
                    let text = CNPostalAddressFormatter.string(from: v.value, style: .mailingAddress)
                    line(PersonLabels.name(v.label), text, "mappin.and.ellipse") { map(text) } menu: { EmptyView() }
                }
            }
        }
        if c.birthday != nil || !c.dates.isEmpty {
            PersonGroup {
                if let b = c.birthday { line(String(localized: "день рождения"), PersonDates.text(b), "calendar") { show(b) } menu: { EmptyView() } }
                ForEach(c.dates, id: \.identifier) { v in
                    let d = v.value as DateComponents
                    line(PersonLabels.name(v.label), PersonDates.text(d), "calendar") { show(d) } menu: { EmptyView() }
                }
            }
        }
        if !c.contactRelations.isEmpty {
            PersonGroup {
                ForEach(c.contactRelations, id: \.identifier) { v in
                    let known = store.people.first { $0.title.folded == v.value.name.folded }
                    line(PersonLabels.name(v.label), v.value.name, known == nil ? nil : "person.crop.circle") { if let known { other(known.id) } } menu: { EmptyView() }
                }
            }
        }
        if !c.socialProfiles.isEmpty || !c.instantMessageAddresses.isEmpty {
            PersonGroup {
                ForEach(c.socialProfiles, id: \.identifier) { v in
                    let p = v.value
                    line(CNSocialProfile.localizedString(forService: p.service), p.username.isEmpty ? p.urlString : p.username, "link") { if let url = URL(string: p.urlString) { openURL(url) } } menu: { EmptyView() }
                }
                ForEach(c.instantMessageAddresses, id: \.identifier) { v in
                    line(CNInstantMessageAddress.localizedString(forService: v.value.service), v.value.username, nil) {} menu: { EmptyView() }
                }
            }
        }
    }

    private func line(_ label: String, _ text: String, _ symbol: String?, run: @escaping () -> Void, @ViewBuilder menu: () -> some View) -> some View {
        Button { Haptics.play(.tap); run() } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    if !label.isEmpty { Text(label).font(.subheadline).foregroundStyle(.white) }
                    Text(text).foregroundStyle(.white).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                if let symbol { Image(systemName: symbol).font(.callout).foregroundStyle(.white) }
            }
            .padding(.horizontal, 16).padding(.vertical, 12).frame(minHeight: 68)
            .contentShape(Rectangle())
        }
        .buttonStyle(PersonPress())
        .contextMenu {
            Button { Pasteboard.copy(text); Haptics.play(.success) } label: { Label("Скопировать", systemImage: "doc.on.doc") }
            menu()
        }
    }

    private func map(_ address: String) {
        var parts = URLComponents(string: "https://maps.apple.com/")
        parts?.queryItems = [URLQueryItem(name: "q", value: address.replacingOccurrences(of: "\n", with: ", "))]
        if let url = parts?.url { openURL(url) }
    }

    /// The day in the calendar, the next time it comes.
    private func show(_ d: DateComponents) {
        guard let day = PersonDates.next(d) else { return }
        CalendarStore.shared.requestedDay = day
        Task { await CalendarStore.shared.ensure(around: Calendar.current.component(.year, from: day)) }
        MailStore.shared.requestedTab = "calendar"
    }

    // MARK: The other sections

    @ViewBuilder private func everywhere(_ p: PersonItem) -> some View {
        if !uses.letters.isEmpty {
            PersonGroup("\(PersonWords.letters)") {
                ForEach(uses.letters.prefix(3), id: \.key) { m in
                    found(m.subject.isEmpty ? String(localized: "Без темы") : m.subject, Date(timeIntervalSince1970: TimeInterval(m.dateUnix)).formatted(date: .abbreviated, time: .shortened), "envelope") { MailStore.shared.open(m) }
                }
            }
        }
        if !uses.events.isEmpty {
            PersonGroup("События") {
                ForEach(uses.events.prefix(3)) { e in
                    found(e.title, e.start.formatted(date: .abbreviated, time: e.allDay ? .omitted : .shortened), "calendar") { event = e }
                }
            }
        }
        if !uses.reminders.isEmpty {
            PersonGroup("Напоминания") {
                ForEach(uses.reminders.prefix(3)) { r in
                    found(r.title, r.due?.formatted(date: .abbreviated, time: r.dueAllDay ? .omitted : .shortened) ?? "", "checklist") {
                        RemindersStore.shared.pendingOpen = r.id
                        MailStore.shared.requestedTab = "reminders"
                    }
                }
            }
        }
        if !uses.notes.isEmpty {
            PersonGroup("Заметки") {
                ForEach(uses.notes.prefix(3)) { n in
                    found(n.title, n.modified.formatted(date: .abbreviated, time: .omitted), "note.text") {
                        NotesStore.shared.pendingOpen = n.id
                        MailStore.shared.requestedTab = "notes"
                    }
                }
            }
        }
    }

    private func found(_ title: String, _ detail: String, _ symbol: String, run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.tap); run() } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 24).foregroundStyle(.white.opacity(0.85))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.white).lineLimit(1)
                    if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.white.opacity(0.75)) }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(PersonPress())
    }

    // MARK: Actions

    @ViewBuilder private func actions(_ p: PersonItem) -> some View {
        PersonGroup {
            act("Поделиться контактом") { sharing = PersonShare(ids: [id], name: p.title) }
            act("Создать напоминание") { MailStore.shared.remindingOf = LetterReminder(draft: Reminder(about: p)) }
            if store.myID != id { act("Сделать моей карточкой") { Haptics.play(.success); withAnimation(Motion.smooth) { store.myID = id } } }
        }
        if store.accounts.contains(where: { !$0.groups.isEmpty }), !MailPeople.owns(id) {
            PersonGroup("В списках") {
                ForEach(store.groups(of: id)) { g in Text(g.name).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading) }
                act("Добавить в список") { listing = true }
            }
        }
    }

    private func act(_ title: LocalizedStringKey, _ run: @escaping () -> Void) -> some View {
        Button { run() } label: {
            Text(title).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(PersonPress())
    }
}

private extension EnvironmentValues {
    @Entry var personHasPhoto = false
}

/// A translucent group of the card, thin lines between its rows.
private struct PersonGroup<Content: View>: View {
    let title: LocalizedStringKey?
    @ViewBuilder let content: Content
    @Environment(\.personHasPhoto) private var photo

    init(_ title: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title { Text(title).font(.subheadline).foregroundStyle(.white.opacity(0.75)).padding(.horizontal, 16).padding(.top, 11).padding(.bottom, 2) }
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    row
                    if row.id != rows.last?.id { Rectangle().fill(.white.opacity(0.16)).frame(height: 0.5).padding(.horizontal, 16) }
                }
            }
        }
        .background(photo ? Color.white.opacity(0.16) : Color(red: 0.5, green: 0.52, blue: 1).opacity(0.3))
        .clipShape(.rect(cornerRadius: 26, style: .continuous))
    }
}

extension EnvironmentValues {
    /// Set where a page lies over another and fades away instead of sliding down.
    @Entry var fadeAway: (() -> Void)?
}

/// On an iPhone the card turns into its own form, one fading into the other, as in Apple's app; where there is room it is a sheet.
private struct EditInPlace: ViewModifier {
    @Binding var form: PersonForm?
    let deleted: () -> Void
    @State private var shown = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if width == .compact {
            content.fullScreenCover(item: Binding(get: { form }, set: { _ in })) { f in
                editor(f).environment(\.fadeAway, away).opacity(shown ? 1 : 0).presentationBackground(.clear)
                    .onAppear { withAnimation(.easeInOut(duration: 0.28)) { shown = true } }
            }
            .transaction(value: form?.id) { $0.disablesAnimations = true }
        } else { sheet(content) }
        #else
        sheet(content)
        #endif
    }

    private func sheet(_ content: Content) -> some View { content.sheet(item: $form, content: editor) }

    private func editor(_ f: PersonForm) -> some View { PersonEditor(form: f, deleted: deleted) { _ in PeopleStore.shared.again() } }

    private func away() {
        withAnimation(.easeInOut(duration: 0.25)) { shown = false } completion: {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { form = nil }
        }
    }
}

/// A row of the card grows lighter under the finger.
private struct PersonPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(.white.opacity(configuration.isPressed ? 0.14 : 0)).animation(.easeOut(duration: 0.2), value: configuration.isPressed)
    }
}

/// The round pane behind the initials, as on Apple's card: hardly any colour, light at its sides, a shadow above and below.
private struct PersonLens: View {
    var body: some View {
        let edge = AngularGradient(stops: [
            .init(color: .white.opacity(0.85), location: 0), .init(color: .black.opacity(0.22), location: 0.2), .init(color: .black.opacity(0.22), location: 0.3),
            .init(color: .white.opacity(0.85), location: 0.5), .init(color: .black.opacity(0.22), location: 0.7), .init(color: .black.opacity(0.22), location: 0.8),
            .init(color: .white.opacity(0.85), location: 1),
        ], center: .center)
        Circle().fill(.white.opacity(0.03))
            .overlay { Circle().strokeBorder(edge, lineWidth: 5).blur(radius: 4) }
            .overlay { Circle().strokeBorder(edge, lineWidth: 1.2) }
            .clipShape(.circle)
    }
}

/// The colours the whole card lies on: Apple's blue going to violet, or those of the photo.
struct PersonBackdrop: View {
    let photo: NoteImage?
    /// Read off Apple's card (2026-12-26).
    private static let points: [SIMD2<Float>] = [0, 0.28, 0.6, 0.85, 1].flatMap { y in [SIMD2(0, y), SIMD2(0.5, y), SIMD2(1, y)] }
    private static let colors: [Color] = [
        (146, 158, 188), (144, 160, 185), (139, 163, 187), (135, 144, 177), (132, 147, 178), (125, 153, 181), (99, 115, 163), (99, 112, 164), (100, 114, 166),
        (67, 85, 148), (69, 77, 146), (76, 71, 149), (54, 68, 127), (57, 62, 125), (61, 57, 121),
    ].map { Color(red: Double($0.0) / 255, green: Double($0.1) / 255, blue: Double($0.2) / 255) }

    var body: some View {
        ZStack {
            MeshGradient(width: 3, height: 5, points: Self.points, colors: Self.colors)
            if let photo {
                Color.clear.overlay { Image(photo).resizable().scaledToFill().blur(radius: 60, opaque: true).overlay(.black.opacity(0.32)) }.clipped()
                    .transition(.opacity)
            }
        }
    }
}

/// Birthdays and other days, with or without a year.
enum PersonDates {
    static func text(_ d: DateComponents) -> String {
        guard let date = date(d) else { return "" }
        return d.year == nil || d.year == 1604 ? date.formatted(.dateTime.day().month(.wide)) : date.formatted(.dateTime.day().month(.wide).year())
    }

    static func date(_ d: DateComponents) -> Date? {
        var c = DateComponents()
        // 1604 is a leap year: 29 February stays what it is.
        (c.year, c.month, c.day, c.hour) = (d.year ?? 1604, d.month, d.day, 12)
        return Calendar(identifier: .gregorian).date(from: c)
    }

    /// A year left out may be a leap year.
    static func days(in month: Int, _ year: Int?) -> Int {
        let cal = Calendar(identifier: .gregorian)
        return cal.date(from: DateComponents(year: year ?? 2024, month: month)).flatMap { cal.range(of: .day, in: .month, for: $0)?.count } ?? 31
    }

    static func next(_ d: DateComponents, after now: Date = .now) -> Date? {
        guard let month = d.month, let day = d.day else { return nil }
        let cal = Calendar(identifier: .gregorian), today = cal.startOfDay(for: now)
        return cal.nextDate(after: today.addingTimeInterval(-1), matching: DateComponents(month: month, day: day, hour: 0), matchingPolicy: .nextTime)
    }
}

/// What mail, calendar, reminders and notes have about a person.
@MainActor @Observable
final class PersonEverywhere {
    private(set) var letters: [MessageHeader] = []
    private(set) var events: [CalEvent] = []
    private(set) var reminders: [Reminder] = []
    private(set) var notes: [Note] = []

    func look(for p: PersonItem) async {
        let name = p.hasName || p.isCompany ? p.title : ""
        let addresses = p.emails.map { $0.text.lowercased() }
        var mail: [MessageHeader] = []
        for a in addresses.prefix(4) { mail = SearchEverything.merged(mail, await SearchEverything.letters(a, engine: MailStore.shared.engine)) }
        guard !Task.isCancelled else { return }
        var days: [CalEvent] = []
        var tasks: [Reminder] = [], pages: [Note] = []
        // A first name alone would find half of the calendar.
        if name.count > 3 && name.contains(" ") || p.isCompany && name.count > 3 {
            days = await SearchEverything.events(name)
            tasks = SearchEverything.reminders(name)
            await NotesStore.shared.load()
            pages = SearchEverything.notes(name)
        }
        guard !Task.isCancelled else { return }
        let now = Calendar.current.startOfDay(for: .now)
        // The birthday stands on the card already; of an event that repeats the next one is enough.
        var seen = Set<String>()
        days = days.filter { $0.end >= now && !$0.isBirthday }.sorted { $0.start < $1.start }.filter { seen.insert($0.eventID).inserted }
        #if os(iOS)
        // One of them may be opened next: the first web page of a run takes long to come.
        if !mail.isEmpty { SpareLetterView.prepare(after: .milliseconds(300)) }
        #endif
        withAnimation(Motion.smooth) { (letters, events, reminders, notes) = (mail, days, tasks.filter { !$0.completed }, pages) }
    }
}

extension Reminder {
    /// "Call …": about a person, the numbers and addresses in its notes.
    @MainActor init(about p: PersonItem) {
        let list = RemindersStore.shared.defaultList
        self.init(accountID: list?.accountID ?? "local", listID: list?.listID ?? "reminders")
        title = p.title
        notes = (p.phones + p.emails).map(\.text).joined(separator: "\n")
    }
}

#if os(iOS)
/// The clock and the battery white over the dark card, as long as it is on top.
private struct LightClock: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Light { Light() }
    func updateUIViewController(_ c: Light, context: Context) {}

    /// The system asks SwiftUI's navigation controller for the colour of the clock, and SwiftUI has no word for it: the
    /// controller answers for itself here, only while a card is open in it.
    final class Light: UIViewController {
        private weak var pages: UINavigationController?
        nonisolated(unsafe) private static var key = 0
        private static var taught = Set<ObjectIdentifier>()

        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); turn(on: true) }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); turn(on: true) }
        override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); turn(on: false) }

        private func turn(on: Bool) {
            pages = navigationController ?? pages
            guard let pages else { return }
            Self.teach(type(of: pages))
            objc_setAssociatedObject(pages, &Self.key, on ? NSNumber(value: true) : nil, .OBJC_ASSOCIATION_RETAIN)
            UIView.animate(withDuration: 0.25) { pages.setNeedsStatusBarAppearanceUpdate() }
        }

        private static func teach(_ kind: UINavigationController.Type) {
            let ask = #selector(getter: UIViewController.preferredStatusBarStyle)
            guard taught.insert(ObjectIdentifier(kind)).inserted, let method = class_getInstanceMethod(kind, ask) else { return }
            typealias Answer = @convention(c) (UIViewController, Selector) -> Int
            let before = unsafeBitCast(method_getImplementation(method), to: Answer.self)
            let now: @convention(block) (UIViewController) -> Int = { c in
                objc_getAssociatedObject(c, &key) == nil ? before(c, ask) : UIStatusBarStyle.lightContent.rawValue
            }
            class_replaceMethod(kind, ask, imp_implementationWithBlock(now), method_getTypeEncoding(method))
        }
    }
}
#endif
