import SwiftUI

/// How mail arrives for every mailbox that has no way of its own.
struct CommonDelivery: Codable, Hashable {
    var push = false
    var detail = DeliveryDetail.wake
    var island = false
    var islandOnly = false

    var delivery: AccountDelivery { AccountDelivery(push: push, detail: detail) }
}

extension AccountDelivery {
    /// The levels at which the relay reads who wrote and what about: only then can the island show it.
    var showsSender: Bool { push && (detail == .sender || detail == .full) }
    func same(as other: Self) -> Bool { push == other.push && (!push || detail == other.detail) }
}

extension DeliveryDetail { var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 } }

/// Every change of how mail arrives goes through here: a push that tells the server more than before is agreed to in
/// words first; going back is never asked about.
@MainActor @Observable
final class DeliveryDesk {
    static let shared = DeliveryDesk()

    struct Question: Identifiable {
        let id = UUID()
        let server: String, text: String
        let go: () -> Void
    }
    var asking: Question?
    /// Bumped by every change, also by one that was not agreed to: the controls read the kept value again.
    private(set) var tick = 0

    private static let commonKey = "deliveryCommon", followersKey = "deliveryFollowers"
    private var store: MailStore { .shared }

    // MARK: What is kept

    private(set) var common: CommonDelivery
    private(set) var followers: Set<String>

    private init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: Self.commonKey), let kept = try? JSONDecoder().decode(CommonDelivery.self, from: data) {
            common = kept
            followers = Set(d.stringArray(forKey: Self.followersKey) ?? [])
            return
        }
        // The first time: what most mailboxes have is the common way, and those are the ones that follow it.
        let ways = Dictionary(grouping: MailStore.shared.allAccounts.filter { !MailStore.shared.pushUnavailable($0.id) }.map(\.id)) { Self.kept($0) }
        let most = ways.max { ($0.value.count, $0.key.push ? 1 : 0) < ($1.value.count, $1.key.push ? 1 : 0) }
        common = most?.key ?? CommonDelivery()
        followers = Set(most?.value ?? [])
        if most != nil { save() }
    }

    private static func kept(_ id: String) -> CommonDelivery {
        let d = Delivery.get(id)
        #if os(iOS)
        return CommonDelivery(push: d.push, detail: d.push ? d.detail : .wake, island: d.showsSender && MailIsland.isOn(id), islandOnly: d.showsSender && MailIsland.onlyIsland.contains(id))
        #else
        return CommonDelivery(push: d.push, detail: d.push ? d.detail : .wake)
        #endif
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(common), forKey: Self.commonKey)
        UserDefaults.standard.set(followers.sorted(), forKey: Self.followersKey)
    }

    // MARK: Changes

    /// The common way is another one now, and with it that of all who follow it.
    func setCommon(_ now: CommonDelivery) {
        let who = store.accounts.map(\.id).filter { followers.contains($0) && !store.pushUnavailable($0) }
        ask(who, now.delivery) { [self] in
            common = now
            save()
            for id in who { put(id, now) }
            done()
        }
    }

    /// nil: as all the others.
    func set(_ id: String, _ own: AccountDelivery?) {
        ask([id], own ?? common.delivery) { [self] in
            if let own {
                followers.remove(id)
                #if os(iOS)
                put(id, CommonDelivery(push: own.push, detail: own.detail, island: MailIsland.isOn(id), islandOnly: MailIsland.onlyIsland.contains(id)))
                #else
                put(id, CommonDelivery(push: own.push, detail: own.detail))
                #endif
            } else {
                followers.insert(id)
                put(id, common)
            }
            save()
            done()
        }
    }

    #if os(iOS)
    func setIsland(_ id: String, on: Bool, only: Bool) {
        let d = Delivery.get(id)
        put(id, CommonDelivery(push: d.push, detail: d.detail, island: on, islandOnly: only))
        done()
    }
    #endif

    private func put(_ id: String, _ way: CommonDelivery) {
        Delivery.set(way.delivery, for: id)
        #if os(iOS)
        let island = way.island && way.delivery.showsSender
        MailIsland.set(id, on: island)
        MailIsland.setOnly(id, on: island && way.islandOnly)
        #endif
    }

    private func ask(_ who: [String], _ now: AccountDelivery, then go: @escaping () -> Void) {
        let server = PushRelay.serverURL
        let accounts = store.accounts.filter { who.contains($0.id) }
        // Where the provider tells of letters itself, only Microsoft may have to be asked, and the bell learns this device's address.
        let bell = accounts.filter { [.graph, .jmap].contains(PushRoute.of($0)) }
        let next = { [self] in
            go()
            guard now.push else { return }
            Task { await signIn(bell) }
        }
        let who = accounts.filter { PushRoute.of($0) == .server }.map(\.id)
        if now.push, who.isEmpty, !bell.isEmpty, !PushRelay.hasConsented(to: Bells.address) {
            asking = Question(server: Bells.address, text: PushRoute.graph.explanation, go: next)
            return
        }
        let more = now.push && who.contains { id in
            let before = Delivery.get(id)
            return !before.push || now.detail.rank > before.detail.rank || !PushRelay.hasConsented(to: server)
        }
        guard more else { return next() }
        ask(server, detail: now.detail, microsoft: who.contains { store.isOAuth($0) }, then: next)
    }

    /// Microsoft's own page, once for a mailbox that was signed in for reading over IMAP only.
    private func signIn(_ accounts: [AccountConfig]) async {
        for a in accounts where Bells.needsSignIn(a) {
            do { try await Bells.signIn(a) } catch { store.reportPush(BellProblem(account: a.email, reason: error.localizedDescription)) }
        }
        await PushRelay.sync(store: store)
        tick += 1
    }

    func ask(_ server: String, detail: DeliveryDetail, microsoft: Bool, then go: @escaping () -> Void) {
        asking = Question(server: server, text: PushRelay.warning(for: server, detail: detail, microsoft: microsoft), go: go)
    }

    func answer(_ q: Question, _ yes: Bool) {
        asking = nil
        if yes {
            PushRelay.grantConsent(to: q.server)
            q.go()
        } else { tick += 1 }
    }

    private func done() {
        tick += 1
        Haptics.play(.selection)
        #if os(iOS)
        LiveEvents.scheduleSync(after: .milliseconds(500))
        #endif
        Task {
            await PushRelay.sync(store: store)
            BackgroundMail.updateBadge(store: store)
        }
    }
}

