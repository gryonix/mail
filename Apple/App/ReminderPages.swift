import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The page of whatever is open in Reminders: a list, a smart list, or "Recently Deleted".
struct ReminderPage: View {
    let target: ReminderTarget
    let editList: (ReminderListEditing) -> Void

    var body: some View {
        switch target {
        case .deleted: RecentlyDeletedPage()
        default: ReminderListPage(target: target, editList: editList)
        }
    }
}

/// "Recently Deleted", as in Apple's Reminders: what was deleted in the last 30 days, to put back
/// into its list or to delete for good.
struct RecentlyDeletedPage: View {
    @State private var extras = ReminderExtras.shared
    @State private var model = RemindersStore.shared
    @State private var confirmAll = false
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #else
    private let sectionShown = true
    #endif

    var body: some View {
        List {
            Text("Недавно удалённые")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            Text("Напоминания хранятся здесь 30 дней, потом удаляются насовсем.")
                .font(.subheadline).foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            ForEach(extras.trash) { d in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "circle").font(.system(size: 22)).foregroundStyle(.tertiary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(d.title.isEmpty ? String(localized: "Новое напоминание") : d.title)
                        let listName = model.list(d.listKey)?.title ?? ""
                        Text([listName, String(localized: "Удалено: \(d.deletedAt.formatted(date: .abbreviated, time: .shortened))")]
                            .filter { !$0.isEmpty }.joined(separator: "  "))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .listRowBackground(Color.clear)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) { extras.dropFromTrash([d.id]) } label: { Label("Удалить", systemImage: "trash") }
                    Button { Task { await restore([d]) } } label: { Label("Восстановить", systemImage: "arrow.uturn.backward") }.tint(.blue)
                }
                .contextMenu {
                    Button { Task { await restore([d]) } } label: { Label("Восстановить", systemImage: "arrow.uturn.backward") }
                    Button(role: .destructive) { extras.dropFromTrash([d.id]) } label: { Label("Удалить насовсем", systemImage: "trash") }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if extras.trash.isEmpty {
                Text("Нет напоминаний").font(.title3).foregroundStyle(.tertiary)
            }
        }
        .toolbar {
            if sectionShown {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { Task { await restore(extras.trash) } } label: { Label("Восстановить все", systemImage: "arrow.uturn.backward") }
                        Button(role: .destructive) { confirmAll = true } label: { Label("Удалить все", systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis") }
                    .disabled(extras.trash.isEmpty)
                    .accessibilityLabel("Ещё")
                }
            }
        }
        .confirmationDialog("Удалить все напоминания насовсем?", isPresented: $confirmAll, titleVisibility: .visible) {
            Button("Удалить все", role: .destructive) { extras.dropFromTrash(Set(extras.trash.map(\.id))) }
        }
    }

    /// Writes them again into their list (or the default one when the list is gone).
    private func restore(_ items: [ReminderExtras.Deleted]) async {
        for d in items {
            guard let list = model.list(d.listKey).flatMap({ $0.writable ? $0 : nil }) ?? model.defaultList else { continue }
            var r = Reminder(accountID: list.accountID, listID: list.listID)
            r.title = d.title
            r.notes = d.notes
            r.due = d.due
            r.dueAllDay = d.dueAllDay
            r.priority = ReminderPriority(rawValue: d.priority) ?? .none
            r.rrule = d.rrule
            r.url = d.url
            if let m = await model.save(r) { model.notice = m; return }
            extras.dropFromTrash([d.id])
        }
    }
}

/// "Print" of a list: its name and its reminders with their boxes, days and notes.
@MainActor
enum ReminderPrinter {
    static func print(title: String, rows: [Reminder]) {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        var html = "<html><body style='font-family:-apple-system;font-size:13pt'><h1>\(esc(title))</h1>"
        for r in rows {
            html += "<p style='margin:8pt 0'>\(r.completed ? "◉" : "○")&nbsp; <b>\(esc(r.title))</b>"
            if !r.dueText.isEmpty { html += "<br><span style='color:#888'>&nbsp;&nbsp;&nbsp;&nbsp;\(esc(r.dueText))</span>" }
            if !r.notes.isEmpty { html += "<br><span style='color:#888'>&nbsp;&nbsp;&nbsp;&nbsp;\(esc(r.notes))</span>" }
            html += "</p>"
        }
        html += "</body></html>"
        #if os(iOS)
        let job = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = title
        info.outputType = .general
        job.printInfo = info
        job.printFormatter = UIMarkupTextPrintFormatter(markupText: html)
        job.present(animated: true)
        #else
        guard let data = html.data(using: .utf8),
              let text = NSAttributedString(html: data, documentAttributes: nil) else { return }
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 720))
        view.textStorage?.setAttributedString(text)
        NSPrintOperation(view: view).run()
        #endif
    }
}
