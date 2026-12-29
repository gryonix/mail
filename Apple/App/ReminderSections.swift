import SwiftUI

/// "Manage Sections" of a list, all in one place: a new one, their names, their order (dragged by the
/// handle), and taking one away. The reminders of a section that goes stay in the list.
struct ReminderSectionsSheet: View {
    let listKey: String
    var columns = false
    @Environment(\.dismiss) private var dismiss
    @State private var extras = ReminderExtras.shared
    @State private var newTitle = ""
    @FocusState private var typingNew: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(extras.sections(listKey)) { section in
                        SectionNameField(title: section.title) { extras.renameSection(listKey, section.id, title: $0) }
                    }
                    .onMove { from, to in extras.moveSections(listKey, from: from, to: to) }
                    .onDelete { offsets in
                        let going = offsets.map { extras.sections(listKey)[$0].id }
                        withAnimation { going.forEach { extras.deleteSection(listKey, $0) } }
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle.fill").foregroundStyle(.green).font(.title3)
                        TextField("Новый раздел", text: $newTitle)
                            .focused($typingNew)
                            .submitLabel(.done)
                            .onSubmit { if add() { typingNew = true } }
                    }
                    .moveDisabled(true)
                    .deleteDisabled(true)
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
            .navigationTitle(columns ? "Управление колонками" : "Управление разделами")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { add(); dismiss() }.accessibilityLabel("Готово")
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 380, minHeight: 360)
        #endif
    }

    @discardableResult private func add() -> Bool {
        let title = newTitle.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return false }
        withAnimation { _ = extras.addSection(listKey, title: title) }
        newTitle = ""
        return true
    }
}

/// The name of a section, changed where it stands; left empty, it keeps the one it had.
private struct SectionNameField: View {
    let title: String
    let rename: (String) -> Void
    @State private var text = ""
    @FocusState private var typing: Bool

    var body: some View {
        TextField("Название", text: $text)
            .focused($typing)
            .submitLabel(.done)
            .onSubmit(keep)
            .onAppear { text = title }
            .onChange(of: title) { _, now in text = now }
            .onChange(of: typing) { _, on in if !on { keep() } }
            .onDisappear(perform: keep)
    }

    private func keep() {
        let name = text.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { text = title } else if name != title { rename(name) }
    }
}
