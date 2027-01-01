import SwiftUI

/// Everything about being the same on several devices, in one place:
/// the general switch, each device, each section, and the way without iCloud.
struct SyncPage: View {
    @State private var sync = DeviceSync.shared
    @State private var link = InstantLink.shared
    /// Bumped by a change, so that the rows read their settings again.
    @State private var tick = 0
    @State private var pairing = false

    var body: some View {
        let _ = tick
        Form {
            Section {
                Toggle(isOn: Binding(get: { sync.all }, set: { on in withAnimation(Motion.smooth) { sync.setAll(on) } })) {
                    Label("Синхронизация через iCloud", systemImage: "arrow.triangle.2.circlepath.icloud")
                }
                .accessibilityIdentifier("sync.all")
            } header: {
                InfoHeader("iCloud", note: String(localized: "Настройки, подписи и всё из «На моих устройствах» одинаковы на всех ваших устройствах с этим Apple Account. Календари, списки и контакты ящиков и так живут на их серверах. Пароли в iCloud не попадают."))
            } footer: {
                if sync.signedOut { Text("На этом устройстве не выполнен вход в iCloud.") }
            }
            Section {
                // Without iCloud only the devices connected by QR code stand here.
                ForEach(sync.all || sync.linked || !DeviceSync.paired.isEmpty ? sync.devices.filter { sync.all || $0.id != sync.mine && $0.key != nil } : []) { d in
                    Toggle(isOn: Binding(get: { d.on }, set: { on in withAnimation(Motion.smooth) { sync.set(d.id, on) } })) { row(d) }
                        .contextMenu { if d.id != sync.mine { forget(d) } }
                            #if os(iOS)
                        .swipeActions { if d.id != sync.mine { forget(d) } }
                            #endif
                }
                if Newer.system {
                    Button { pairing = true } label: { Label("Подключить по QR-коду", systemImage: "qrcode.viewfinder") }
                        .accessibilityIdentifier("sync.pair")
                        .sheet(isPresented: $pairing) { PairSheet() }
                }
            } header: {
                InfoHeader(String(localized: "Устройства"), note: String(localized: "Каждое устройство включается отдельно, и отсюда можно включить любое. Новое устройство появляется здесь, когда на нём открыли приложение, и сначала выключено. Пока приложение открыто на устройствах рядом, они связаны напрямую: изменения приходят сразу, без iCloud, с квантово-устойчивым шифрованием. По QR-коду подключаются и без iCloud: тогда всё идёт только напрямую, когда устройства рядом."))
            }
            if sync.enabled, !sync.signedOut { CloudSealSection { pairing = true } }
            Section {
                ForEach(OwnPart.allCases) { part in OwnPartRow(part: part, cloud: sync.enabled || sync.linked) { tick += 1 } }
            } header: {
                InfoHeader(OwnPart.name + (sync.enabled ? " (iCloud)" : ""), note: String(localized: "Календари, списки, заметки и контакты, которые не принадлежат ни одному ящику. Они общие для всех ваших устройств. «Только здесь»: раздел остаётся на этом устройстве. «Выключить»: он скрыт, но ничего не удаляется."))
            }
            AccountCopySection()
            CopiesSection()
            DeviceTransferSection()
        }
    }

    private func row(_ d: DeviceSync.Device) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(d.name).lineLimit(1)
                Text(d.system + " · " + state(d))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon: { Image(systemName: symbol(d)) }
    }

    private func state(_ d: DeviceSync.Device) -> String {
        if d.id == sync.mine { return String(localized: "Это устройство") }
        if link.near.contains(d.id) { return String(localized: "Связано напрямую") }
        return d.seen == .distantPast ? String(localized: "По QR-коду") : d.seen.formatted(.relative(presentation: .named))
    }

    private func symbol(_ d: DeviceSync.Device) -> String {
        d.system.hasPrefix("macOS") ? "laptopcomputer" : d.system.hasPrefix("iPadOS") ? "ipad" : "iphone"
    }

    private func forget(_ d: DeviceSync.Device) -> some View {
        Button(role: .destructive) { withAnimation(Motion.smooth) { sync.forget(d.id) } } label: { Label("Убрать из списка", systemImage: "trash") }.tint(.red)
    }
}

/// A section of the app's own space: carried to the other devices, kept here only, or not shown.
private struct OwnPartRow: View {
    let part: OwnPart
    let cloud: Bool
    let changed: () -> Void

    private enum Way: Hashable { case everywhere, here, off }

    var body: some View {
        let way: Way = !part.shown ? .off : cloud && part.carried ? .everywhere : .here
        Picker(selection: Binding(get: { way }, set: set)) {
            if cloud {
                Text("Синхронизировать").tag(Way.everywhere)
                Text("Только здесь").tag(Way.here)
            } else {
                Text("Включено").tag(Way.here)
            }
            Text("Выключить").tag(Way.off)
        } label: { Label(use.title, systemImage: use.symbol) }
            .accessibilityIdentifier("sync." + part.rawValue)
    }

