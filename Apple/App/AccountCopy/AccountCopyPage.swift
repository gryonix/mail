import SwiftUI

/// The copy of one kind of thing: from where, and into which accounts.
struct AccountCopyPage: View {
    let copy: any AccountCopying
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section { CopyRoute(copy: copy).listRowBackground(Color.clear).listRowInsets(EdgeInsets()) }
                Section("Откуда") { source }
                Section {
                    ForEach(copy.targets) { CopyTargetRow(copy: copy, place: $0) }
                } header: { Text("Куда") } footer: { Text(note) }
                if !copy.missed.isEmpty {
                    Section("Не скопированы") {
                        ForEach(copy.missed) { m in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.name)
                                Text(m.why).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !copy.to.isEmpty {
                    Section {
                        Button { Haptics.play(.tap); Task { await copy.run(all: true) } } label: {
                            HStack {
                                Text("Скопировать сейчас")
                                Spacer(minLength: 8)
                                if !copy.working.isEmpty { ProgressView().controlSize(.small).transition(.opacity) }
                            }
                        }
                        .disabled(!copy.working.isEmpty)
                        .accessibilityIdentifier("copy.now")
                    } footer: { Text("Вернёт и то, что вы удалили в копии.") }
                }
            }
            .formStyle(.grouped)
            .animation(Motion.smooth, value: copy.from)
            .animation(Motion.smooth, value: copy.to)
            .animation(Motion.smooth, value: copy.working)
            .navigationTitle(copy.use.copied)
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { ConfirmButton { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 480, height: 600)
        #endif
        .task {
            await PeopleStore.shared.load()
            if copy.use == .notes { await NotesStore.shared.load() }
        }
    }

    private var source: some View {
        Menu {
            ForEach([CopyPlace.Kind.own, .apple, .mailbox], id: \.self) { kind in
                Section {
                    ForEach(copy.sources.filter { $0.kind == kind }) { p in
                        Toggle(isOn: Binding(get: { p.id == copy.from }, set: { _ in Haptics.play(.selection); copy.from = p.id })) {
                            Text(p.name)
                            if case let about = p.about(copy.use), !about.isEmpty { Text(about) }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 12) {
                if let p = copy.sources.first(where: { $0.id == copy.from }) { CopyPlaceLabel(place: p, use: copy.use) } else { Text("Выбрать").foregroundStyle(.secondary) }
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("copy.from")
    }

    private var note: String {
        let more = switch copy.use {
        case .contacts: String(localized: "Заметки к контактам iOS приложениям не отдаёт.")
        case .notes: String(localized: "Заметки под замком не копируются. Копия видна только в своём аккаунте, не во всех заметках сразу.")
        case .reminders: String(localized: "Списки-копии скрыты, чтобы ничего не звонило дважды. Показать их можно в списках напоминаний.")
        default: String(localized: "Календари-копии скрыты, чтобы ничего не звонило дважды. Приглашённых в копии на сервере нет, иначе он позвал бы их ещё раз.")
        }
        return String(localized: "Новое добавляется само, изменённое обновляется, удалённое остаётся в копии. Достаточно включить на одном устройстве.") + "\n\n" + more
    }
}

/// From here to there, at a glance.
private struct CopyRoute: View {
    let copy: any AccountCopying

    var body: some View {
        let from = copy.sources.first { $0.id == copy.from }, to = copy.targets.filter { copy.to.contains($0.id) }
        HStack(alignment: .top, spacing: 0) {
            end(from.map { [$0] } ?? [], from?.name ?? "–")
            Image(systemName: "arrow.right")
                .font(.title3.weight(.semibold))
                .foregroundStyle(to.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                .symbolEffect(.pulse, isActive: !copy.working.isEmpty && !Motion.reduces)
                .frame(width: 44, height: 56)
            end(to, to.isEmpty ? String(localized: "Не выбрано") : to.count == 1 ? to[0].name : String(localized: "Аккаунтов: \(to.count)"))
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private func end(_ places: [CopyPlace], _ name: String) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: -14) {
                if places.isEmpty {
                    Circle().strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1.5, dash: [4, 4])).frame(width: 56, height: 56)
                }
                ForEach(Array(places.prefix(3))) { p in
                    CopyPlaceIcon(place: p, side: 56).transition(Motion.reduces ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                }
            }
            Text(name).font(.subheadline.weight(.medium)).foregroundStyle(places.isEmpty ? .secondary : .primary)
                .multilineTextAlignment(.center).lineLimit(2).contentTransition(.opacity)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Round, in its colour: the app's own space, Apple's app, a mailbox.
struct CopyPlaceIcon: View {
    let place: CopyPlace
    var side: CGFloat = 32

    var body: some View {
        let (symbol, tint): (String, Color) = switch place.kind {
        case .own: ("macbook.and.iphone", .blue)
        case .apple: ("person.crop.circle.fill", .gray)
        case .mailbox: ("at", .indigo)
        }
        Image(systemName: symbol)
            .font(.system(size: side * 0.42, weight: .semibold)).foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(tint.gradient, in: Circle())
            .overlay { Circle().strokeBorder(.background, lineWidth: side > 40 ? 2 : 0) }
            .accessibilityHidden(true)
    }
}

private struct CopyPlaceLabel: View {
    let place: CopyPlace
    let use: MailboxUse

    var body: some View {
        HStack(spacing: 12) {
            CopyPlaceIcon(place: place)
            VStack(alignment: .leading, spacing: 2) {
                Text(place.name).foregroundStyle(.primary)
                if case let about = place.about(use), !about.isEmpty { Text(about).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }
}

/// One account it may go to, with its switch and how far it is.
private struct CopyTargetRow: View {
    let copy: any AccountCopying
    let place: CopyPlace

    var body: some View {
        let on = copy.to.contains(place.id), busy = copy.working.contains(place.id), count = copy.count(place.id)
        Toggle(isOn: Binding(get: { on || busy }, set: { to in Haptics.play(.selection); Task { await copy.set(place.id, to) } })) {
            HStack(spacing: 12) {
                CopyPlaceIcon(place: place).grayscale(place.never == nil ? 0 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name).foregroundStyle(place.never == nil ? .primary : .secondary)
                    Group {
                        if let why = place.never { Text(why) }
                        else if let why = copy.problem[place.id] { Text(why).foregroundStyle(.red) }
                        else if on, let count, count.total > 0 { Text("Скопировано \(count.there) из \(count.total)").contentTransition(.numericText()) }
                        else if case let about = place.about(copy.use), !about.isEmpty { Text(about).lineLimit(1) }
                    }
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .animation(Motion.smooth, value: count?.there)
        }
        .disabled(place.never != nil || busy && !on)
        .accessibilityIdentifier("copy.to." + (MailStore.shared.allAccounts.first { $0.id == place.id }?.email ?? place.id))
    }
}

/// Its line in the settings: what, and from where to where.
struct AccountCopyLine: View {
    let copy: any AccountCopying

    var body: some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(copy.use.copied).foregroundStyle(Color.primary)
                    Text(route).font(.caption).foregroundStyle(Color.secondary).lineLimit(1)
                }
            } icon: { Image(systemName: copy.use.symbol) }
            Spacer(minLength: 8)
            if !copy.working.isEmpty { ProgressView().controlSize(.small) }
            else if copy.to.contains(where: { copy.problem[$0] != nil }) { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            else if !copy.to.isEmpty { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        }
        .contentShape(Rectangle())
        .grows("copy|\(copy.use)")
    }

    private var route: String {
        let to = copy.targets.filter { copy.to.contains($0.id) }.map(\.name)
        guard !to.isEmpty, let from = copy.sources.first(where: { $0.id == copy.from }) else { return String(localized: "Выключено") }
        return from.name + " → " + to.joined(separator: ", ")
    }
}
