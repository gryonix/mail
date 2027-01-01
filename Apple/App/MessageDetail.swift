import SwiftUI

/// The page of a letter. A letter that is part of a conversation shows all of it: question and answer one
/// under another, the newest on top, whichever folder each is kept in, as in Apple Mail. At first the
/// newest is whole on the iPhone and iPad and older ones that are read are one line; on the Mac all are whole.
/// Any of them can be opened and folded. No letter repeats the ones it answers.
struct MessageDetail: View {
    @Environment(MailStore.self) private var store
    @Environment(\.growWindow) private var growWindow
    @AppStorage("collapseReadInThreads") private var collapseRead = true
    @AppStorage("threadNewestFirst") private var newestFirst = true
    let message: MessageHeader

    /// This page among others of the same letter (`MailStore.detailPage`).
    @State private var page = UUID()
    /// The conversation, newest first; empty until it is read.
    @State private var letters: [MessageHeader] = []
    /// The letters the person opened, and those that were unread. `isOpen` says what is shown whole.
    @State private var open: Set<String> = []
    /// Those the person folded.
    @State private var folded: Set<String> = []
    /// The person moved the page: it is not moved for them any more.
    @State private var touched = false
    #if os(macOS)
    @Environment(\.sectionShown) private var sectionShown
    #endif
    #if os(iOS)
    /// How much of the bottom edge the bar with Delete, Move and Reply takes.
    @State private var barRoom: CGFloat = 0
    #endif
    /// Room at the page's end: scrolled all the way, its last lines stand above the bar.
    private var endRoom: CGFloat {
        #if os(iOS)
        barRoom > 0 ? barRoom + 12 : 0
        #else
        0
        #endif
    }

    /// The whole conversation, when the letter is not alone.
    private var thread: MessageThread? {
        guard letters.count > 1, let newest = letters.first, let oldest = letters.last else { return nil }
        return MessageThread(
            id: store.threads.first { $0.messages.contains { $0.isSame(as: message) } }?.id ?? oldest.messageId,
            subject: oldest.subject, participants: [], count: UInt32(letters.count), unread: UInt32(letters.count { !$0.seen }),
            flagged: letters.contains(where: \.flagged), hasAttachments: letters.contains(where: \.hasAttachments),
            dateUnix: newest.dateUnix, preview: newest.preview, messages: letters)
    }