    private func set(_ way: Way) {
        if way != .off, cloud, part.carried != (way == .everywhere) { part.carry(way == .everywhere) }
        if part.shown != (way != .off) { part.show(way != .off) }
        changed()
    }

    /// Called and drawn like the uses of a mailbox.
    private var use: MailboxUse {
        switch part {
        case .calendars: .calendar
        case .reminders: .reminders
        case .notes: .notes
        case .contacts: .contacts
        }
    }
}

/// Its line, the first of the settings.
struct SyncLine: View {
    @State private var sync = DeviceSync.shared

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text("Синхронизация").lineLimit(1)
                Text(OwnPart.name + (sync.enabled ? " (iCloud)" : "")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon: { PictureTile(symbol: "arrow.triangle.2.circlepath.icloud", tint: .blue) }
    }
}

/// In a section that has nothing to show because the app's own part of it is switched off.
struct OwnPartOff: View {
    let part: OwnPart
    let on: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(part.name, systemImage: "arrow.triangle.2.circlepath.icloud")
        } description: {
            Text("В этом разделе выключено то, что хранится на ваших устройствах.")
        } actions: {
            Button("Включить") { withAnimation(Motion.smooth) { on() } }.glassButton(prominent: true)
        }
    }
}

/// What one account holds, copied into others: contacts, calendars, reminders, notes.
private struct AccountCopySection: View {
    var body: some View {
        Section {
            ForEach(AccountCopies.all.map(\.use)) { AccountCopyRow(copy: AccountCopies.of($0)) }
        } header: {
            InfoHeader(String(localized: "Между аккаунтами"), note: String(localized: "Всё из одного аккаунта само копируется в другой и дальше обновляется там. В копии ничего не удаляется."))
        }
        .task { await PeopleStore.shared.load() }
    }
}

private struct AccountCopyRow: View {
    let copy: any AccountCopying
    @State private var open = false

    var body: some View {
        Button { open = true } label: { AccountCopyLine(copy: copy) }
            #if os(macOS)
            .buttonStyle(.plain)
            #endif
            .accessibilityIdentifier("sync.accounts." + (copy.use.part?.rawValue ?? ""))
            .sheet(isPresented: $open) { AccountCopyPage(copy: copy).grown("copy|\(copy.use)") }
    }
}

/// Copies an earlier version of the synchronisation left behind: found, counted, and taken out when the person says so.
private struct CopiesSection: View {
    @State private var busy = false
    @State private var found: (own: [String: String], notes: [String])?
    @State private var said: String?
    @State private var back = OwnCloud.canBringBack

    var body: some View {
        Section {
            Button { look() } label: {
                HStack { Label("Найти копии", systemImage: "square.on.square.dashed"); if busy { Spacer(); ProgressView().controlSize(.small) } }
            }
            .disabled(busy)
            .accessibilityIdentifier("sync.copies")
            if back {
                Button { Task { busy = true; await OwnCloud.shared.bringBack(); busy = false; withAnimation(Motion.smooth) { back = OwnCloud.canBringBack } } } label: { Label("Вернуть убранные копии", systemImage: "arrow.uturn.backward") }
                    .disabled(busy)
            }
        } header: {
            InfoHeader(String(localized: "Копии"), note: String(localized: "Ищет в «\(OwnPart.name)» события, напоминания, контакты и заметки, которые есть дважды. Всё происходит на этом устройстве."))
        }
        .alert("Найдено копий: \((found?.own.count ?? 0) + (found?.notes.count ?? 0))", isPresented: $found.shown()) {
            Button("Отмена", role: .cancel) {}
            Button("Убрать копии", role: .destructive) { if let f = found { remove(f) } }
        } message: { Text("Событий, напоминаний и контактов: \(found?.own.count ?? 0). Заметок: \(found?.notes.count ?? 0). По одной записи останется. Заметки попадут в «Недавно удалённые», остальное можно вернуть здесь.") }
        .alert(said ?? "", isPresented: $said.shown()) { Button("OK", role: .cancel) {} }
    }

    private func look() {
        busy = true
        Task {
            await NotesStore.shared.load()
            let own = await OwnCloud.shared.copies(), notes = NotesStore.shared.copies
            busy = false
            if own.isEmpty && notes.isEmpty { said = String(localized: "Копий нет.") } else { found = (own, notes) }
        }
    }

    private func remove(_ f: (own: [String: String], notes: [String])) {
        busy = true
        Task {
            let n = f.own.isEmpty ? 0 : await OwnCloud.shared.removeCopies(f.own)
            withAnimation(Motion.smooth) { if !f.notes.isEmpty { NotesStore.shared.delete(f.notes) }; back = OwnCloud.canBringBack }
            busy = false
            said = String(localized: "Убрано копий: \(n + f.notes.count)")
        }
    }
}
