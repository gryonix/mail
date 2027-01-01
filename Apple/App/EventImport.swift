import CoreGraphics
import MapKit
import Foundation
import ImageIO
import PDFKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import Vision

/// What the person gave to be turned into events: a file, a photo, a message still to be pasted, or words to be said.
struct ImportInput: Identifiable {
    enum What { case file(name: String, data: Data), message(String), unreadable, dictation(String) }
    let id = UUID()
    var what: What

    static let types: [UTType] = [.pdf, .image, .text, .rtf, .html, .calendarEvent]
        + ["com.apple.pkpass", "com.apple.pkpasses-data"].compactMap { UTType($0) }

    init(_ what: What) { self.what = what }

    /// A file from the picker, read at once: its permission ends with the call.
    init(file url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size < 80_000_000, let data = try? Data(contentsOf: url) else { what = .unreadable; return }
        what = .file(name: url.lastPathComponent, data: data)
    }
}

/// The text of a file, read on the device. A PDF gives its own text; a scanned page and a photo are read by eye.
enum ImportReader {
    struct Material {
        var text = ""
        /// Events a file states exactly: a calendar file, a Wallet ticket.
        var events: [DetectedEvent] = []
        var tickets: [WalletTicket] = []
    }

    enum Problem: LocalizedError {
        case locked, unreadable
        var errorDescription: String? {
            switch self {
            case .locked: String(localized: "Файл защищён паролем.")
            case .unreadable: String(localized: "Из этого файла не удалось прочитать текст.")
            }
        }
    }

    @concurrent static func read(name: String, data: Data) async throws -> Material {
        let type = UTType(filenameExtension: (name as NSString).pathExtension)
        if WalletTicket.isTicket(name: name, mime: "") {
            let tickets = WalletTicket.read(data)
            return Material(events: WalletTicket.events(tickets), tickets: tickets)
        }
        if data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil { return Material(text: try await pdf(data)) }
        if data.prefix(4096).range(of: Data("BEGIN:VCALENDAR".utf8)) != nil { return Material(events: MailEvents.parseICS(data)) }
        if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 {
            guard let image = picture(source) else { throw Problem.unreadable }
            return Material(text: try await text(in: image))
        }
        if type?.conforms(to: .rtf) == true,
           let s = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil) {
            return Material(text: s.string)
        }
        guard !data.prefix(4096).contains(0) || data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) else { throw Problem.unreadable }
        guard let s = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? String(data: data, encoding: .windowsCP1252) else { throw Problem.unreadable }
        return Material(text: type?.conforms(to: .html) == true ? MailEvents.plain(html: s) : s)
    }

    private static func pdf(_ data: Data) async throws -> String {
        guard let doc = PDFDocument(data: data) else { throw Problem.unreadable }
        guard !doc.isLocked else { throw Problem.locked }
        var out = "", scanned = 0
        for i in 0..<doc.pageCount where out.count < EventFinder.limit {
            try Task.checkCancellation()
            guard let page = doc.page(at: i) else { continue }
            var words = page.string ?? ""
            // A page without text of its own is a picture. Thirty of them are enough work for one go.
            if words.filter(\.isLetter).count < 15, scanned < 30, let image = picture(page) {
                scanned += 1
                words = (try? await text(in: image)) ?? words
            }
            out += words + "\n"
        }
        return out
    }

    private static func picture(_ page: PDFPage) -> CGImage? {
        let box = page.bounds(for: .cropBox)
        guard box.width > 1, box.height > 1 else { return nil }
        let turned = page.rotation % 180 != 0
        let size = turned ? CGSize(width: box.height, height: box.width) : box.size
        let scale = min(2200 / max(size.width, size.height), 4)
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard w > 0, h > 0, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: c)
        return c.makeImage()
    }

    /// The photo upright and not larger than reading needs.
    private static func picture(_ source: CGImageSource) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4000] as CFDictionary)
    }

    private static func text(in image: CGImage) async throws -> String {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let known = request.supportedRecognitionLanguages
        let wanted = Locale.preferredLanguages + ["ru", "uk", "de", "en", "fr"]
        var list: [Locale.Language] = []
        for code in wanted {
            let l = Locale.Language(identifier: code)
            if let match = known.first(where: { $0.languageCode == l.languageCode }), !list.contains(match) { list.append(match) }
        }
        if !list.isEmpty { request.recognitionLanguages = list }
        var found = try await request.perform(on: image)
        // With Cyrillic among the languages a slashed zero is read as 8 ("89:00"). A page without a letter
        // of it is read again with the Latin languages alone.
        let first = found.compactMap { $0.topCandidates(1).first?.string }.joined()
        let latin = list.filter { ["en", "de", "fr", "es", "it", "pt", "nl", "pl", "cs", "sv", "da", "ro", "tr"].contains($0.languageCode?.identifier ?? "") }
        if !latin.isEmpty, !first.isEmpty, first.unicodeScalars.allSatisfy({ $0.value < 0x250 || (0x2000...0x2BFF).contains($0.value) }) {
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = latin
            if let again = try? await request.perform(on: image), !again.isEmpty { found = again }
        }
        // Pieces on one height are one row: a timetable keeps its hour beside its lesson.
        var rows: [(y: CGFloat, height: CGFloat, parts: [(x: CGFloat, text: String)])] = []
        for o in found.sorted(by: { $0.boundingBox.cgRect.midY > $1.boundingBox.cgRect.midY }) {
            guard let words = o.topCandidates(1).first?.string else { continue }
            let box = o.boundingBox.cgRect
            if let last = rows.last, abs(last.y - box.midY) < min(last.height, box.height) * 0.5 {
                rows[rows.count - 1].parts.append((box.minX, words))
            } else {
                rows.append((box.midY, box.height, [(box.minX, words)]))
            }
        }
        return rows.map { $0.parts.sorted { $0.x < $1.x }.map(\.text).joined(separator: "  ") }.joined(separator: "\n")
    }
}

