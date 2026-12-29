import SwiftUI

/// The small "i" beside a heading or a row: what it is about, for whoever asks. The page itself stays short
/// (as in gryonixNexus).
struct InfoNote: View {
    let title: String
    let text: String
    @State private var showing = false

    var body: some View {
        Button { Haptics.play(.tap); showing = true } label: {
            Image(systemName: "info.circle").font(.body).foregroundStyle(.secondary).contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Подробнее") + Text(verbatim: ": " + title))
        #if os(macOS)
        .popover(isPresented: $showing, arrowEdge: .trailing) { words.padding(16).frame(width: 340) }
        #else
        .sheet(isPresented: $showing) {
            NavigationStack {
                ScrollView { words.padding(20) }
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { showing = false } } }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        #endif
    }

    private var words: some View {
        Text(text).font(.callout).textCase(nil).foregroundStyle(.primary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The heading of a group, with its "i" at the end.
struct InfoHeader: View {
    let title: String
    let note: String

    init(_ title: String, note: String = "") { self.title = title; self.note = note }

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
            Spacer(minLength: 8)
            if !note.isEmpty { InfoNote(title: title, text: note) }
        }
    }
}