extension View {
    /// The words a person agrees to before a server gets the password of a mailbox.
    func asksForPush() -> some View { modifier(PushQuestion()) }
}

private struct PushQuestion: ViewModifier {
    @State private var desk = DeliveryDesk.shared

    func body(content: Content) -> some View {
        content.alert(desk.asking?.server == Bells.address ? "Мгновенные уведомления" : "Push через сервер", isPresented: Binding(get: { desk.asking != nil }, set: { _ in }), presenting: desk.asking) { q in
            Button("Включить") { desk.answer(q, true) }
            Button("Не включать", role: .cancel) { desk.answer(q, false) }
        } message: { Text($0.text) }
    }
}

/// The ways mail can arrive, as one choice.
@MainActor
enum DeliveryWay: Hashable {
    case common, schedule, push(DeliveryDetail)

    init(_ d: AccountDelivery) { self = d.push ? .push(d.detail) : .schedule }

    var title: String {
        switch self {
        case .common: String(localized: "Как у всех ящиков")
        case .schedule: String(localized: "Проверка по расписанию")
        case .push(let level): level.title
        }
    }

    var symbol: String {
        switch self {
        case .common: "square.stack"
        case .schedule: "clock"
        case .push(.wake): "bolt"
        case .push(.fact): "envelope.badge"
        case .push(.sender): "person.text.rectangle"
        case .push(.full): "text.alignleft"
        }
    }

    var explanation: String {
        switch self {
        case .common: DeliveryWay(DeliveryDesk.shared.common.delivery).explanation
        case .schedule:
            #if os(macOS)
            String(localized: "Mac сам заглядывает в ящик, пока приложение запущено. Сервер не используется.")
            #else
            String(localized: "Телефон сам заглядывает в ящик по расписанию, как Apple Mail. Сервер не используется.")
            #endif
        case .push(let level): PushRelay.hasServer ? level.explanation : level.ownWords
        }
    }