    /// The letter the bar answers and marks: the newest one somebody else wrote.
    private var target: MessageHeader { thread.map { MailStore.face(of: $0, own: store.ownAddresses) } ?? message }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                if letters.count > 1 {
                    conversation
                } else if !letters.isEmpty {
                    LetterView(message: message, endRoom: endRoom)
                }
            }
            .onScrollPhaseChange { _, phase in if phase == .interacting { touched = true } }
            .modifier(KeepsLetterPlace(letter: message.key, top: letters.first?.key, touched: $touched))
            .task(id: "\(message.key)|\(store.cacheTick)") { await read(reader) }
        }
        #if os(iOS)
        .background { if letters.count > 1 { Color(uiColor: .systemGroupedBackground).ignoresSafeArea() } }
        // To the very bottom edge: the bar floats over the letter, nothing is
        // left under it but the letter itself.
        .ignoresSafeArea(.container, edges: .bottom)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { barRoom = $0 }
        #endif
        #if os(macOS)
        .toolbar { if sectionShown { toolbar } }
        #else
        .toolbar { toolbar }
        #endif
        #if os(iOS)
        .modifier(TabBarAway())
        // The bar floats over the letter, as in Apple Mail: no panel behind the icons.
        .toolbarBackground(.hidden, for: .bottomBar)
        #endif
        .handoff(message: message)
        .onAppear { (store.detailOnScreen, store.detailPage) = (message, page) }
        .onChange(of: message) { _, now in
            (store.detailOnScreen, store.detailPage) = (now, page)
            if !letters.contains(where: { $0.isSame(as: now) }) { letters = []; open = []; folded = []; touched = false }
        }
        .onDisappear { if store.detailPage == page { store.detailOnScreen = nil } }
    }

    // MARK: The conversation

    private func isOpen(_ letter: MessageHeader) -> Bool {
        if folded.contains(letter.key) { return false }
        #if os(macOS)
        return true
        #else
        return letter.key == letters.first?.key || open.contains(letter.key)
        #endif
    }

    private func setOpen(_ letter: MessageHeader, _ on: Bool) {
        withAnimation(Motion.smooth) {
            if on { folded.remove(letter.key); open.insert(letter.key) } else { folded.insert(letter.key); open.remove(letter.key) }
        }
    }

    /// Reads the conversation, and again whenever new letters came or some went.
    private func read(_ reader: ScrollViewProxy) async {
        let found = await store.conversation(of: message)
        guard !Task.isCancelled else { return }
        let known = Set(letters.map(\.key))
        let first = known.isDisjoint(with: found.map(\.key))
        if first {
            open = Set(found.filter { !$0.seen }.map(\.key) + [message.key] + found.prefix(1).map(\.key))
            // Each whole letter is a web page of its own: not dozens at once.
            if !collapseRead { open.formUnion(found.prefix(10).map(\.key)) }
            letters = found
            // Where it was read to comes before where the letter stands on the page.
            if MailPlaces.letter(message.key)?.top != found.first?.key { await bringIntoView(found, reader) }
        } else if letters != found {
            // The one that was on top stays open when a newer one comes above it.
            open.formUnion(found.filter { !$0.seen && !known.contains($0.key) }.map(\.key) + letters.prefix(1).map(\.key))
            withAnimation(Motion.smooth) { letters = found }
        }
    }

    /// The letter that was asked for, when it does not stand on top. The ones above it are still growing
    /// as they load, so the page is put right a few times.
    private func bringIntoView(_ found: [MessageHeader], _ reader: ScrollViewProxy) async {
        guard found.count > 1 else { return }
        var goal = message
        if !newestFirst, message.isSame(as: found[0]) { goal = found.last { !$0.seen } ?? message }
        guard goal.key != (newestFirst ? found.first : found.last)?.key else { return }
        for wait in [60, 300, 700] {
            try? await Task.sleep(for: .milliseconds(wait))
            guard !Task.isCancelled, !touched else { return }
            reader.scrollTo(goal.key, anchor: .top)
        }
    }

    private var conversation: some View {
        let subject = letters.last?.subject ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(subject.isEmpty ? "(без темы)" : subject)
                    .font(.title2.weight(.bold))
                    .textSelection(.enabled)
                Text("Писем в переписке: \(letters.count)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ConversationSummary(letters: letters)
                    .padding(.top, 6)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
            // A long one is built as it is scrolled to: every whole letter is a web page of its own.
            if letters.count > 12 { LazyVStack(alignment: .leading, spacing: 10) { cards(subject) } } else { cards(subject) }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, max(endRoom, 16))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cards(_ subject: String) -> some View {
        ForEach(newestFirst ? letters : letters.reversed(), id: \.key) { letter in
            card(letter, subject: subject).id(letter.key)
        }
    }

    private func card(_ letter: MessageHeader, subject: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let place = place(of: letter) {
                Label(place.displayName, systemImage: place.role == .sent ? "paperplane" : place.role == .archive ? "archivebox" : "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
            }
            if isOpen(letter) {
                LetterView(message: letter, inConversation: true, commonSubject: subject,
                           close: { setOpen(letter, false) }, menu: { AnyView(menu(for: letter)) })
            } else {
                CollapsedLetter(message: letter) { setOpen(letter, true) }
                    .task { await fetchPreview(of: letter) }
            }
        }
        .background(Self.cardColor)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.separator.opacity(0.5), lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("letter-card")
    }

    private static var cardColor: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    /// The folder of a letter that is not where the conversation was opened: "Sent" over an own answer.
    private func place(of letter: MessageHeader) -> MailboxInfo? {
        guard let box = store.folders(of: letter.accountId).first(where: { $0.name == letter.mailbox }), box.role != .inbox else { return nil }
        return box
    }

    /// A letter whose text was never read has no words to show in its line yet.
    private func fetchPreview(of letter: MessageHeader) async {
        guard letter.preview.isEmpty,
              (try? await store.engine.messageBody(accountId: letter.accountId, mailbox: letter.mailbox, uid: letter.uid)) != nil,
              let now = (try? store.engine.cachedMessage(accountId: letter.accountId, mailbox: letter.mailbox, uid: letter.uid)) ?? nil,
              let i = letters.firstIndex(where: { $0.key == letter.key }) else { return }
        letters[i] = now
    }

    // MARK: What can be done

    private func act(_ work: @escaping () async -> Void) { Task { await work() } }

    private func delete() { if let thread { store.requestDelete(thread) } else { store.requestDelete(message) } }
    private func archive() { Task { if let thread { await store.archiveThread(thread) } else { await store.archive(message) } } }
    private func junk() { Task { if let thread { await store.junkThread(thread) } else { await store.markJunk(message) } } }

    @ViewBuilder private var moveMenu: some View {
        let moving = thread.map(store.movable) ?? [message]
        ForEach(store.moveTargets(for: moving)) { place in
            Button(place.title) { Task { if let thread { await store.moveThread(thread, to: place) } else { await store.move([message], to: place) } } }
        }
        if store.accounts.count > 1 {
            Divider()
            Button("В другой ящик…", systemImage: "arrow.left.arrow.right") { store.transferring = TransferRequest(messages: moving) }
        }
    }

    /// One letter of a conversation: everything the bar does with all of them.
    @ViewBuilder private func menu(for letter: MessageHeader) -> some View {
        Button { Task { await store.compose(.reply, to: letter) } } label: { Label("Ответить", systemImage: "arrowshape.turn.up.left") }
        Button { Task { await store.compose(.replyAll, to: letter) } } label: { Label("Ответить всем", systemImage: "arrowshape.turn.up.left.2") }
        Button { Task { await store.compose(.forward, to: letter) } } label: { Label("Переслать", systemImage: "arrowshape.turn.up.right") }
        Divider()
        Button { act { await store.toggleFlag(letter) } } label: {
            Label(letter.flagged ? "Снять флажок" : "Флажок", systemImage: letter.flagged ? "flag.slash" : "flag")
        }
        Button { act { await store.toggleUnread(letter) } } label: {
            Label(letter.seen ? "Отметить непрочитанным" : "Отметить прочитанным", systemImage: letter.seen ? "envelope.badge" : "envelope.open")
        }
        SnoozeMenu([letter])
        LetterReminderButton(letter: letter)
        LetterNoteButton(letter: letter)
        AnswerWaitMenu(letter: letter)
        NoAnswerButton(letters: [letter])
        Menu("Переместить") {
            ForEach(store.moveTargets(for: [letter])) { place in
                Button(place.title) {
                    store.stay(in: letters, without: letter)
                    act { await store.move([letter], to: place) }
                }
            }
        }
        Divider()
        LetterPrintButtons(letter: letter)
        Divider()
        Button { setOpen(letter, false) } label: { Label("Свернуть", systemImage: "chevron.up") }
        Button(role: .destructive) { store.requestDelete(letter, from: letters) } label: { Label("Удалить", systemImage: "trash") }
    }

    #if os(macOS)
    /// The Mac's toolbar as Apple Mail lays it out: answer, file away, move, flag.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { Task { await store.compose(.reply, to: target) } } label: {
                Label("Ответить", systemImage: "arrowshape.turn.up.left")
            }
            .help("Ответить")
            Button { Task { await store.compose(.replyAll, to: target) } } label: {
                Label("Ответить всем", systemImage: "arrowshape.turn.up.left.2")
            }
            .help("Ответить всем")
            Button { Task { await store.compose(.forward, to: target) } } label: {
                Label("Переслать", systemImage: "arrowshape.turn.up.right")
            }
            .help("Переслать")
        }
        ToolbarItemGroup {
            Button { archive() } label: {
                Label("В архив", systemImage: "archivebox")
            }
            .help("В архив")
            Button(role: .destructive) { delete() } label: {
                Label("Удалить", systemImage: "trash")
            }
            .help("Удалить")
            Button { junk() } label: {
                Label("В спам", systemImage: "xmark.bin")
            }
            .help("В спам")
        }
        ToolbarItem {
            Menu {
                moveMenu
            } label: {
                Label("Переместить", systemImage: "folder")
            }
            .help("Переместить")
        }
        ToolbarItem {
            Menu {
                Button { act { await store.toggleFlag(target) } } label: {
                    Label(target.flagged ? "Снять флажок" : "Флажок", systemImage: target.flagged ? "flag.slash" : "flag")
                }
                Button { act { await store.toggleUnread(target) } } label: {
                    Label(target.seen ? "Отметить непрочитанным" : "Отметить прочитанным", systemImage: target.seen ? "envelope.badge" : "envelope.open")
                }
                SnoozeMenu(thread?.messages ?? [message])
                LetterReminderButton(letter: target)
                LetterNoteButton(letter: target)
                AnswerWaitMenu(letter: target)
                NoAnswerButton(letters: thread?.messages ?? [target])
                VIPButton(address: target.fromAddr)
                Divider()
                if Blocklist.contains(target.fromAddr) {
                    Button { store.unblock(target.fromAddr) } label: {
                        Label("Разблокировать отправителя", systemImage: "hand.raised.slash")
                    }
                } else {
                    Button(role: .destructive) { Task { await store.blockSender(of: target) } } label: {
                        Label("Заблокировать отправителя", systemImage: "hand.raised")
                    }
                }
            } label: {
                Label("Флажок", systemImage: target.flagged ? "flag.fill" : "flag")
            }
            .foregroundStyle(target.flagged ? .orange : .primary)
            .help("Флажок")
        }
    }
    #else
    /// The phone's letter screen as Apple Mail draws it: previous and next at the top,
    /// the actions in a bar at the bottom, new message on its own at the right.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { store.openAdjacent(to: message, by: -1) } label: {
                Label("Предыдущее письмо", systemImage: "chevron.up")
            }
            .disabled(!store.hasAdjacent(to: message, by: -1))
            Button { store.openAdjacent(to: message, by: 1) } label: {
                Label("Следующее письмо", systemImage: "chevron.down")
            }
            .disabled(!store.hasAdjacent(to: message, by: 1))
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Button(role: .destructive) { delete() } label: {
                Label("Удалить", systemImage: "trash")
            }
            // Without glass the four stand spread over the bar, as in Mail of iOS 18.
            if !Newer.system { Spacer() }
            Menu {
                Button { archive() } label: {
                    Label("В архив", systemImage: "archivebox")
                }
                Button { junk() } label: {
                    Label("В спам", systemImage: "xmark.bin")
                }
                Menu("Переместить") {
                    moveMenu
                }
                Divider()
                Button { act { await store.toggleFlag(target) } } label: {
                    Label(target.flagged ? "Снять флажок" : "Флажок", systemImage: target.flagged ? "flag.slash" : "flag")
                }
                Button { act { await store.toggleUnread(target) } } label: {
                    Label(target.seen ? "Отметить непрочитанным" : "Отметить прочитанным", systemImage: target.seen ? "envelope.badge" : "envelope.open")
                }
                SnoozeMenu(thread?.messages ?? [message])
                LetterReminderButton(letter: target)
                LetterNoteButton(letter: target)
                AnswerWaitMenu(letter: target)
                NoAnswerButton(letters: thread?.messages ?? [target])
                VIPButton(address: target.fromAddr)
                if Blocklist.contains(target.fromAddr) {
                    Button { store.unblock(target.fromAddr) } label: {
                        Label("Разблокировать отправителя", systemImage: "hand.raised.slash")
                    }
                } else {
                    Button(role: .destructive) { Task { await store.blockSender(of: target) } } label: {
                        Label("Заблокировать отправителя", systemImage: "hand.raised")
                    }
                }
            } label: {
                Label("Переместить", systemImage: "folder")
            }
            if !Newer.system { Spacer() }
        }
        ToolbarItem(placement: .bottomBar) {
            Menu {
                Button { Grow.touch("compose.reply"); Task { await store.compose(.reply, to: target) } } label: {
                    Label("Ответить", systemImage: "arrowshape.turn.up.left")
                }
                Button { Grow.touch("compose.reply"); Task { await store.compose(.replyAll, to: target) } } label: {
                    Label("Ответить всем", systemImage: "arrowshape.turn.up.left.2")
                }
                Button { Grow.touch("compose.reply"); Task { await store.compose(.forward, to: target) } } label: {
                    Label("Переслать", systemImage: "arrowshape.turn.up.right")
                }
                Divider()
                LetterPrintButtons(letter: target)
            } label: {
                Label("Ответить", systemImage: "arrowshape.turn.up.left")
            } primaryAction: {
                Grow.touch("compose.reply")
                Task { await store.compose(.reply, to: target) }
            }
        }
        .growsButton("compose.reply", growWindow)
        if !Newer.system { ToolbarItem(placement: .bottomBar) { Spacer() } }
        ToolbarItem(placement: .bottomBar) {
            Button { Grow.touch("compose.letter"); store.compose() } label: {
                Label("Новое письмо", systemImage: "square.and.pencil")
            }
        }
        .growsButton("compose.letter", growWindow)
    }
    #endif
}

/// A read letter of a conversation: who, when, and its first words. A tap opens it.
private struct CollapsedLetter: View {
    @AppStorage("showContactPhotos") private var showContactPhotos = true
    let message: MessageHeader
    let open: () -> Void

    /// Its own first words, on as many lines as they need: the letters it quotes stand on the page already.
    private var firstWords: String {
        (textWithoutQuote(subject: message.subject, text: message.preview) ?? message.preview)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 10) {
                if showContactPhotos {
                    AvatarCluster(people: [AvatarCluster.Person(address: message.fromAddr, name: message.fromName)], size: 36)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if !message.seen { Circle().fill(Color.accentColor).frame(width: 8, height: 8) }
                        Text(message.fromName.isEmpty ? message.fromAddr : message.fromName).font(.headline).lineLimit(1)
                        Spacer(minLength: 4)
                        if message.hasAttachments { Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary) }
                        if message.flagged { Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange) }
                        Text(MailFormat.headerDate(message.dateUnix)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(firstWords.isEmpty ? " " : firstWords)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Показать подробности"))
    }
}