extension EventDraft {
    /// An event that was found, as the editor holds it.
    init(_ e: DetectedEvent, calendarID: String) {
        let cal = Calendar.current
        // The editor holds the last day of a whole-day event; the file gives the day after it.
        let end = e.allDay ? max(cal.date(byAdding: .day, value: -1, to: e.end) ?? e.end, e.start) : e.end
        self.init(start: e.start, end: end, calendarID: calendarID)
        title = e.title
        allDay = e.allDay
        location = e.location
        notes = [e.organizer, e.notes].filter { !$0.isEmpty }.joined(separator: "\n\n")
        url = e.url
        if let freq = e.repeatFrequency {
            repeatChoice = RepeatChoice(rrule: "FREQ=\(freq)" + (e.repeatInterval > 1 ? ";INTERVAL=\(e.repeatInterval)" : ""))
        }
    }
}

// MARK: - The sheet

/// A message to paste, then what was found in it (or in the file): each event can be changed or left out,
/// and nothing goes into the calendar before "Add".
struct EventImportSheet: View {
    let model: CalendarStore
    let input: ImportInput
    /// The day of the first event that was added.
    let done: (Date?) -> Void

    private struct Found: Identifiable {
        let id = UUID()
        var event: DetectedEvent
        var draft: EventDraft
        var chosen: Bool
        var held: Bool
        /// Where it is on the map; and from a dictation, who is asked to come.
        var places: [SpokenEvent.Place] = []
        var place: SpokenEvent.Place?
        var guests: [SpokenEvent.Guest] = []
        var lengthSaid = false
        /// The same thing from before ("this dentist?"), and the draft as it was until one was taken.
        var past: [SpokenEvent.Past] = []
        var taken: SpokenEvent.Past?
        var before: EventDraft?
    }
    private enum Stage: Equatable { case message, listening, reading, list, nothing(String) }

    @State private var stage = Stage.reading
    @State private var message = ""
    @State private var found: [Found] = []
    @State private var tickets: [WalletTicket] = []
    /// Found by rules where the model saw nothing: shown, but not ticked.
    @State private var unsure: Set<String> = []
    @State private var calendarID = ""
    @State private var opened: UUID?
    @State private var progress = 0.0
    @State private var guessed = false
    @State private var saving = false
    @State private var firstAdded: Date?
    @State private var problem: String?
    @State private var work: Task<Void, Never>?
    /// What is being read, to begin again after an interruption.
    @State private var current: ImportInput.What?
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss

    private var sources: [CalSource] { model.writableSources }
    private var chosen: Int { found.filter(\.chosen).count }

