import SwiftUI

#if DEBUG && os(iOS)

/// Developer check (launch with GM_LIST_TEST=1): the Mail tab's arrangement —
/// title on the toolbar line, search in the bar's drawer, hidden until pulled —
/// on made-up rows, so where the list stops on open can be seen without mail.
struct ListScrollTestView: View {
    @State private var search = ""
    @State private var hidden = false

    private let rows = (1...40).map { "Отправитель \($0)" }
    /// Real companies' addresses, so the badges show their logos (and the cache can be watched).
    private let senders = ["no-reply@steampowered.com", "info@spotify.com", "news@github.com",
                           "service@paypal.de", "hello@notion.so", "noreply@apple.com"]

    var body: some View {
        TabView {
            Tab("Почта", systemImage: "tray.full") {
                NavigationStack {
                    List {
                        ForEach(Array(rows.enumerated()), id: \.element) { index, name in
                            HStack(alignment: .top, spacing: 10) {
                            AvatarCircle(address: senders[index % senders.count], name: name, diameter: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).font(.headline)
                                Text("Тема письма").font(.subheadline)
                                Text("Первая строка текста письма, и вторая строка текста").font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }
                            }
                        }
                    }
                    .listStyle(.inset)
                    .toolbarTitle("Mail")
                    .toolbar {
                        ToolbarItem { Button("A", systemImage: "tray") {} }
                        ToolbarItem { Button("B", systemImage: "arrow.up.arrow.down") {} }
                    }
                    .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Поиск в почте")
                    .hidesSearchUntilPulled(when: !hidden && ProcessInfo.processInfo.environment["GM_LIST_TEST"] != "0") { hidden = true }
                }
            }
            Tab("Ящики", systemImage: "folder") { Text("Ящики") }
        }
    }
}
#endif
