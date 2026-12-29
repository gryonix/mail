import SwiftUI

/// Lists and calendars of Apple's own apps are shared there: the system lets no other app invite people. Here is
/// who they are shared with, as far as this edition can tell, and the way to Apple's app.
enum AppleSharing {
    enum What {
        case list(String), calendar

        var steps: String {
            switch self {
            case .list: String(localized: "Приглашать людей система разрешает только «Напоминаниям» Apple. Откройте там этот список и нажмите «Поделиться». Дальше список общий и здесь: изменения видны вам обоим. Делиться можно списками iCloud.")
            case .calendar: String(localized: "Приглашать людей система разрешает только «Календарю» Apple. Нажмите там «Календари», затем значок информации у этого календаря и «Добавить человека». Дальше календарь общий и здесь: изменения видны вам обоим.")
            }
        }
        var button: String {
            switch self {
            case .list: String(localized: "Открыть «Напоминания»")
            case .calendar: String(localized: "Открыть «Календарь»")
            }
        }
    }

    /// The App Store edition on the iPhone has only the words: the addresses of Apple's apps are not documented.
    static var opens: Bool {
        #if os(macOS) || GM_OPEN
        true
        #else
        false
        #endif
    }

    @MainActor static func open(_ what: What) {
        #if os(macOS)
        let id = if case .list = what { "com.apple.reminders" } else { "com.apple.iCal" }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: .init())
        #elseif GM_OPEN
        let link = if case .list(let id) = what { "x-apple-reminderkit://REMCDList/\(id)/contents" } else { "calshow:\(Int(Date.now.timeIntervalSinceReferenceDate))" }
        if let url = URL(string: link) { UIApplication.shared.open(url) }
        #endif
    }
}

/// The words and the button, for a card, a form or a popover.
struct AppleSharingSteps: View {
    let what: AppleSharing.What

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(what.steps).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if AppleSharing.opens {
                Button { AppleSharing.open(what) } label: { Label(what.button, systemImage: "arrow.up.forward.app") }
                    .buttonStyle(.borderless)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The people of an Apple list or calendar, to read.
struct AppleSharingPeople: View {
    let info: CalendarSharing

    var body: some View {
        if info.sharedWithMe { row(info.owner.isEmpty ? String(localized: "Владелец") : info.owner, String(localized: "Владелец")) }
        ForEach(Array(info.people.enumerated()), id: \.offset) { _, p in
            row(p.name.isEmpty ? p.address : p.name, p.name.isEmpty ? "" : p.address)
        }
    }

    private func row(_ name: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle").font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
    }
}

/// "Share List" by itself, from the menu of a list.
struct ReminderShareSheet: View {
    let list: ReminderList
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView { ReminderListSharing(list: list).padding(16) }
                .background(Color.reminderPage)
                .navigationTitle(list.title)
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(role: .confirm) { dismiss() }.accessibilityLabel("Готово")
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 320)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}

/// Which of Apple's lists or calendars show in this app. Each is switched by itself; what is off stays in Apple's apps.
struct AppleChoicePage: View {
    enum Kind: String { case lists, calendars }
    let kind: Kind
    @Environment(\.dismiss) private var dismiss
    @State private var reminders = RemindersStore.shared
    @State private var calendars = CalendarStore.shared

    var body: some View {
        NavigationStack {
            Form {
                if isEmpty { Section { Text(kind == .lists ? "Списков пока нет." : "Календарей пока нет.").foregroundStyle(.secondary) } }
                switch kind {
                case .lists:
                    ForEach(reminders.listSources.filter { $0.lists.first?.isSystem == true }) { source in
                        Section(source.title) {
                            ForEach(source.lists) { list in
                                line(list.title, list.color, shared: reminders.isShared(list), on: reminders.isOn(list)) { reminders.setOn([list], $0) }
                            }
                        }
                    }
                case .calendars:
                    ForEach(calendars.appleSources) { source in
                        Section(source.title) {
                            ForEach(source.calendars) { cal in
                                line(cal.title, cal.color, shared: cal.shared, on: !calendars.hidden.contains(cal.id)) { on in
                                    if on { calendars.hidden.remove(cal.id) } else { calendars.hidden.insert(cal.id) }
                                }
                            }
                        }
                    }
                }
                Section {} footer: {
                    Text("Выключенное остаётся в приложении Apple и здесь не показывается.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(kind == .lists ? "Списки Apple" : "Календари Apple")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(role: .confirm) { dismiss() }.accessibilityLabel("Готово") }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 520)
        #endif
    }

    private var isEmpty: Bool {
        kind == .lists ? !reminders.listSources.contains { $0.lists.first?.isSystem == true } : calendars.appleSources.isEmpty
    }

    private func line(_ title: String, _ color: Color, shared: Bool, on: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: { Haptics.play(.selection); set($0) })) {
            HStack(spacing: 10) {
                Circle().fill(color).frame(width: 12, height: 12)
                Text(title)
                if shared { Image(systemName: "person.2.fill").font(.footnote).foregroundStyle(.secondary).accessibilityLabel("Общий доступ") }
            }
        }
    }
}