    var body: some View {
        NavigationStack {
            Group {
                switch stage {
                case .message: messagePage
                case .listening: DictationPage(model: model, write: { stage = .message }) { said in message = said; start(.dictation(said)) }
                case .reading: readingPage
                case .list: listPage
                case .nothing(let why): nothingPage(why)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { close() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Закрыть")
                }
                if stage == .list {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { Task { await save() } } label: {
                            if saving { ProgressView().controlSize(.small) } else { Text("Добавить") }
                        }
                        .disabled(chosen == 0 || saving || calendarID.isEmpty || found.contains { $0.chosen && $0.draft.end < $0.draft.start })
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .animation(Motion.smooth, value: stage)
        .onAppear(perform: begin)
        // The photo picker takes this sheet off the screen for a moment while it closes:
        // the work stops here and "begin" takes it up again.
        .onDisappear {
            work?.cancel()
            work = nil
        }
        .alert("Не получилось сохранить", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    private var title: LocalizedStringKey {
        switch stage {
        case .message: spoken ? "Диктовка" : "Добавить сообщение"
        case .listening: "Диктовка"
        default: "Найденные события"
        }
    }
    private var spoken: Bool { if case .dictation = input.what { true } else { false } }
    private var inviting: Bool { found.contains { $0.chosen && $0.guests.contains { $0.chosen != nil } } }

    // MARK: Pages

    private var messagePage: some View {
        VStack(alignment: .leading, spacing: 12) {
            EditorCard {
                TextField("Вставьте сообщение, и приложение найдёт в нём события.", text: $message, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(6...14)
                    .focused($typing)
                    .padding(.vertical, 14)
            }
            HStack {
                PasteButton(payloadType: String.self) { texts in
                    let t = texts.joined(separator: "\n")
                    Task { @MainActor in message = message.isEmpty ? t : message + "\n" + t }
                }
                .buttonBorderShape(.capsule)
                Spacer()
                Button { start(spoken ? .dictation(message) : .message(message)) } label: { Label("Найти события", systemImage: "sparkle.magnifyingglass") }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).count < 4)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var readingPage: some View {
        VStack(spacing: 16) {
            ProgressView(value: progress > 0 ? progress : nil)
                .progressViewStyle(.circular).controlSize(.large)
            Text("Ищу события…").foregroundStyle(.secondary)
        }
    }

    private func nothingPage(_ why: String) -> some View {
        ContentUnavailableView {
            Label("События не найдены", systemImage: "calendar.badge.exclamationmark")
        } description: {
            Text(why)
        } actions: {
            if case .message = input.what { Button("Изменить") { stage = .message } }
            if spoken { againButtons }
        }
    }

    /// Heard wrong: say it again, or put the words right by hand.
    @ViewBuilder private var againButtons: some View {
        Button { current = nil; stage = .listening } label: { Label("Сказать ещё раз", systemImage: "mic") }
        Button { stage = .message } label: { Label("Исправить текст", systemImage: "pencil") }
    }

    private var listPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                EditorCard {
                    MenuRow(title: "Календарь", symbol: "calendar") {
                        ForEach(sources) { source in
                            Section(source.title) {
                                ForEach(source.calendars) { c in
                                    Toggle(isOn: Binding(get: { calendarID == c.id }, set: { _ in calendarID = c.id })) {
                                        Label { Text(model.menuTitle(c, in: source)) } icon: { ColorDot.image(c.rgb) }
                                    }
                                }
                            }
                        }
                    } value: {
                        HStack(spacing: 6) {
                            Circle().fill(color).frame(width: 12, height: 12)
                            Text(sources.lazy.compactMap { s in s.calendars.first { $0.id == calendarID }.map { model.menuTitle($0, in: s) } }.first ?? "")
                        }
                    }
                }
                ForEach($found) { $item in row($item) }
                if spoken {
                    EditorCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(verbatim: "«\(message)»").font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            HStack(spacing: 18) { againButtons }.font(.callout).buttonStyle(.borderless)
                        }
                        .padding(.vertical, 14)
                    }
                }
                if inviting {
                    Label("Отмеченным людям уйдёт письмо с этим событием (.ics).", systemImage: "envelope")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
                if guessed {
                    Text("Проверьте дату и время: они определены по тексту и могут быть неверны.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
            }
            .padding(16)
        }
        .animation(Motion.smooth, value: opened)
    }

    private var color: Color { sources.flatMap(\.calendars).first { $0.id == calendarID }?.color ?? .accentColor }

    private func row(_ item: Binding<Found>) -> some View {
        let f = item.wrappedValue
        return EditorCard {
            HStack(alignment: .top, spacing: 12) {
                Button {
                    Haptics.play(.selection)
                    item.wrappedValue.chosen.toggle()
                } label: {
                    Image(systemName: f.chosen ? "checkmark.circle.fill" : "circle").font(.title2)
                        .foregroundStyle(f.chosen ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(f.draft.title)
                .accessibilityAddTraits(f.chosen ? .isSelected : [])
                Button { opened = opened == f.id ? nil : f.id; typing = false } label: {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.draft.title.isEmpty ? String(localized: "Без названия") : f.draft.title).font(.headline)
                            Text(when(f.draft)).font(.callout)
                            if !f.draft.location.isEmpty {
                                Label(f.draft.location, systemImage: "mappin.and.ellipse").font(.callout).foregroundStyle(.secondary).lineLimit(2)
                            }
                            if let host = URL(string: f.draft.url)?.host(), !f.draft.url.isEmpty {
                                Label(host, systemImage: "video").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if f.held {
                                Label("Уже в календаре", systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.green)
                            } else if f.draft.end < .now, !f.draft.allDay || f.draft.end < Calendar.current.startOfDay(for: .now) {
                                Label("Прошло", systemImage: "clock").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(opened == f.id ? 180 : 0)).padding(.top, 5)
                    }
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 14)
            if !f.past.isEmpty { pastRow(item) }
            if !f.places.isEmpty { placeRows(item) }
            ForEach(item.guests) { $guest in
                Divider()
                guestRow($guest)
            }
            if opened == f.id {
                Divider()
                TextField("Название", text: item.draft.title).textFieldStyle(.plain).focused($typing).padding(.vertical, 12)
                Divider()
                Toggle("Весь день", isOn: item.draft.allDay).padding(.vertical, 8)
                Divider()
                DatePicker("Начало", selection: Binding(get: { f.draft.start }, set: { new in
                    // The end keeps its distance, as in the event editor.
                    let length = f.draft.end.timeIntervalSince(f.draft.start)
                    item.wrappedValue.draft.start = new
                    item.wrappedValue.draft.end = new.addingTimeInterval(max(length, 0))
                }), displayedComponents: f.draft.allDay ? [.date] : [.date, .hourAndMinute]).padding(.vertical, 6)
                Divider()
                DatePicker("Конец", selection: item.draft.end, in: f.draft.start..., displayedComponents: f.draft.allDay ? [.date] : [.date, .hourAndMinute]).padding(.vertical, 6)
                Divider()
                TextField("Место", text: Binding(get: { f.draft.location }, set: { item.wrappedValue.draft.location = $0; if $0 != f.place?.text { item.wrappedValue.place = nil } })).textFieldStyle(.plain).focused($typing).padding(.vertical, 12)
            }
        }
    }

    /// "Is it this one?": an earlier event or reminder about the same, taken with one tap.
    @ViewBuilder private func pastRow(_ item: Binding<Found>) -> some View {
        let f = item.wrappedValue
        if let past = f.taken ?? f.past.first {
            Divider()
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: f.taken == nil ? "clock.arrow.circlepath" : "checkmark.circle.fill")
                    .font(.title3).foregroundStyle(f.taken == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint)).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    if f.taken == nil { Text("Это оно?").font(.footnote).foregroundStyle(.secondary) }
                    Text(past.title)
                    let about = [past.isReminder ? String(localized: "Напоминание") : "", past.date?.formatted(date: .abbreviated, time: .omitted) ?? "", past.place].filter { !$0.isEmpty }
                    Text(verbatim: about.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 8) {
                    if f.taken == nil {
                        Button("Да") { take(past, for: item) }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    } else {
                        Button("Отменить") {
                            if let before = f.before { item.wrappedValue.draft = before }
                            item.wrappedValue.taken = nil
                        }
                        .buttonStyle(.borderless)
                    }
                    if f.past.count > 1 {
                        Menu {
                            ForEach(f.past) { p in
                                Button { take(p, for: item) } label: {
                                    Text(p.title)
                                    Text(verbatim: [p.date?.formatted(date: .abbreviated, time: .omitted) ?? "", p.place].filter { !$0.isEmpty }.joined(separator: " · "))
                                }
                            }
                        } label: { Text("Другое") }
                            .buttonStyle(.borderless)
                    }
                }
                .font(.callout)
            }
            .padding(.vertical, 12)
        }
    }

    private func take(_ past: SpokenEvent.Past, for item: Binding<Found>) {
        Haptics.play(.selection)
        let from = item.wrappedValue.taken == nil ? item.wrappedValue.draft : item.wrappedValue.before ?? item.wrappedValue.draft
        withAnimation(Motion.smooth) {
            item.wrappedValue.before = from
            item.wrappedValue.draft = SpokenEvent.taking(past, into: from, lengthSaid: item.wrappedValue.lengthSaid)
            item.wrappedValue.taken = past
            if item.wrappedValue.draft.location != item.wrappedValue.place?.text { item.wrappedValue.place = nil }
        }
    }

    /// The place as the map has it, with the others it could be.
    @ViewBuilder private func placeRows(_ item: Binding<Found>) -> some View {
        let f = item.wrappedValue
        Divider()
        if let place = f.place {
            Map(initialPosition: .region(MKCoordinateRegion(center: place.coordinate, latitudinalMeters: 700, longitudinalMeters: 700)), interactionModes: []) {
                Marker(place.name, coordinate: place.coordinate)
            }
            .frame(height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.vertical, 10)
            .allowsHitTesting(false)
            .id(place.id)
        }
        HStack {
            if f.places.count > 1 || f.place == nil {
                Menu {
                    ForEach(f.places) { p in
                        Toggle(isOn: Binding(get: { f.place == p }, set: { _ in item.wrappedValue.place = p; item.wrappedValue.draft.location = p.text })) {
                            Text(p.name)
                            Text(p.address)
                        }
                    }
                } label: { Label(f.place == nil ? "Выбрать место" : "Другое место", systemImage: "mappin.and.ellipse") }
            }
            Spacer(minLength: 0)
            if let place = f.place, place.isCinema, let site = place.site {
                Link(destination: site) { Label("Сеансы", systemImage: "film") }
            }
        }
        .font(.callout).buttonStyle(.borderless)
        .padding(.bottom, 12)
    }

    private func guestRow(_ guest: Binding<SpokenEvent.Guest>) -> some View {
        let g = guest.wrappedValue
        return HStack(spacing: 12) {
            Image(systemName: g.chosen == nil ? "person.crop.circle.badge.questionmark" : "person.crop.circle.badge.plus")
                .font(.title3).foregroundStyle(.secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(g.chosen?.name ?? g.said)
                Group {
                    if let chosen = g.chosen { Text(verbatim: chosen.address) }
                    else if g.options.isEmpty { Text("Нет адреса почты в Контактах") }
                    else { Text("Не приглашать") }
                }
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if !g.options.isEmpty {
                Menu {
                    ForEach(g.options) { o in
                        Toggle(isOn: Binding(get: { g.chosen == o }, set: { _ in guest.wrappedValue.chosen = o })) {
                            Text(o.name)
                            Text(verbatim: o.address)
                        }
                    }
                    Toggle("Не приглашать", isOn: Binding(get: { g.chosen == nil }, set: { _ in guest.wrappedValue.chosen = nil }))
                } label: { Text("Выбрать") }
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 10)
    }

    private func when(_ d: EventDraft) -> String {
        let cal = Calendar.current, day = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide).year(), time = Date.FormatStyle.dateTime.hour().minute()
        let one = cal.isDate(d.start, inSameDayAs: d.end)
        if d.allDay { return d.start.formatted(day) + (one ? ", " + String(localized: "весь день") : " – " + d.end.formatted(day)) }
        return d.start.formatted(day) + ", " + d.start.formatted(time) + (one ? "–" + d.end.formatted(time) : " – " + d.end.formatted(day.hour().minute()))
    }

    // MARK: Work

    private func begin() {
        guard work == nil, stage == .reading else { return }
        if let current { return start(current) }
        calendarID = model.defaultCalendarID
        if !sources.flatMap(\.calendars).contains(where: { $0.id == calendarID }) { calendarID = sources.first?.calendars.first?.id ?? "" }
        if case .message(let t) = input.what, t.isEmpty { stage = .message; typing = true; return }
        if case .dictation(let t) = input.what { if t.isEmpty { stage = .listening; return } else { message = t } }
        start(input.what)
    }

    private func start(_ what: ImportInput.What) {
        typing = false
        progress = 0
        stage = .reading
        current = what
        work?.cancel()
        work = Task { await read(what) }
    }

    private func read(_ what: ImportInput.What) async {
        var material = ImportReader.Material()
        do {
            switch what {
            case .message(let t): material.text = t
            case .dictation(let t): return await understand(t)
            case .file(let name, let data): material = try await ImportReader.read(name: name, data: data)
            case .unreadable: throw ImportReader.Problem.unreadable
            }
        } catch {
            if !Task.isCancelled { stage = .nothing(error.localizedDescription) }
            return
        }
        tickets = material.tickets
        unsure = []
        var events = material.events
        let text = String(material.text.prefix(EventFinder.limit))
        #if DEBUG
        if UserDefaults.standard.string(forKey: "debugEventImport") != nil {
            try? text.write(to: URL.temporaryDirectory.appending(path: "import.txt"), atomically: true, encoding: .utf8)
        }
        #endif
        guessed = events.isEmpty
        if events.isEmpty { events = await find(in: text) }
        guard !Task.isCancelled else { return }
        events = Array(events.filter { !$0.cancelled }.sorted { $0.start < $1.start }.prefix(200))
        guard !events.isEmpty else {
            stage = .nothing(text.filter(\.isLetter).count < 5 ? ImportReader.Problem.unreadable.localizedDescription
                             : String(localized: "В тексте нет события с понятной датой."))
            return
        }
        let held = await model.events(from: events.map(\.start).min()!.addingTimeInterval(-3600), to: events.map(\.end).max()!.addingTimeInterval(3600))
        guard !Task.isCancelled else { return }
        var places: [String: (text: String, place: SpokenEvent.Place?, others: [SpokenEvent.Place])] = [:]
        if guessed {
            let own = MyPlaces.shared.places.map(\.address)
            for (i, e) in events.enumerated() where e.url.isEmpty {
                let address = AddressFinder.address(for: e.location, words: e.evidence, in: text, alone: events.count == 1, own: own)
                // Without a street only a few are asked for on the map: a timetable names a room in every line.
                guard address != nil || events.count == 1 || !e.location.isEmpty && i < 5 else { continue }
                let hit = await SpokenEvent.onMap(e.location, address, names: (address.map { AddressFinder.above($0, in: text) } ?? (events.count == 1 ? AddressFinder.beside(e.evidence, in: text) : [])) + [e.title])
                guard !Task.isCancelled else { return }
                // An address stands as it was written, also when the map cannot be asked.
                places[e.id] = (hit.best?.text ?? address.map { AddressFinder.joined(e.location, $0) } ?? e.location, hit.best, hit.offers)
            }
        }
        found = events.map { e in
            let there = held.contains { $0.title.caseInsensitiveCompare(e.title) == .orderedSame && abs($0.start.timeIntervalSince(e.start)) < 60 }
            var draft = EventDraft(e, calendarID: calendarID)
            let spot = places[e.id]
            if let spot { draft.location = spot.text }
            return Found(event: e, draft: draft, chosen: !there && !e.isPast && !unsure.contains(e.id), held: there, places: spot?.others ?? [], place: spot?.place)
        }
        Haptics.play(.success)
        stage = .list
    }

    private func understand(_ said: String) async {
        tickets = []
        unsure = []
        guessed = true
        let heard = await SpokenEvent.understand(said)
        guard !Task.isCancelled else { return }
        guard !heard.isEmpty else {
            stage = .nothing(String(localized: "Не понял, когда это будет. Назовите день или время.") + "\n\n«\(said)»")
            return
        }
        var past: [[SpokenEvent.Past]] = []
        for h in heard { past.append(await SpokenEvent.earlier(like: h, model: model)) }
        guard !Task.isCancelled else { return }
        found = zip(heard, past).map { h, past in
            var draft = EventDraft(h.event, calendarID: calendarID)
            let place = h.sure ? h.places.first : nil
            if let place { draft.location = place.text }
            return Found(event: h.event, draft: draft, chosen: true, held: false, places: h.places, place: place, guests: h.guests, lengthSaid: h.lengthSaid, past: past)
        }
        Haptics.play(.success)
        stage = .list
    }

    private func find(in text: String) async -> [DetectedEvent] {
        var out: [DetectedEvent] = []
        if AIAssistant.isReady {
            let pieces = EventFinder.pieces(of: text)
            for (i, piece) in pieces.enumerated() {
                guard !Task.isCancelled else { return [] }
                if pieces.count > 1 { progress = Double(i) / Double(pieces.count) }
                var own: [DetectedEvent] = []
                if let answer = try? await AIAssistant.complete(system: EventFinder.instructions(now: .now), user: EventFinder.prompt(piece),
                                                                store: MailStore.shared, maxTokens: 1000, temperature: 0.1) {
                    own = EventFinder.events(answer: answer, text: piece)
                    #if DEBUG
                    if UserDefaults.standard.string(forKey: "debugEventImport") != nil {
                        try? answer.write(to: URL.temporaryDirectory.appending(path: "import-answer.txt"), atomically: true, encoding: .utf8)
                    }
                    #endif
                }
                let ruled = EventFinder.byRules(piece)
                if own.isEmpty { own = ruled } else {
                    // A line of a long table the model passed over.
                    let extra = ruled.filter { r in !own.contains { Calendar.current.isDate($0.start, inSameDayAs: r.start) } }
                    unsure.formUnion(extra.map(\.id))
                    own += extra
                }
                for e in own { EventFinder.add(e, to: &out) }
            }
        } else {
            out = EventFinder.byRules(text)
        }
        return out
    }

    private func save() async {
        saving = true
        defer { saving = false }
        var failed: String?
        for i in found.indices where found[i].chosen {
            var d = found[i].draft
            d.calendarID = calendarID
            var message: String?
            if CalendarStore.isRemote(calendarID) {
                d.files = WalletTicket.files(tickets, for: found[i].event)
                message = await model.saveRemote(d, futures: false)
                if message != nil, !d.files.isEmpty { d.files = []; message = await model.saveRemote(d, futures: false) }
            } else if !model.save(d, futures: false) {
                message = String(localized: "Календарь не принял изменения. Проверьте, что в нём можно писать.")
            }
            if let message { failed = message; continue }
            // What is saved is not saved twice when the rest is tried again.
            found[i].chosen = false
            found[i].held = true
            firstAdded = min(firstAdded ?? d.start, d.start)
            let guests = found[i].guests.compactMap(\.chosen)
            if !guests.isEmpty, !(await MailStore.shared.sendInvitation(to: d, guests: guests)) {
                failed = String(localized: "Событие сохранено, но приглашение отправить не из чего: добавьте почтовый ящик.")
            }
        }
        if let failed {
            Haptics.play(.failure)
            problem = failed
        } else {
            Haptics.play(.success)
            close()
        }
    }

    private func close() {
        work?.cancel()
        dismiss()
        done(firstAdded)
    }
}

// MARK: - The "plus" menu

/// What "plus" offers: an event by hand, or one made from a file, a photo or a message.
struct NewEventMenu<Label: View>: View {
    let new: () -> Void
    let give: (ImportInput) -> Void
    @ViewBuilder var label: Label
    @State private var choosingFile = false
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?

    var body: some View {
        Menu {
            Button(action: new) { SwiftUI.Label("Новое событие", systemImage: "calendar.badge.plus") }
            Section {
                Button { choosingFile = true } label: { SwiftUI.Label("Импортировать файл", systemImage: "doc.text") }
                Button { choosingPhoto = true } label: { SwiftUI.Label("Выбрать фото", systemImage: "photo") }
                Button { give(ImportInput(.dictation(""))) } label: { SwiftUI.Label("Диктовка", systemImage: "mic") }
                Button { give(ImportInput(.message(""))) } label: { SwiftUI.Label("Добавить сообщение", systemImage: "text.bubble") }
            }
        } label: { label }
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: ImportInput.types) { result in
            if case .success(let url) = result { give(ImportInput(file: url)) }
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                give(ImportInput(data.map { .file(name: "photo", data: $0) } ?? .unreadable))
            }
        }
    }
}

#if DEBUG && os(iOS)
/// Developer check: `-debugEventImport <file>` shows what is found in that file.
struct EventImportTestView: View {
    @State private var input: ImportInput?
    var body: some View {
        Color.gray.opacity(0.2).ignoresSafeArea()
            .sheet(item: $input) { EventImportSheet(model: .shared, input: $0) { _ in input = nil } }
            .task {
                Task { await CalendarStore.shared.start() }
                try? await Task.sleep(for: .seconds(1.5))
                // `-debugDictation "<words>"` goes on as if they had been said.
                if let said = UserDefaults.standard.string(forKey: "debugDictation") { input = ImportInput(.dictation(said == "listen" ? "" : said)); return }
                input = ImportInput(file: URL(fileURLWithPath: UserDefaults.standard.string(forKey: "debugEventImport") ?? ""))
            }
    }
}
#endif
