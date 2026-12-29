import Contacts
import SwiftUI

/// The page a card is written on, new or not, row for row as in Apple's Contacts.
struct PersonEditor: View {
    let form: PersonForm
    var deleted: () -> Void = {}
    let saved: (String) -> Void
    @State private var store = PeopleStore.shared
    @State private var draft = PersonDraft(nil, form: PersonForm(), lists: [])
    @State private var start = PersonDraft(nil, form: PersonForm(), lists: [])
    @State private var ready = false
    /// Where a new card goes.
    @State private var home: String?
    /// A mailbox's server is being asked to take it.
    @State private var saving = false
    @State private var shownNames = PersonName.always
    @State private var photo: NoteImage?
    @State private var labelling: Labelling?
    @State private var addingField = false
    @State private var reveal: String?
    @State private var choosingFace = false
    @State private var country: String?
    @State private var addingList = false
    /// The related name that is being chosen from the contacts.
    @State private var relating: String?
    @State private var dropping = false
    @State private var deleting = false
    /// The day whose wheel is open.
    @State private var openDay: String?
    @FocusState private var focus: String?
    @Environment(\.dismiss) private var leave
    @Environment(\.fadeAway) private var fadeAway

    private func dismiss() { if let fadeAway { fadeAway() } else { leave() } }

    private struct Labelling: Identifiable {
        let id: String
        let current: String?
        let choices: [String]
        let name: (String) -> String
        let set: (String) -> Void
    }

    private var isNew: Bool { form.card == nil }
    private var changed: Bool { ready && draft != start }