    var delivery: AccountDelivery {
        switch self {
        case .common: DeliveryDesk.shared.common.delivery
        case .schedule: AccountDelivery()
        case .push(let level): AccountDelivery(push: true, detail: level)
        }
    }

    static let real: [DeliveryWay] = [.schedule] + DeliveryDetail.allCases.map(Self.push)
}

// MARK: - For all mailboxes

/// Settings → "Delivery and push": everything about how letters arrive and make themselves known, for all mailboxes at
/// once. A mailbox can go its own way, here or on its page.
struct DeliveryPage: View {
    @Environment(MailStore.self) private var store
    @State private var desk = DeliveryDesk.shared
    #if os(iOS)
    @State private var gist = MailIsland.summaryOn
    #else
    @AppStorage(MacBell.onKey) private var macBell = false
    #endif

    var body: some View {
        let _ = desk.tick
        Form {
            Section {
                let now = DeliveryWay(desk.common.delivery)
                ForEach(DeliveryWay.real, id: \.self) { way in
                    Button {
                        var c = desk.common
                        (c.push, c.detail) = (way.delivery.push, way.delivery.detail)
                        desk.setCommon(c)
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(way.title)
                                    if way == now { Text(way.explanation).font(.footnote).foregroundStyle(.secondary).transition(.opacity) }
                                }
                            } icon: { Image(systemName: way.symbol).foregroundStyle(.tint) }
                            Spacer(minLength: 8)
                            if way == now { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(way == now ? .isSelected : [])
                }
            } header: {
                InfoHeader(String(localized: "Для всех ящиков"), note: Self.about)
            }
            .animation(Motion.smooth, value: desk.common)

            #if os(macOS)
            if MacBell.possible {
                Section {
                    Toggle(isOn: $macBell) { Label("Сообщать iPhone о новых письмах", systemImage: "iphone.radiowaves.left.and.right") }
                        .onChange(of: macBell) { _, _ in MacBell.refresh(store) }
                } header: {
                    InfoHeader("iPhone", note: PushRoute.mac.explanation)
                } footer: {
                    if macBell && !ICloudSync.cloud { Text("Включите iCloud в разделе «Синхронизация»: через него Mac передаёт сообщения.") }
                }
            }
            #endif

            #if os(iOS)
            Section {
                Toggle(isOn: Binding(get: { desk.common.island && desk.common.delivery.showsSender }, set: { on in change { $0.island = on } })) {
                    Label("Новая почта на Dynamic Island", systemImage: "platter.filled.top.iphone")
                }
                .disabled(!desk.common.delivery.showsSender || !PushRelay.hasServer)
                if desk.common.island && desk.common.delivery.showsSender {
                    Toggle(isOn: Binding(get: { desk.common.islandOnly }, set: { on in change { $0.islandOnly = on } })) {
                        Label("Сначала остров, потом тихое уведомление", systemImage: "bell.slash")
                    }
                    Toggle(isOn: $gist) { Label("Краткое содержание от Apple Intelligence", systemImage: "sparkles") }
                        .onChange(of: gist) { _, on in MailIsland.summaryOn = on }
                }
            } header: {
                InfoHeader("Dynamic Island", note: String(localized: "Когда приходит письмо, Dynamic Island раскрывается сам и на несколько секунд показывает отправителя, тему и (при «Начало письма») начало текста; нажатие открывает письмо. Внимание: в отличие от обычного уведомления, эти слова идут через Apple не зашифрованными, потому что остров не умеет их расшифровывать."))
            } footer: {
                if !PushRelay.hasServer { Text("Нужен свой push-сервер: остров открывает только он.") }
                else if !desk.common.delivery.showsSender { Text("Нужен push с уровнем «Отправитель и тема» или «Начало письма».") }
            }
            #endif

            if !store.accounts.isEmpty {
                Section {
                    ForEach(store.accounts, id: \.id) { account in
                        DeliveryPicker(account: account) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.name(of: account)).lineLimit(1)
                                    if Delivery.get(account.id).push { Text(PushRoute.of(account, store).words).font(.caption).foregroundStyle(.secondary) }
                                }
                            } icon: { MailboxIcon(account: account) }
                        }
                    }
                } header: {
                    InfoHeader(String(localized: "Ящики"), note: String(localized: "Ящик идёт общим путём или своим. Кто сообщает о письмах, зависит от почты: сам почтовый сервис, ваш Mac или ваш push-сервер. Новый ящик начинает с расписания."))
                }
            }

            Section { MailSoundPicker(account: nil) } header: {
                InfoHeader(String(localized: "Звук новой почты"), note: String(localized: "Один звук для всех ящиков. Для отдельного ящика звук выбирается на его странице."))
            }
            SettingsBlocks(file: "Delivery", without: [PushRelay.urlKey])
            PushServerSection()
        }
        .formStyle(.grouped)
        .asksForPush()
    }

    #if os(iOS)
    private func change(_ how: (inout CommonDelivery) -> Void) {
        var c = desk.common
        how(&c)
        withAnimation(Motion.smooth) { desk.setCommon(c) }
    }
    #endif

    static var about: String {
        guard PushRelay.hasServer else {
            return [PushRoute.graph.explanation, PushRoute.mac.explanation].joined(separator: "\n\n")
        }
        return [String(localized: "Push: сервер следит за ящиками и сообщает этому устройству, когда приходит письмо. Чем больше показывает уведомление, тем больше сервер читает. Что бы вы ни выбрали, сервер получает пароль приложения ящика: иначе он не может в него войти."),
         String(localized: "Ограничения: если телефон долго без сети, iOS доставит только последнее уведомление; письмо, прочитанное на другом устройстве, остаётся в уведомлении; пока сервер недоступен, уведомлений нет — почта при этом всё равно догрузится при открытии приложения.")].joined(separator: "\n\n")
    }
}

