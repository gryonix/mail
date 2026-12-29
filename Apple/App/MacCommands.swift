#if os(macOS)
import SwiftUI

extension Notification.Name {
    /// A command from the menu bar for the calendar window: the object is a `CalendarCommand`.
    static let gmCalendarCommand = Notification.Name("gmCalendarCommand")
}

enum CalendarCommand: String {
    case newEvent, today, previous, next, day, week, month, year, reload
}

/// The menu bar of the Mac app, with the shortcuts Apple Mail and Apple Calendar use
/// (⌘N new message or event, ⌘R reply, ⇧⌘R reply all, ⇧⌘F forward, ⇧⌘U read / unread,
/// ⇧⌘L flag, ⌃⌘A archive, ⇧⌘J junk, ⌘⌫ delete, ⇧⌘N get new mail; in the calendar
/// ⌘1…⌘4 day / week / month / year, ⌘T today, ⌥⌘← / ⌥⌘→ earlier / later).
/// The mail commands act on what is chosen in the list; with several letters chosen
/// the ones that make sense for a group act on all of them.
struct MacCommands: Commands {
    var store: MailStore
    @AppStorage("desktopSection") private var section = "mail"
    @AppStorage(TabBarLayout.hiddenKey) private var hiddenRaw = ""
    @AppStorage(SearchKeys.defaultsKey) private var searchKeys = SearchKeys.standard

    /// What the section on the screen can do.
    private var here: MacKeys.Actions { MacKeys.shared.sections[section] ?? .init() }
    private var inCalendar: Bool { section == "calendar" }
    private var message: MessageHeader? { store.selectedMessage }
    private var several: Bool { store.macSelection.count > 1 }
    private var hasTarget: Bool { section == "mail" && (message != nil || several) }

    private func send(_ command: CalendarCommand) {
        NotificationCenter.default.post(name: .gmCalendarCommand, object: command.rawValue)
    }

