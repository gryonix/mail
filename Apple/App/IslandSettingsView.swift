#if os(iOS)
import SwiftUI

/// "Dynamic Island": which calendars use it, the order of its lines, a preview drawn with the island's own
/// views, the rest of its look and a sample.
struct IslandSettingsView: View {
    @Bindable var model: CalendarStore
    @State private var master = CalendarIsland.master
    @State private var style = IslandStyle.current()
    @State private var calendars: Set<String> = []
    @State private var sampleProblem: String?

    var body: some View {
        Form {
            Section {
                IslandPreview(content: sample)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0))
            } header: {
                Text("Предпросмотр")
            }
            SettingsBlocks(file: "Calendar", only: [CalendarIsland.masterKey])
            if master { calendarsSection }
            SettingsBlocks(file: "Island")
            Section { NavigationLink { IslandOrderView(style: $style) } label: { Label("Порядок строк", systemImage: "arrow.up.arrow.down") } }
            if master { sampleSection }
        }
        .navigationTitle("Dynamic Island")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { calendars = Set(model.sources.flatMap(\.calendars).map(\.id).filter(CalendarIsland.isOn)) }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
            let now = IslandStyle.current()
            if now != style { style = now }
            master = CalendarIsland.master
        }
        .onChange(of: style) { _, new in
            guard new != IslandStyle.current() else { return }
            new.save()
            LiveEvents.restyle()
        }
    }

    /// An event the way the person's own would look.
    private var sample: IslandContent {
        IslandContent(
            title: String(localized: "Статистика и теория вероятностей"),
            place: String(localized: "Главное здание, аудитория А 2.14"),
            notes: String(localized: "Проф. Мейер, аудитория А 2.14"),
            calendar: String(localized: "Университет"), rgb: 0x3478F6,
            start: Date.now.addingTimeInterval(14 * 60), end: Date.now.addingTimeInterval(104 * 60), style: style)
    }

    // MARK: Calendars

    private var calendarsSection: some View {
        Section {
            ForEach(model.sources) { source in
                ForEach(source.calendars) { cal in
                    Toggle(isOn: binding(for: cal.id)) {
                        HStack(spacing: 10) {
                            Circle().fill(cal.color).frame(width: 12, height: 12)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(cal.title)
                                Text(source.title).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } header: {
            InfoHeader(String(localized: "Календари на острове"), note: String(localized: "Выберите календари, события которых появляются на острове. За сколько минут до начала и показывать ли остров во время события — в свойствах календаря."))
        }
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(
            get: { calendars.contains(id) },
            set: { on in
                if on { calendars.insert(id) } else { calendars.remove(id) }
                CalendarIsland.set(id, on: on)
                LiveEvents.scheduleSync(after: .seconds(1))
            })
    }

    private var sampleSection: some View {
        Section {
            Button("Показать пример") {
                Task { sampleProblem = await LiveEvents.showSample(style: style) }
            }
        } footer: {
            if let sampleProblem {
                Text(sampleProblem).foregroundStyle(.red)
            } else {
                Text("Пример появится на острове на минуту. Выйдите из приложения или заблокируйте экран, чтобы увидеть его.")
            }
        }
    }
}

/// The lines in the order the island shows them, to be dragged: a list that is always being edited.
private struct IslandOrderView: View {
    @Binding var style: IslandStyle

    var body: some View {
        List {
            Section {
                ForEach(style.order, id: \.self) { field in
                    Text(field.title).foregroundStyle(style.hidden.contains(field) ? .secondary : .primary)
                        .deleteDisabled(true)
                }
                .onMove { from, to in style.order.move(fromOffsets: from, toOffset: to) }
            } footer: {
                Text("Тяните строки, чтобы поменять порядок.")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Порядок строк")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension IslandStyle.Field {
    var title: LocalizedStringKey {
        switch self {
        case .title: "Название"
        case .time: "Время"
        case .place: "Место"
        case .notes: "Заметки"
        case .calendar: "Календарь"
        }
    }
}
#endif