/// One mailbox: as all the others, or its own way.
struct DeliveryPicker<Name: View>: View {
    @Environment(MailStore.self) private var store
    let account: AccountConfig
    @ViewBuilder let name: () -> Name
    @State private var desk = DeliveryDesk.shared

    var body: some View {
        let _ = desk.tick
        if store.pushUnavailable(account.id) {
            LabeledContent { Text(DeliveryWay.schedule.title) } label: { name() }
        } else {
            Picker(selection: Binding(
                get: { desk.followers.contains(account.id) ? .common : DeliveryWay(Delivery.get(account.id)) },
                set: { desk.set(account.id, $0 == .common ? nil : $0.delivery) })) {
                // Words alone: with the pictures the chosen one took a line of its own.
                Text(DeliveryWay.common.title).tag(DeliveryWay.common)
                Divider()
                ForEach(DeliveryWay.real, id: \.self) { Text($0.title).tag($0) }
            } label: { name() }
            .pickerStyle(.menu)
        }
    }
}

// MARK: - For one mailbox

struct MailboxDeliverySection: View {
    @Environment(MailStore.self) private var store
    let account: AccountConfig
    @State private var desk = DeliveryDesk.shared

    var body: some View {
        let _ = desk.tick
        let now = Delivery.get(account.id)
        Section {
            DeliveryPicker(account: account) { Text("Как приходит почта") }
            MailSoundPicker(account: account.id)
            #if os(iOS)
            if PushRelay.hasServer && now.showsSender && !desk.followers.contains(account.id) {
                Toggle(isOn: Binding(get: { MailIsland.isOn(account.id) }, set: { desk.setIsland(account.id, on: $0, only: MailIsland.onlyIsland.contains(account.id)) })) {
                    Label("Новая почта на Dynamic Island", systemImage: "platter.filled.top.iphone")
                }
                if MailIsland.isOn(account.id) {
                    Toggle(isOn: Binding(get: { MailIsland.onlyIsland.contains(account.id) }, set: { desk.setIsland(account.id, on: true, only: $0) })) {
                        Label("Сначала остров, потом тихое уведомление", systemImage: "bell.slash")
                    }
                }
            }
            #endif
        } header: {
            InfoHeader(String(localized: "Уведомления"), note: DeliveryPage.about)
        } footer: {
            Text(store.pushUnavailable(account.id)
                 ? String(localized: "О письмах в этом ящике некому сообщить мгновенно, поэтому доступна только проверка по расписанию.")
                 : now.push ? PushRoute.of(account, store).words + ". " + DeliveryWay(now).explanation : DeliveryWay(now).explanation)
        }
        .asksForPush()
    }
}
