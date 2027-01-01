import SwiftUI

/// The pages of `SettingsPages.bundle`: every simple setting with its key, choices, usual value and words, written down
/// once. Up to 2026-12-28 the iOS Settings app drew them; the app draws them itself now, on the iPhone and the Mac.
@MainActor
enum SettingsPages {
    struct Item: Identifiable {
        enum Kind { case toggle(Bool), choice([String], [String], String), text(String), value }
        let id: String, title: String, kind: Kind
    }
    struct Block: Identifiable { let id: Int; let title: String, footer: String; var items: [Item] }

    private static let bundle = Bundle.main.url(forResource: "SettingsPages", withExtension: "bundle").flatMap(Bundle.init(url:))
    private static var known: [String: [Block]] = [:]

    static func word(_ s: String) -> String { bundle?.localizedString(forKey: s, value: s, table: "Root") ?? s }

    /// What has no meaning on this kind of device.
    #if os(macOS)
    private static let absent: Set<String> = ["searchBarAlways", "hapticsLevel", "ticketNotice", "liveIslandEnabled", "remindersIsland", "notesSavePhotos"]
    private static var names: [String: String] { ["notesFaceID": String(localized: "Использовать Touch ID")] }
    #else
    private static let absent: Set<String> = []
    private static let names: [String: String] = [:]
    #endif

    static func blocks(_ file: String) -> [Block] {
        if let done = known[file] { return done }
        guard let url = bundle?.bundleURL.appending(path: file + ".plist"),
              let specs = NSDictionary(contentsOf: url)?["PreferenceSpecifiers"] as? [[String: Any]] else { return [] }
        var out: [Block] = []
        for spec in specs {
            let type = spec["Type"] as? String ?? "", title = (spec["Title"] as? String).map(word) ?? ""
            if type == "PSGroupSpecifier" {
                out.append(Block(id: out.count, title: title, footer: (spec["FooterText"] as? String).map(word) ?? "", items: []))
                continue
            }
            guard !out.isEmpty, let key = spec["Key"] as? String, !absent.contains(key) else { continue }
            let kind: Item.Kind
            switch type {
            case "PSToggleSwitchSpecifier": kind = .toggle(spec["DefaultValue"] as? Bool ?? false)
            case "PSMultiValueSpecifier":
                let values = (spec["Values"] as? [Any] ?? []).map { "\($0)" }, titles = (spec["Titles"] as? [String] ?? []).map(word)
                guard !values.isEmpty, values.count == titles.count else { continue }
                kind = .choice(values, titles, "\(spec["DefaultValue"] ?? values[0])")
            case "PSTextFieldSpecifier": kind = .text(spec["DefaultValue"] as? String ?? "")
            case "PSTitleValueSpecifier": kind = .value
            default: continue
            }
            out[out.count - 1].items.append(Item(id: key, title: names[key] ?? title, kind: kind))
        }
        known[file] = out
        return out
    }

    // MARK: A change

    private static var later: Task<Void, Never>?

    /// What has to be done at once when a setting is another one now. It used to happen on the way back from the Settings app.
    static func changed(_ key: String) {
        Haptics.play(.selection)
        applied(key)
    }

    static func applied(_ key: String) {
        let store = MailStore.shared
        switch key {
        case ICloudSync.enabledKey:
            ICloudSync.returned()
            NotesCloud.shared.returned()
            OwnPart.apply()
        case _ where OwnPart.allCases.contains { $0.cloudKey == key || $0.shownKey == key }:
            OwnCloud.shared.returned()
            NotesCloud.shared.returned()
            OwnPart.apply()
        case VIP.quietKey: Task { await PushRelay.tellWishes() }
        case "badgeUnread": BackgroundMail.updateBadge(store: store)
        #if os(iOS)
        case CalendarIsland.masterKey: CalendarIsland.setMaster(CalendarIsland.master)
        case _ where key.hasPrefix(SettingsMirror.islandPrefix): SettingsMirror.sync()
        case "remindersIsland", "islandStaysMail", "islandStaysRings": LiveEvents.scheduleSync(after: .seconds(1))
        #endif
        default: break
        }
        later?.cancel()
        later = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            store.syncSettingsFromSystem()
            if key.hasPrefix("calendar") { CalendarStore.shared.settingsChanged() }
            store.objectWillChangeTick += 1
        }
    }

    static let symbols: [String: String] = [
        "hapticsLevel": "iphone.radiowaves.left.and.right",
        "previewLines": "text.alignleft", "afterRemoval": "arrow.turn.down.right", "markReadMode": "envelope.open", "showContactPhotos": "person.crop.circle",
        "showBrandLogos": "building.2", "showToCcLabels": "at", "searchBarAlways": "magnifyingglass", "mailKeepsScroll": "arrow.down.to.line",
        "swipeLeading1": "1.circle", "swipeLeading2": "2.circle", "swipeLeading3": "3.circle",
        "swipeTrailing1": "1.circle", "swipeTrailing2": "2.circle", "swipeTrailing3": "3.circle",
        "showCategories": "rectangle.split.3x1", "categoriesOnPanel": "capsule", "headerBlurred": "square.tophalf.filled", "usedCodes": "key", "handoffOn": "macbook.and.iphone", "askBeforeDeleting": "trash", "loadRemoteImages": "photo", "protectMailActivity": "hand.raised", "followUpDays": "clock.arrow.circlepath",
        "threading": "bubble.left.and.bubble.right", "collapseReadInThreads": "rectangle.compress.vertical", "threadNewestFirst": "arrow.up", "completeThreads": "text.line.first.and.arrowtriangle.forward",
        "mutedThreadAction": "bell.slash", "blockedSenderAction": "nosign", "attachmentAutoMB": "paperclip",
        "alwaysBccMyself": "tray.and.arrow.down", "signature": "signature", "markedDomains": "exclamationmark.bubble", "quoteLevelButton": "text.quote", "attachmentsInReplies": "paperclip",
        "addLinkPreviews": "link", "undoSendDelay": "arrow.uturn.backward", "sentSound": "speaker.wave.2", "signLetters": "checkmark.seal", "encryptLetters": "lock",
        "fetchInterval": "arrow.clockwise", "notifyNewMail": "bell", "quietNewsletters": "bell.slash", "badgeUnread": "app.badge",
        "calendarMode": "calendar", "calendarDayStyle": "calendar.day.timeline.left", "calendarShowDeclined": "calendar.badge.minus", "calendarWeekNumbers": "number", "newEventMinutes": "timer", "mapsApp": "map",
        "dayBriefTime": "sun.horizon", "wakeWorkdays": "briefcase", "wakeWeekend": "beach.umbrella", "ticketNotice": "ticket", "changeNotice": "calendar.badge.exclamationmark", "birthdayNotice": "gift",
        "liveIslandEnabled": "platter.filled.top.iphone", "remindersIsland": "platter.filled.top.iphone",
        "notesLockWay": "lock", "notesFaceID": "faceid", "notesOrder": "arrow.up.arrow.down", "notesByDate": "calendar", "notesGallery": "square.grid.2x2", "notesStart": "textformat.size",
        "notesSortChecked": "checklist", "notesPaper": "squareshape.split.3x3", "notesMath": "function", "notesLight": "sun.max", "notesSavePhotos": "photo.on.rectangle",
        "contactsPhotos": "person.crop.circle", "contactsSort": "arrow.up.arrow.down", "contactsNames": "textformat",
        "islandStaysRings": "bell", "islandStaysMail": "envelope",
        "island.show.title": "textformat", "island.show.time": "clock", "island.show.place": "mappin", "island.show.notes": "note.text", "island.show.calendar": "calendar",
        "island.titleLines": "text.alignleft", "island.placeLines": "text.alignleft", "island.notesLines": "text.alignleft", "island.tint": "paintpalette",
        "island.leading": "align.horizontal.left", "island.trailing": "align.horizontal.right", "island.seconds": "stopwatch", "island.captions": "captions.bubble", "island.progress": "chart.bar.fill",
    ]
}