    var body: some View {
        NavigationStack {
            ScrollViewReader { page in
            Form {
                face
                account
                Section { ForEach(PersonName.allCases.filter(shownNames.contains)) { n in nameRow(n) } }
                values($draft.phones, "добавить телефон", PersonLabels.phones, PersonLabels.name, "Телефон", .phone)
                values($draft.emails, "добавить e-mail", PersonLabels.emails, PersonLabels.name, "E-mail", .email)
                values($draft.sites, "добавить URL", PersonLabels.sites, PersonLabels.name, "URL", .url)
                addresses
                birthday
                days
                values($draft.relations, "добавить связанное имя", PersonLabels.relations, PersonLabels.name, "Имя", .name)
                values($draft.profiles, "добавить профиль", Self.networks, { CNSocialProfile.localizedString(forService: $0) }, "Имя пользователя", .plain)
                values($draft.messengers, "добавить мессенджер", Self.messengers, { CNInstantMessageAddress.localizedString(forService: $0) }, "Имя пользователя", .plain)
                Section { Button("добавить поле") { focus = nil; addingField = true } }
                lists
                if !isNew {
                    Section {
                        Button("Удалить контакт", role: .destructive) { focus = nil; deleting = true }.foregroundStyle(.red)
                            .confirmationDialog("Удалить контакт?", isPresented: $deleting, titleVisibility: .visible) {
                                Button("Удалить контакт", role: .destructive) {
                                    guard let id = form.person else { return }
                                    dismiss(); deleted(); store.delete([id])
                                }
                            }
                    }
                }
            }
            .formStyle(.grouped)
            #if os(iOS)
            .listSectionSpacing(16)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .onChange(of: reveal) { _, to in
                guard let to else { return }
                reveal = nil
                withAnimation(Motion.smooth) { page.scrollTo(to, anchor: .center) }
                focusSoon(to, after: 350)
            }
            }
            .navigationTitle(isNew ? "Новый контакт" : "")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { if changed { focus = nil; dropping = true } else { dismiss() } }
                        .confirmationDialog("Отменить внесённые изменения?", isPresented: $dropping, titleVisibility: .visible) {
                            Button("Отменить изменения", role: .destructive) { dismiss() }
                        }
                }
                ToolbarItem(placement: .confirmationAction) { Button(role: .confirm) { save() }.disabled(!changed || draft.isEmpty || saving).accessibilityIdentifier("contact.save") }
            }
        }
        .interactiveDismissDisabled(changed || saving)
        .onAppear { store.writing = true }
        .onDisappear { store.writing = false }
        .alert("Изменить контакты не удалось", isPresented: Binding(get: { store.problem != nil }, set: { if !$0 { store.dropProblem() } })) {
            Button("ОК") {}
        } message: { Text(store.problem ?? "") }
        .sheet(item: $labelling) { l in PersonLabelPage(current: l.current, choices: l.choices, name: l.name) { l.set($0); focusSoon(l.id) } }
        .sheet(isPresented: $addingField) {
            PersonFieldPage(there: shownNames) { n in withAnimation(Motion.smooth) { _ = shownNames.insert(n) }
                // The row is far up, and one that is out of sight takes no cursor.
                Task { try? await Task.sleep(for: .milliseconds(450)); reveal = n.rawValue }
            }
        }
        .sheet(isPresented: $country.shown()) {
            PersonCountryPage { code, name in if let i = draft.places.firstIndex(where: { $0.id == country }) { draft.places[i].country = name; draft.places[i].code = code } }
        }
        .sheet(isPresented: $addingList) { listPage }
        .sheet(isPresented: $relating.shown()) {
            PersonPick(without: form.person) { p in if let i = draft.relations.firstIndex(where: { $0.id == relating }) { draft.relations[i].text = p.title } }
        }
        .sheet(isPresented: $choosingFace) {
            PersonFacePage(initials: draft.initials) { data in
                withAnimation(Motion.smooth) { draft.photo = .new(data); photo = NoteImage(data: data) }
            }
        }
        .task {
            guard !ready else { return }
            draft = PersonDraft(form.card, form: form, lists: form.person.map { p in Set(store.groups(of: p).map(\.id)) } ?? Set([form.list].compactMap { $0 }))
            if isNew {
                await store.load()
                home = form.list.flatMap(store.group)?.account ?? store.homes.first { $0.id == form.account }?.id ?? store.usualHome
            }
            // What a letter gave a card is itself worth saving.
            start = isNew || !(form.address + form.phone).isEmpty ? PersonDraft(form.card, form: PersonForm(), lists: draft.lists) : draft
            shownNames = PersonName.always.union(PersonName.allCases.filter { !(draft.names[$0] ?? "").isEmpty })
            photo = form.card?.imageData.flatMap(NoteImage.init(data:))
            ready = true
            if isNew { focusSoon(PersonName.given.rawValue) }
        }
        #if os(macOS)
        .frame(width: 460, height: 640)
        #endif
    }

    /// A row that has just come takes the cursor at once; after a page that is still going down it waits for it.
    private func focusSoon(_ id: String, after wait: Int = 450) { Task { try? await Task.sleep(for: .milliseconds(wait)); focus = id } }

    private func save() {
        focus = nil
        let card = (form.card?.mutableCopy() as? CNMutableContact) ?? CNMutableContact()
        draft.write(to: card)
        saving = true
        Task {
            let lists: (Set<String>, Set<String>) = inMailbox ? ([], []) : (draft.lists.subtracting(start.lists).union(isNew ? draft.lists : []), start.lists.subtracting(draft.lists))
            if let id = await store.save(card, id: form.person, photo: draft.photo, lists: lists, account: home) {
                PersonPhotos.shared.forget()
                Haptics.play(.success)
                dismiss()
                saved(id)
            }
            saving = false
        }
    }

    // MARK: The picture and the names

    private var face: some View {
        VStack(spacing: 14) {
            Button { focus = nil; choosingFace = true } label: {
                if let photo { Image(photo).resizable().scaledToFill().frame(width: 175, height: 175).clipShape(.circle) } else { Monogram(letters: draft.initials, size: 175) }
            }
            .buttonStyle(.plain)
            HStack(spacing: 10) {
                Button(photo == nil ? "Добавить фото" : "Изменить фото") { focus = nil; choosingFace = true }.modifier(PersonPill())
                if photo != nil { Button("Удалить фото", role: .destructive) { withAnimation(Motion.smooth) { photo = nil; draft.photo = .none } }.modifier(PersonPill()) }
            }
            .font(.subheadline.weight(.medium))
        }
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
    }

    private func nameRow(_ n: PersonName) -> some View {
        TextField(n.title, text: Binding(get: { draft.names[n] ?? "" }, set: { draft.names[n] = $0 }), prompt: Text(n.title))
            .labelsHidden().focused($focus, equals: n.rawValue).autocorrectionDisabled().id(n.rawValue)
            #if os(iOS)
            .textInputAutocapitalization(.words).textContentType(n == .given ? .givenName : n == .family ? .familyName : n == .company ? .organizationName : nil)
            #endif
    }

    // MARK: Numbers, addresses and the like

    private enum Kind { case phone, email, url, name, plain }
    private static let networks = [CNSocialProfileServiceTwitter, CNSocialProfileServiceFacebook, CNSocialProfileServiceLinkedIn, CNSocialProfileServiceFlickr, CNSocialProfileServiceMySpace, CNSocialProfileServiceSinaWeibo]
    private static let messengers = [CNInstantMessageServiceSkype, CNInstantMessageServiceFacebook, CNInstantMessageServiceJabber, CNInstantMessageServiceGoogleTalk, CNInstantMessageServiceQQ, CNInstantMessageServiceICQ]

    private func values(_ rows: Binding<[PersonDraft.Row]>, _ add: LocalizedStringKey, _ labels: [String], _ name: @escaping (String) -> String, _ prompt: LocalizedStringKey, _ kind: Kind) -> some View {
        Section {
            ForEach(rows) { $r in
                HStack(spacing: 10) {
                    minus { rows.wrappedValue.removeAll { $0.id == r.id } }
                    labelButton(r.label.map(name) ?? "") {
                        let id = r.id
                        labelling = Labelling(id: id, current: r.label, choices: labels, name: name) { to in if let i = rows.wrappedValue.firstIndex(where: { $0.id == id }) { rows.wrappedValue[i].label = to } }
                    }
                    Divider()
                    TextField(prompt, text: $r.text, prompt: Text(prompt)).labelsHidden().focused($focus, equals: r.id).foregroundStyle(.tint).autocorrectionDisabled(kind != .name)
                        #if os(iOS)
                        .keyboardType(kind == .phone ? .phonePad : kind == .email ? .emailAddress : kind == .url ? .URL : .default)
                        .textInputAutocapitalization(kind == .name ? .words : .never)
                        #endif
                    if kind == .name {
                        Button { focus = nil; relating = r.id } label: { Image(systemName: "info.circle").font(.title3) }
                            .buttonStyle(.plain).foregroundStyle(.tint).accessibilityLabel("Выбрать из контактов")
                    }
                }
            }
            plus(add) {
                let used = Set(rows.wrappedValue.compactMap(\.label))
                let new = PersonDraft.Row(label: labels.first { !used.contains($0) } ?? labels.last)
                rows.wrappedValue.append(new)
                focusSoon(new.id, after: 60)
            }
        }
    }

    private func minus(_ run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.tap); withAnimation(Motion.smooth, run) } label: {
            Image(systemName: "minus.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .red).font(.title3)
        }
        .buttonStyle(.plain).accessibilityLabel("Удалить")
    }

    private func plus(_ title: LocalizedStringKey, _ run: @escaping () -> Void) -> some View {
        Button { Haptics.play(.tap); withAnimation(Motion.smooth, run) } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .green).font(.title3)
                Text(title).foregroundStyle(Color.primary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func labelButton(_ text: String, _ run: @escaping () -> Void) -> some View {
        Button { focus = nil; run() } label: {
            HStack(spacing: 4) {
                Text(text.isEmpty ? String(localized: "метка") : text).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.tint).fixedSize()
    }

    private var addresses: some View {
        Section {
            ForEach($draft.places) { $p in
                HStack(alignment: .center, spacing: 10) {
                    minus { draft.places.removeAll { $0.id == p.id } }
                    labelButton(PersonLabels.name(p.label)) {
                        let id = p.id
                        labelling = Labelling(id: id, current: p.label, choices: PersonLabels.places, name: PersonLabels.name) { to in if let i = draft.places.firstIndex(where: { $0.id == id }) { draft.places[i].label = to } }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 9) {
                        TextField("Улица", text: $p.street, prompt: Text("Улица"), axis: .vertical).focused($focus, equals: p.id)
                        Divider()
                        HStack { TextField("Индекс", text: $p.zip, prompt: Text("Индекс")).frame(width: 90); Divider(); TextField("Город", text: $p.city, prompt: Text("Город")) }
                        Divider()
                        TextField("Регион", text: $p.state, prompt: Text("Регион"))
                        Divider()
                        Button { focus = nil; country = p.id } label: {
                            HStack {
                                Text(p.country.isEmpty ? String(localized: "Страна") : p.country)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .labelsHidden().foregroundStyle(.tint)
                }
            }
            plus("добавить адрес") {
                let code = Locale.current.region?.identifier ?? ""
                let new = PersonDraft.Place(country: Locale.current.localizedString(forRegionCode: code) ?? "", code: code.lowercased())
                draft.places.append(new)
                focusSoon(new.id, after: 60)
            }
        }
    }

    // MARK: Days

    private var birthday: some View {
        Section {
            if let b = draft.birthday {
                dayRow("birthday", Text("день рождения").foregroundStyle(.primary), b, remove: { draft.birthday = nil }) { draft.birthday = $0 }
            } else {
                plus("добавить день рождения") { focus = nil; draft.birthday = Self.today; openDay = "birthday" }
            }
        }
    }

    private var days: some View {
        Section {
            ForEach(draft.days) { d in
                dayRow(d.id, labelButton(PersonLabels.name(d.label)) {
                    labelling = Labelling(id: d.id, current: d.label, choices: PersonLabels.dates, name: PersonLabels.name) { to in if let i = draft.days.firstIndex(where: { $0.id == d.id }) { draft.days[i].label = to } }
                }, d.date, remove: { draft.days.removeAll { $0.id == d.id } }) { to in if let i = draft.days.firstIndex(where: { $0.id == d.id }) { draft.days[i].date = to } }
            }
            plus("добавить дату") {
                focus = nil
                let new = PersonDraft.Day(date: Self.today)
                draft.days.append(new)
                openDay = new.id
            }
        }
    }

    private static var today: DateComponents { Calendar(identifier: .gregorian).dateComponents([.month, .day], from: .now) }

    @ViewBuilder private func dayRow(_ id: String, _ label: some View, _ date: DateComponents, remove: @escaping () -> Void, set: @escaping (DateComponents) -> Void) -> some View {
        HStack(spacing: 10) {
            minus(remove)
            label
            Divider()
            Button { focus = nil; withAnimation(Motion.smooth) { openDay = openDay == id ? nil : id } } label: {
                Text(PersonDates.text(date)).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.tint)
        }
        if openDay == id { PersonDayWheel(date: date, ahead: id == "birthday" ? 0 : 10, set: set) }
    }

    // MARK: Lists

    private var inMailbox: Bool { form.person.map(MailPeople.owns) ?? home.map(store.isMailbox) ?? false }

    /// Asked only where a mailbox has contacts of its own; a list has its account already.
    @ViewBuilder private var account: some View {
        if isNew && form.list == nil && store.homes.count > 1 && store.homes.contains(where: { store.isMailbox($0.id) }) {
            Section {
                Picker("Учётная запись", selection: $home) { ForEach(store.homes) { Text($0.name).tag(Optional($0.id)) } }
            }
        }
    }

    @ViewBuilder private var lists: some View {
        if !store.groups.isEmpty && !inMailbox {
            Section("В списках") {
                ForEach(store.groups.filter { draft.lists.contains($0.id) }) { g in
                    HStack(spacing: 10) { minus { draft.lists.remove(g.id) }; Text(g.name) }
                }
                plus("добавить в список") { addingList = true }
            }
        }
    }

    private var listPage: some View {
        NavigationStack {
            List(store.groups.filter { !draft.lists.contains($0.id) }) { g in
                Button { addingList = false; withAnimation(Motion.smooth) { _ = draft.lists.insert(g.id) } } label: { Text(g.name).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
            }
            .navigationTitle("Добавить в список").inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { addingList = false } } }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(width: 320, height: 340)
        #endif
    }
}

/// Day, month and year on one wheel in the order of the country; the year may be left out, "----" as in Apple's app.
#if os(iOS)
private struct PersonDayWheel: View {
    let date: DateComponents
    /// How many years to come are offered.
    let ahead: Int
    let set: (DateComponents) -> Void
    var body: some View { Wheel(date: date, ahead: ahead, set: set).frame(maxWidth: .infinity).frame(height: 200) }

    private struct Wheel: UIViewRepresentable {
        let date: DateComponents
        let ahead: Int
        let set: (DateComponents) -> Void

        func makeCoordinator() -> Coordinator { Coordinator(self) }
        func makeUIView(context: Context) -> UIPickerView {
            let v = UIPickerView()
            v.dataSource = context.coordinator
            v.delegate = context.coordinator
            v.setContentHuggingPriority(.defaultLow, for: .horizontal)
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            context.coordinator.show(date, in: v, animated: false)
            return v
        }
        func updateUIView(_ v: UIPickerView, context: Context) {
            context.coordinator.parent = self
            context.coordinator.show(date, in: v, animated: true)
        }
    }

    private final class Coordinator: NSObject, UIPickerViewDataSource, UIPickerViewDelegate {
        enum Part { case day, month, year }
        var parent: Wheel
        private let parts: [Part] = {
            let f = DateFormatter.dateFormat(fromTemplate: "dMMMMy", options: 0, locale: .current) ?? "dMMMMy"
            return [(Part.day, "d"), (.month, "M"), (.year, "y")].map { p, c in (p, f.firstIndex(of: Character(c)) ?? f.endIndex) }.sorted { $0.1 < $1.1 }.map(\.0)
        }()
        private lazy var years = Array(1900...(Calendar.current.component(.year, from: .now) + parent.ahead)) + [0]
        private let months = Calendar.current.standaloneMonthSymbols

        init(_ parent: Wheel) { self.parent = parent }

        func show(_ d: DateComponents, in v: UIPickerView, animated: Bool) {
            for (i, p) in parts.enumerated() {
                let row = switch p {
                case .day: (d.day ?? 1) - 1
                case .month: (d.month ?? 1) - 1
                case .year: years.firstIndex(of: d.year ?? 0) ?? years.count - 1
                }
                if v.selectedRow(inComponent: i) != row { v.selectRow(row, inComponent: i, animated: animated) }
            }
        }

        func numberOfComponents(in v: UIPickerView) -> Int { 3 }
        func pickerView(_ v: UIPickerView, numberOfRowsInComponent c: Int) -> Int { switch parts[c] { case .day: 31; case .month: 12; case .year: years.count } }
        func pickerView(_ v: UIPickerView, widthForComponent c: Int) -> CGFloat { (v.bounds.width - 30) * (parts[c] == .month ? 0.5 : 0.25) }
        func pickerView(_ v: UIPickerView, titleForRow row: Int, forComponent c: Int) -> String? {
            switch parts[c] {
            case .day: String(row + 1)
            case .month: months[row]
            case .year: years[row] == 0 ? "----" : String(years[row])
            }
        }
        func pickerView(_ v: UIPickerView, didSelectRow row: Int, inComponent c: Int) {
            var d = parent.date
            switch parts[c] {
            case .day: d.day = row + 1
            case .month: d.month = row + 1
            case .year: d.year = years[row] == 0 ? nil : years[row]
            }
            // The 31st of a shorter month rolls back to its last day.
            d.day = min(d.day ?? 1, PersonDates.days(in: d.month ?? 1, d.year))
            parent.set(d)
            show(d, in: v, animated: true)
        }
    }
}
#else
private struct PersonDayWheel: View {
    let date: DateComponents
    /// How many years to come are offered.
    let ahead: Int
    let set: (DateComponents) -> Void

    var body: some View {
        let now = Calendar.current.component(.year, from: .now)
        HStack {
            picker("День", date.day ?? 1, Array(1...PersonDates.days(in: date.month ?? 1, date.year))) { "\($0)" } set: { $0.day = $1 }
            picker("Месяц", date.month ?? 1, Array(1...12)) { Calendar.current.standaloneMonthSymbols[$0 - 1] } set: { $0.month = $1 }
            picker("Год", date.year ?? 0, [0] + Array((1900...(now + ahead)).reversed())) { $0 == 0 ? "----" : String($0) } set: { $0.year = $1 == 0 ? nil : $1 }
        }
    }

    private func picker(_ title: LocalizedStringKey, _ value: Int, _ all: [Int], _ text: @escaping (Int) -> String, set change: @escaping (inout DateComponents, Int) -> Void) -> some View {
        Picker(title, selection: Binding(get: { value }, set: { to in
            var d = date
            change(&d, to)
            d.day = min(d.day ?? 1, PersonDates.days(in: d.month ?? 1, d.year))
            set(d)
        })) { ForEach(all, id: \.self) { Text(text($0)).tag($0) } }.labelsHidden()
    }
}
#endif

/// The labels, and one of one's own.
private struct PersonLabelPage: View {
    let current: String?
    let choices: [String]
    let name: (String) -> String
    let choose: (String) -> Void
    @State private var own = ""
    @FocusState private var writing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section { ForEach(choices, id: \.self) { row($0) } }
                Section {
                    if let current, !choices.contains(current) { row(current) }
                    TextField("Добавить свою метку", text: $own).focused($writing).submitLabel(.done).onSubmit { if let o = own.trimmed.nonEmpty { pick(o) } }
                }
            }
            .navigationTitle("Метка").inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } }
                if let o = own.trimmed.nonEmpty { ToolbarItem(placement: .confirmationAction) { Button(role: .confirm) { pick(o) } } }
            }
        }
        #if os(macOS)
        .frame(width: 300, height: 420)
        #endif
    }

    private func pick(_ l: String) { Haptics.play(.selection); choose(l); dismiss() }

    private func row(_ l: String) -> some View {
        Button { pick(l) } label: {
            HStack { Text(name(l)); Spacer(); if l == current { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) } }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// "Add Field": the names the page does not show yet.
private struct PersonFieldPage: View {
    let there: Set<PersonName>
    let choose: (PersonName) -> Void
    @Environment(\.dismiss) private var dismiss
    private static let work: [PersonName] = [.job, .department, .phoneticCompany]

    var body: some View {
        NavigationStack {
            List {
                section(PersonName.allCases.filter { !Self.work.contains($0) })
                section(Self.work)
            }
            .navigationTitle("Добавить поле").inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 300, height: 400)
        #endif
    }

    @ViewBuilder private func section(_ all: [PersonName]) -> some View {
        let free = all.filter { !there.contains($0) }
        if !free.isEmpty {
            Section { ForEach(free) { n in Button { dismiss(); choose(n) } label: { Text(n.title).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain) } }
        }
    }
}

private struct PersonCountryPage: View {
    let choose: (String, String) -> Void
    @State private var words = ""
    @Environment(\.dismiss) private var dismiss
    private static let all: [(code: String, name: String)] = Locale.Region.isoRegions.filter { $0.identifier.count == 2 && $0.subRegions.isEmpty }
        .compactMap { r in Locale.current.localizedString(forRegionCode: r.identifier).map { (r.identifier, $0) } }
        .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }

    var body: some View {
        NavigationStack {
            List(Self.all.filter { words.isEmpty || $0.name.folded.contains(words.folded) }, id: \.code) { c in
                Button { choose(c.code.lowercased(), c.name); dismiss() } label: { Text(c.name).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
            }
            .searchable(text: $words, prompt: "Поиск")
            .navigationTitle("Страна").inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 320, height: 460)
        #endif
    }
}

/// The small grey capsule under the picture.
private struct PersonPill: ViewModifier {
    func body(content: Content) -> some View {
        content.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 7).background(.quaternary.opacity(0.7), in: .capsule).contentShape(.capsule)
    }
}
