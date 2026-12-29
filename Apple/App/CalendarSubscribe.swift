import SwiftUI

/// Calendars read from a link: any address that gives a calendar (`webcal://`
/// or `https://`), and the public holidays of a country. They are read-only,
/// kept in the app and refreshed by it.
struct SubscribeSheet: View {
    let model: CalendarStore
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var have: Set<String> = []

    /// Public holiday calendars by country: the region and the name Google's
    /// public feed gives it.
    private static let holidays: [(region: String, feed: String)] = [
        ("AT", "en.austrian"), ("AU", "en.australian"), ("BE", "en.be"), ("BG", "en.bulgarian"), ("BR", "en.brazilian"),
        ("BY", "en.by"), ("CA", "en.canadian"), ("CH", "en.ch"), ("CN", "en.china"), ("CZ", "en.czech"),
        ("DE", "en.german"), ("DK", "en.danish"), ("EE", "en.ee"), ("ES", "en.spain"), ("FI", "en.finnish"),
        ("FR", "en.french"), ("GB", "en.uk"), ("GE", "en.ge"), ("GR", "en.greek"), ("HR", "en.croatian"),
        ("HU", "en.hungarian"), ("IE", "en.irish"), ("IN", "en.indian"), ("IT", "en.italian"), ("JP", "en.japanese"),
        ("KZ", "en.kz"), ("LT", "en.lithuanian"), ("LV", "en.latvian"), ("MT", "en.mt"), ("NL", "en.dutch"),
        ("NO", "en.norwegian"), ("PL", "en.polish"), ("PT", "en.portuguese"), ("RO", "en.romanian"), ("RU", "ru.russian"),
        ("SE", "en.swedish"), ("SI", "en.slovenian"), ("SK", "en.slovak"), ("TR", "en.turkish"), ("UA", "en.ukrainian"),
        ("US", "en.usa"),
    ]

    private struct Country: Identifiable {
        let id: String
        let name: String
        let url: String
        var title: String { "\(String(localized: "Праздники")): \(name)" }
    }

    private var countries: [Country] {
        Self.holidays.map { h in
            Country(id: h.region, name: Locale.current.localizedString(forRegionCode: h.region) ?? h.region,
                    url: "https://calendar.google.com/calendar/ical/\(h.feed)%23holiday%40group.v.calendar.google.com/public/basic.ics")
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Адрес календаря", text: $address)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    Button("Подписаться") { subscribe(address, name: "") }
                        .disabled(busy || address.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text("Календарь по ссылке только для чтения и обновляется сам. Например, расписание команды.")
                }
                if let problem {
                    Section { Text(problem).foregroundStyle(.red) }
                }
                Section("Праздники") {
                    ForEach(countries) { c in
                        Button {
                            subscribe(c.url, name: c.title)
                        } label: {
                            HStack {
                                Text(c.name).foregroundStyle(.primary)
                                Spacer()
                                if have.contains(c.title) { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(busy || have.contains(c.title))
                    }
                }
            }
            .navigationTitle("Подписаться на календарь")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Закрыть") }
                }
            }
            .overlay { if busy { ProgressView().controlSize(.large) } }
            .task { have = model.subscriptionNames() }
        }
    }

    private func subscribe(_ url: String, name: String) {
        busy = true
        problem = nil
        Task {
            if let message = await model.subscribe(url: url, name: name) {
                problem = message
            } else {
                have = model.subscriptionNames()
                if name.isEmpty { dismiss() }
            }
            busy = false
        }
    }
}