/// The groups of one page. What was written under a group is behind the "i" of its heading.
struct SettingsBlocks: View {
    let file: String
    var only: Set<String>?
    var without: Set<String> = []

    var body: some View {
        ForEach(SettingsPages.blocks(file)) { block in
            let items = block.items.filter { only?.contains($0.id) ?? !without.contains($0.id) }
            if !items.isEmpty {
                Section {
                    ForEach(items) { SettingRow(item: $0) }
                } header: {
                    if !block.title.isEmpty { InfoHeader(block.title, note: block.footer) }
                } footer: {
                    if block.title.isEmpty && !block.footer.isEmpty { Text(block.footer) }
                }
            } else if only == nil && block.items.isEmpty && !block.title.isEmpty && !block.footer.isEmpty {
                // Nothing to set: how something is done.
                Section { HStack { Label(block.title, systemImage: "questionmark.circle"); Spacer(minLength: 8); InfoNote(title: block.title, text: block.footer) } }
            }
        }
    }
}

/// One setting: its picture, its name, and the switch, the choice or the field.
struct SettingRow: View {
    let item: SettingsPages.Item
    /// Bumped by a change, so that the control reads its new value.
    @State private var tick = 0

    var body: some View {
        let _ = tick
        switch item.kind {
        case .toggle(let usual):
            Toggle(isOn: Binding(get: { UserDefaults.standard.object(forKey: item.id) as? Bool ?? usual }, set: { set($0) })) { name }
        case .choice(let values, let titles, let usual):
            Picker(selection: Binding(get: { stored(usual) }, set: { set($0) })) {
                if item.id == MapsApp.key {
                    ForEach(MapsApp.installed, id: \.rawValue) { Text(verbatim: $0.title).tag($0.rawValue) }
                } else {
                    ForEach(Array(zip(values, titles)), id: \.0) { value, title in Text(title).tag(value) }
                }
            } label: { name }
        case .text(let usual):
            LabeledContent {
                TextField("", text: Binding(get: { stored(usual) }, set: { set($0) }), prompt: Text("Не задано"), axis: item.id == "signature" ? .vertical : .horizontal)
                    .labelsHidden().multilineTextAlignment(.trailing)
                    .modifier(PlainWords(on: item.id == "markedDomains"))
            } label: { name }
        case .value:
            LabeledContent { Text(value) } label: { name }
        }
    }

    private var name: some View {
        Label { Text(item.title) } icon: { if let s = SettingsPages.symbols[item.id] { Image(systemName: s) } }
    }

    private var value: String {
        switch item.id {
        case WakeTimes.workdays: WakeTimes.text(weekend: false)
        case WakeTimes.weekend: WakeTimes.text(weekend: true)
        default: UserDefaults.standard.string(forKey: item.id) ?? "—"
        }
    }

    private func stored(_ usual: String) -> String {
        // The app chosen once may have been deleted.
        if item.id == MapsApp.key { return MapsApp.current.rawValue }
        return UserDefaults.standard.object(forKey: item.id).map { "\($0)" } ?? usual
    }

    private func set(_ value: Any) {
        UserDefaults.standard.set(value, forKey: item.id)
        tick += 1
        SettingsPages.changed(item.id)
    }

    private struct PlainWords: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View { if on { content.urlField() } else { content } }
    }
}
