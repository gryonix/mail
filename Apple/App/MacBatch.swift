import SwiftUI

#if os(macOS)
/// Choosing several letters on the Mac, as in Apple Mail: Command- or Shift-click (or Command-A)
/// in the list, and the reading pane shows what can be done with all of them.
extension MailStore {
    /// A chosen conversation stands for all its letters.
    func lettersForBatch(_ picked: [MessageHeader]) -> [MessageHeader] {
        var out: [MessageHeader] = []
        var seen = Set<String>()
        for m in picked {
            let group = listedThread(headedBy: m).map(movable) ?? [m]
            for g in group where seen.insert("\(g.accountId)|\(g.mailbox)|\(g.uid)").inserted { out.append(g) }
        }
        return out
    }

    func clearMacSelection() { macSelection = [] }

    func batchRead() {
        let all = lettersForBatch(macSelection)
        let makeRead = all.contains { !$0.seen }
        Task {
            await undoGroup(makeRead ? String(localized: "Отметка «Прочитано»") : String(localized: "Отметка «Непрочитано»")) {
                for m in all where m.seen != makeRead { await toggleUnread(m) }
            }
        }
    }

    func batchFlag() {
        let all = lettersForBatch(macSelection)
        let set = all.contains { !$0.flagged }
        Task { await undoGroup(set ? String(localized: "Флажок") : String(localized: "Снятие флажка")) { for m in all where m.flagged != set { await toggleFlag(m) } } }
    }

    func batchMove(to target: MoveTarget) {
        let all = lettersForBatch(macSelection)
        clearMacSelection()
        Task { await move(all, to: target) }
    }

    func batchArchive() {
        let all = lettersForBatch(macSelection)
        clearMacSelection()
        Task { await undoGroup(String(localized: "Архивирование")) { for m in all { await archive(m) } } }
    }

    func requestBatchDelete() {
        if Prefs.askBeforeDeleting { askBatchDelete = true } else { batchDelete() }
    }

    func batchDelete() {
        let all = lettersForBatch(macSelection)
        clearMacSelection()
        Task { await undoGroup(String(localized: "Удаление")) { for m in all { await delete(m) } } }
    }
}

/// The reading pane while several letters are chosen.
struct MacBatchPane: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        let letters = store.lettersForBatch(store.macSelection)
        VStack(spacing: 18) {
            Image(systemName: "envelope.stack")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(.secondary)
            Text("Выбрано писем: \(letters.count)")
                .font(.title2.weight(.semibold))
            HStack(spacing: 10) {
                Button { store.batchRead() } label: { Label(letters.contains { !$0.seen } ? "Прочитано" : "Непрочитано", systemImage: "envelope.open") }
                Button { store.batchFlag() } label: { Label("Флажок", systemImage: "flag") }
                Button { store.batchArchive() } label: { Label("Архив", systemImage: "archivebox") }
                Menu {
                    ForEach(store.moveTargets(for: letters)) { target in
                        Button(target.title) { store.batchMove(to: target) }
                    }
                    if store.accounts.count > 1 {
                        Divider()
                        Button("В другой ящик…", systemImage: "arrow.left.arrow.right") {
                            let all = letters
                            store.clearMacSelection()
                            store.transferring = TransferRequest(messages: all)
                        }
                    }
                } label: { Label("Переместить", systemImage: "folder") }
                    .menuStyle(.button)
                Button(role: .destructive) { store.requestBatchDelete() } label: { Label("Удалить", systemImage: "trash") }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            Button("Снять выбор") { store.clearMacSelection() }
                .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .confirmationDialog("Удалить письма: \(letters.count)?", isPresented: Binding(get: { store.askBatchDelete }, set: { store.askBatchDelete = $0 }), titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { store.batchDelete() }
        }
    }
}
#endif