    var body: some Commands {
        // Replaces "New Window": the window of this app is one, and ⌘N is a new letter.
        CommandGroup(replacing: .newItem) {
            if inCalendar {
                Button("Новое событие") { send(.newEvent) }
                    .keyboardShortcut("n", modifiers: .command)
            } else if section == "notes" {
                Button("Новая заметка") { NotesStore.shared.wantsNew = true }
                    .keyboardShortcut("n", modifiers: .command)
            } else if section == "reminders" {
                Button("Новое напоминание") { if let new = here.new { new() } else { QuickNew.open?(.reminder) } }
                    .keyboardShortcut("n", modifiers: .command)
            } else if section == "contacts" {
                Button("Новый контакт") { PeopleStore.shared.wantsNew = true }
                    .keyboardShortcut("n", modifiers: .command)
            } else {
                Button("Новое письмо") { store.compose() }
                    .keyboardShortcut("n", modifiers: .command)
            }
            Button("Проверить почту") { Task { await store.refreshRequested() } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .importExport) {
            if section == "contacts" {
                Button("Экспортировать") { PeopleStore.shared.asking = .export(.all) }.disabled(PeopleStore.shared.count(.all) == 0)
                Button("Автоматическая копия") { PeopleStore.shared.asking = .copy }
            }
        }

        CommandGroup(replacing: .printItem) {
            Button("Экспортировать как PDF…") { if let m = message { Task { await LetterPrinter.savePDF(m) } } }
                .disabled(section != "mail" || message == nil || several)
            Button("Напечатать…") { if section != "mail" { here.print?() } else if let m = message { Task { await LetterPrinter.print(m) } } }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(section == "mail" ? message == nil || several : here.print == nil)
        }

        CommandGroup(after: .undoRedo) {
            Button(store.canUndo ? String(localized: "Отменить действие: «\(store.undoTitle)»") : String(localized: "Отменить действие с письмом")) {
                Task { await store.performUndo() }
            }
            // Not Cmd-Z: that one belongs to the text being typed.
            .keyboardShortcut("z", modifiers: [.command, .option])
            .disabled(!store.canUndo)
        }

        CommandGroup(before: .textEditing) {
            Button("Общий поиск") { SharedSearch.shared.toggle() }
                .keyboardShortcut(SearchKeys(searchKeys)?.forMenu)
        }

        // What stood in the "+" over the sidebar.
        CommandMenu("Ящики") {
            Button("Добавить ящик") { store.isAddingAccount = true }
            Button("Изменить избранное…") { store.isEditingFavourites = true }
        }

        CommandGroup(before: .sidebar) {
            let off = TabBarLayout.hidden(hiddenRaw)
            if !off.contains("day") {
                Button("Мой день") { DayBrief.open() }
                    .keyboardShortcut("0", modifiers: [.command, .option])
            }
            if !off.contains("mail") {
                Button("Почта") { store.leaveDay(); section = "mail" }
                    .keyboardShortcut("1", modifiers: [.command, .option])
            }
            if !off.contains("calendar") {
                Button("Календарь") { section = "calendar" }
                    .keyboardShortcut("2", modifiers: [.command, .option])
            }
            if !off.contains("reminders") {
                Button("Напоминания") { section = "reminders" }
                    .keyboardShortcut("3", modifiers: [.command, .option])
            }
            if !off.contains("notes") {
                Button("Заметки") { section = "notes" }
                    .keyboardShortcut("4", modifiers: [.command, .option])
            }
            if !off.contains("contacts") {
                Button("Контакты") { section = "contacts" }
                    .keyboardShortcut("5", modifiers: [.command, .option])
            }
            Divider()
        }

        if inCalendar {
            CommandMenu("Календарь") {
                Button("Сегодня") { send(.today) }
                    .keyboardShortcut("t", modifiers: .command)
                Button("Предыдущий период") { send(.previous) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Следующий период") { send(.next) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Divider()
                Button("День") { send(.day) }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Неделя") { send(.week) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Месяц") { send(.month) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Год") { send(.year) }
                    .keyboardShortcut("4", modifiers: .command)
                Divider()
                Button("Обновить календари") { send(.reload) }
                    .keyboardShortcut("r", modifiers: .command)
                Divider()
                deleteHere
            }
        } else if section == "reminders" {
            CommandMenu("Напоминания") { deleteHere }
        } else if section == "notes" {
            CommandMenu("Заметки") { deleteHere }
        } else if section == "contacts" {
            CommandMenu("Контакты") { deleteHere }
        } else {
            CommandMenu("Письмо") {
                Button("Ответить") { reply(.reply) }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(message == nil || several)
                Button("Ответить всем") { reply(.replyAll) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(message == nil || several)
                Button("Переслать") { reply(.forward) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(message == nil || several)
                Divider()
                Button(readTitle) { toggleRead() }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                    .disabled(!hasTarget)
                Button(flagTitle) { toggleFlag() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(!hasTarget)
                Divider()
                Button("В архив") { archive() }
                    .keyboardShortcut("a", modifiers: [.command, .control])
                    .disabled(!hasTarget || store.archiveMailbox == nil)
                Button("В спам") { junk() }
                    .keyboardShortcut("j", modifiers: [.command, .shift])
                    .disabled(!hasTarget)
                Button("Удалить") { delete() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!hasTarget)
                Divider()
                Button("Следующее письмо") { if let m = message { store.openAdjacent(to: m, by: 1) } }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(message == nil)
                Button("Предыдущее письмо") { if let m = message { store.openAdjacent(to: m, by: -1) } }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(message == nil)
                Divider()
                Button("Быстрый просмотр") { QuickLookPanel.toggle() }
                    .disabled(message == nil)
            }
        }
    }

    private var deleteHere: some View {
        Button("Удалить") { here.delete?() }.keyboardShortcut(.delete, modifiers: .command).disabled(here.delete == nil)
    }

    private var readTitle: String {
        if several { return store.macSelection.contains { !$0.seen } ? String(localized: "Отметить прочитанным") : String(localized: "Отметить непрочитанным") }
        return (message?.seen ?? false) ? String(localized: "Отметить непрочитанным") : String(localized: "Отметить прочитанным")
    }

    private var flagTitle: String {
        if several { return store.macSelection.contains { !$0.flagged } ? String(localized: "Поставить флажок") : String(localized: "Снять флажок") }
        return (message?.flagged ?? false) ? String(localized: "Снять флажок") : String(localized: "Поставить флажок")
    }

    private func reply(_ mode: ReplyMode) {
        guard let m = message else { return }
        Task { await store.compose(mode, to: m) }
    }

    private func toggleRead() {
        if several { store.batchRead() } else if let m = message { Task { await store.toggleUnread(m) } }
    }

    private func toggleFlag() {
        if several { store.batchFlag() } else if let m = message { Task { await store.toggleFlag(m) } }
    }

    private func archive() {
        if several { store.batchArchive() } else if let m = message { Task { await store.archive(m) } }
    }

    private func junk() {
        if several { Task { for m in store.lettersForBatch(store.macSelection) { await store.markJunk(m) } } }
        else if let m = message { Task { await store.markJunk(m) } }
    }

    private func delete() { _ = MacKeys.deleteLetters() }
}
#endif
