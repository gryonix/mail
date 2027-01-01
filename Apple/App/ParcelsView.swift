import SwiftUI

/// "Parcels" among the Favourites: what is on its way by the letters of every mailbox, one line for each parcel. What
/// has come leaves by itself.
struct ParcelsView: View {
    var folderStyle = false
    @Environment(MailStore.self) private var store
    @Environment(\.listOwnsDetail) private var ownsDetail
    @State private var looking = false
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    @State private var chosen: String?
    #endif

    private var items: [ParcelItem] {
        #if os(macOS)
        let words = store.searchText.lowercased().split(separator: " ")
        return store.parcels.filter { i in words.allSatisfy { [i.parcel.item, i.parcel.shop, i.parcel.carrier ?? "", i.parcel.number ?? ""].joined(separator: " ").lowercased().contains($0) } }
        #else
        store.parcels
        #endif
    }

    var body: some View {
        list
            .listStyle(.inset)
            .overlay {
                if items.isEmpty {
                    if looking || !store.upcomingRead { ProgressView() } else {
                        ContentUnavailableView("Посылок в пути нет", systemImage: "shippingbox", description: Text("Посылки из писем появляются здесь сами и уходят, когда доставлены."))
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    #if os(macOS)
                    MacListHeader(name: Favourites.title(of: .parcels), subtitle: subtitle)
                    #endif
                    FocusNote(kind: .mailboxes, stands: true)
                }
            }
            .toolbar { tools }
            #if os(iOS)
            .modifier(ListTitle(folderStyle: folderStyle, title: Favourites.title(of: .parcels), subtitle: subtitle))
            .modifier(TabBarAway(on: folderStyle))
            .modifier(OpensLetter(on: folderStyle && ownsDetail))
            #else
            .navigationTitle("")
            #endif
            .task(id: store.shownAccounts.map(\.id)) {
                looking = true
                defer { looking = false }
                await store.readNewLetters()
                await store.refreshUpcoming()
                await store.readParcels()
            }
    }

    private var subtitle: String { String(localized: "Посылок: \(items.count)") }

    // MARK: Rows

    @ViewBuilder
    private var rows: some View {
        let groups: [(String, [Parcel.State])] = [(String(localized: "Требуют внимания"), [.failed, .ready]), (String(localized: "Сегодня"), [.today]), (String(localized: "В пути"), [.onTheWay])]
        ForEach(groups, id: \.0) { group in
            let list = items.filter { group.1.contains($0.parcel.state) }
            if !list.isEmpty { Section(group.0) { ForEach(list) { row($0) } } }
        }
    }

    #if os(macOS)
    private var list: some View {
        List(selection: $chosen) { rows }
            .contextMenu(forSelectionType: String.self) { ids in if let i = items.first(where: { $0.id == ids.first }) { menu(i) } }
            .onChange(of: chosen) { _, id in if let i = items.first(where: { $0.id == id }) { store.selectedMessage = i.letter } }
    }
    #else
    private var list: some View { List { rows } }
    #endif

    private func row(_ i: ParcelItem) -> some View {
        HStack(spacing: 12) {
            #if os(iOS)
            Button { show(i) } label: { ParcelFace(item: i).grows(Grow.letter(i.letter)) }.buttonStyle(.plain)
            #else
            ParcelFace(item: i)
            #endif
            if let page = ParcelReader.page(i.parcel) {
                Link(destination: page) { Image(systemName: "location.circle").font(.title2).frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Отследить")
                    .help("Отследить")
            }
        }
        #if os(iOS)
        .contextMenu { menu(i) }
        .swipeActions(edge: .trailing) { Button("Получено", systemImage: "checkmark") { done(i) }.tint(.green) }
        #endif
    }

    @ViewBuilder
    private func menu(_ i: ParcelItem) -> some View {
        Button("Показать письмо", systemImage: "envelope") { show(i) }
        if let page = ParcelReader.page(i.parcel) { Link(destination: page) { Label("Отследить", systemImage: "location.circle") } }
        if let n = i.parcel.number { Button("Скопировать номер", systemImage: "doc.on.doc") { Self.copy(n) } }
        Divider()
        Button("Получено", systemImage: "checkmark") { done(i) }
    }

    private static func copy(_ s: String) {
        #if os(iOS)
        UIPasteboard.general.string = s
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #endif
        Haptics.play(.success)
    }

    private func show(_ i: ParcelItem) {
        Haptics.play(.selection)
        store.selectedMessage = i.letter
    }

    private func done(_ i: ParcelItem) {
        Haptics.play(.success)
        Parcels.hide(i)
        Motion.run(Motion.smooth) { store.parcels.removeAll { $0.id == i.id } }
    }

    @ToolbarContentBuilder
    private var tools: some ToolbarContent {
        #if os(iOS)
        if !folderStyle { ToolbarItem { MailboxChooser() } }
        #else
        if sectionShown {
            ToolbarItem { MailboxChooser() }
            ToolbarItem {
                Button { store.compose() } label: { Label("Новое письмо", systemImage: "square.and.pencil") }.help("Новое письмо")
            }
        }
        #endif
    }
}

/// What is coming, from whom, and how far it is.
struct ParcelFace: View {
    let item: ParcelItem

    private var p: Parcel { item.parcel }
    private var symbol: String { switch p.state { case .failed: "exclamationmark.triangle"; case .ready: "tray.and.arrow.down"; case .today: "truck.box"; default: "shippingbox" } }
    private var tint: Color { switch p.state { case .failed: .red; case .ready: .orange; case .today: .green; default: .blue } }
    private var name: String { p.item.isEmpty ? String(localized: "Посылка от \(p.shop)") : p.item }

    private var state: String {
        switch p.state {
        case .failed: return String(localized: "Не удалось доставить")
        case .ready: return String(localized: "Можно забрать")
        case .today:
            guard let a = p.day, let b = p.until else { return String(localized: "Доставят сегодня") }
            return String(localized: "Доставят сегодня") + ", " + (a..<b).formatted(.interval.hour().minute())
        default:
            guard let d = p.day else { return String(localized: "В пути") }
            return String(localized: "Ожидается: \(d.formatted(.dateTime.weekday(.wide).day().month(.wide)))")
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(tint).frame(width: 46, height: 46).background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline).lineLimit(2)
                Text(state).font(.subheadline)
                Text([p.item.isEmpty ? "" : p.shop, p.carrier.map { $0 == p.shop ? "" : $0 } ?? "", p.number ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
