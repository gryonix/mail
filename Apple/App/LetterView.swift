import SwiftUI
import QuickLook

/// One letter: who wrote it, what is attached, and the letter itself. Alone on the page, or one of the
/// cards of a conversation.
struct LetterView: View {
    @Environment(MailStore.self) private var store
    let message: MessageHeader
    /// One of several on the page: the subject and the count stand above them all.
    var inConversation = false
    /// The conversation's subject, for a letter that has another one.
    var commonSubject = ""
    /// Room at the letter's end: scrolled all the way, its last lines stand above the bar.
    var endRoom: CGFloat = 0
    /// Folds the letter to a line; nil for one that is alone on its page.
    var close: (() -> Void)? = nil
    /// What the "More" button of a letter in a conversation offers.
    var menu: () -> AnyView = { AnyView(EmptyView()) }

    @State private var body_: MessageBody?
    /// The letter `body_` belongs to: for a moment after a change it is still the one before.
    @State private var bodyOf = ""
    @State private var showRemoteContent = false
    @State private var isLoading = true
    @State private var openingAttachment: AttachmentInfo?
    @State private var previewURL: URL?
    @State private var translation = MessageTranslation()
    @State private var summary: String?
    @State private var summarizing = false
    /// The sender is not who the letter says.
    @State private var warning: SenderWarning?
    /// The letter without the ones it quotes; nil when it quotes none.
    @State private var withoutQuote: Cut?
    @State private var quoteOpen = false
    @State private var htmlHeight: CGFloat = 60
    /// The days the letter names, to be touched.
    @State private var dates: [LetterDate] = []
    @State private var words = ""
    @State private var touched: LetterDate?
    /// The numbers and addresses it names, to be touched and held.
    @State private var contacts: [LetterContact] = []
    /// The sender is a person the contacts do not know.
    @State private var isNew = false
    /// What is to go into the contacts.
    @State private var keep: KeepContact?
    #if os(iOS)
    /// The letter's page is laid out: it fades in whole.
    @State private var pageReady = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !inConversation { Divider() }
            content
            if inConversation { footer }
        }
        .quickLookPreview($previewURL)
        .modifier(MakesEvents(message: message, words: words, date: $touched))
        .modifier(KeepsContacts(asked: $keep) { _ in Task { await lookAgain() } })
        .sheet(item: $card) { person in ContactCardSheet(person: person).grown("card|\(message.key)|\(person)") }
        .modifier(AddsCertificate(picking: .constant(false), file: $certificateFile))
        // Again when a certificate came that may open it.
        .task(id: "\(message.key)|\(Certificates.shared.changes)") {
            summary = nil
            warning = nil
            headerOpen = false
            htmlHeight = 60
            #if os(iOS)
            pageReady = false
            #endif
            isLoading = true
            quoteOpen = false
            withoutQuote = nil
            dates = []
            contacts = []
            code = nil
            isNew = false
            showRemoteContent = RemoteContent.allowed(for: message.accountId)
            previewURL = nil
            let found = await store.body(for: message)
            if inConversation, let found { withoutQuote = await Self.cut(found, subject: message.subject) }
            // What came encrypted could be stolen through the addresses of its pictures (EFAIL): nothing is fetched by itself.
            if Certificates.shared.seals[message.key]?.isEncrypted == true { showRemoteContent = false }
            // What stands above the letter comes together with it: each of these used to push the text down when it
            // was ready. One that is slow does not hold the letter up.
            let translating = Task { await translation.prepare(store: store, message: message, body: found) }
            let doubt = Task { await ForgeryBanner.warning(for: message, store: store) }
            let mailbox = myAddress
            let stranger = Task { await NewPersonBanner.fits(message, mailbox: mailbox) }
            if let found {
                let cards = Task { await LetterCards.find(message, found, store: store) }
                _ = await LetterCards.soon(cards, within: .milliseconds(400))
            }
            // A translation made before is there at once: the original is not seen first.
            _ = await LetterCards.soon(translating, within: .milliseconds(40))
            let early = await LetterCards.soon(doubt, within: .milliseconds(60))
            guard !Task.isCancelled else { return translating.cancel() }
            if let early { warning = early }
            isNew = await LetterCards.soon(stranger, within: .milliseconds(120)) == true
            code = await Self.code(in: found, of: message)
            guard !Task.isCancelled else { return translating.cancel() }
            body_ = found
            bodyOf = message.key
            isLoading = false
            await findDates(found)
            if early == nil { warning = await doubt.value }
            await withTaskCancellationHandler { await translating.value } onCancel: { translating.cancel() }
            switch Prefs.markReadMode {
            case "never":
                break
            case "after2":
                // Task cancellation (the next message was opened) ends the sleep.
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { await store.markRead(message) }
            default:
                await store.markRead(message)
            }
        }
    }

    /// Somebody was saved to the contacts, not necessarily the sender: the strip goes only when the sender is known.
    private func lookAgain() async {
        let key = message.key
        guard isNew, await !NewPersonBanner.fits(message, mailbox: myAddress), key == message.key else { return }
        Motion.run(Motion.smooth) { isNew = false }
    }

    /// Before the letter is shown, so that the card does not push it down.
    private static func code(in found: MessageBody?, of m: MessageHeader) async -> String? {
        guard let found, Date.now.timeIntervalSince1970 - Double(m.dateUnix) < LetterCode.codeAge, (found.html ?? found.text ?? "").utf8.count < 200_000 else { return nil }
        let subject = m.subject
        return await Task.detached(priority: .userInitiated) { LetterCode.find(subject: subject, text: MailEvents.words(of: found)) }.value
    }

    private func findDates(_ found: MessageBody?) async {
        guard let found else { return }
        let subject = message.subject, sent = Date(timeIntervalSince1970: TimeInterval(message.dateUnix))
        let mine = Set(store.accounts.map { $0.email.lowercased() })
        let (all, list, people) = await Task.detached(priority: .userInitiated) {
            let all = MailEvents.words(of: found)
            return (all, MailEvents.datesToTouch(subject: subject, body: all, sent: sent), LetterContact.find(in: all).filter { !mine.contains($0.value.lowercased()) })
        }.value
        guard !Task.isCancelled else { return }
        words = all
        dates = list
        contacts = people
    }

    private var marks: [LetterMark] {
        dates.enumerated().map { LetterMark(said: $1.said, link: "\(LetterDateLinks.scheme):\($0)") } + contacts.enumerated().map { LetterMark(said: $1.said, link: "\(LetterContactLinks.scheme):\($0)") }
    }

    private func act(_ c: LetterContact, _ what: LetterContact.Act) {
        switch what {
        case .use: c.use()
        case .message: PersonDo.message([c.value])
        case .open(let id): KnownPeople.open(id)
        case .create: keep = KeepContact(c, .create)
        case .update(let id): keep = KeepContact(c, .update(id))
        case .add: keep = KeepContact(c, .choose)
        case .copy: Pasteboard.copy(c.value); Haptics.play(.success)
        }
    }

    private func touch(_ i: Int) { if dates.indices.contains(i) { touched = dates[i] } }

    // MARK: In a conversation

    /// What the letter itself says: in a conversation the letters it quotes stand on the page already.
    private struct Cut: Sendable { var html: String?, text: String? }

    private static func cut(_ body: MessageBody, subject: String) async -> Cut? {
        await Task.detached(priority: .userInitiated) {
            if let html = body.html, !html.isEmpty { return htmlWithoutQuote(subject: subject, html: html).map { Cut(html: $0) } }
            return textWithoutQuote(subject: subject, text: body.text ?? "").map { Cut(text: $0) }
        }.value
    }

    private var shownHTML: String? { quoteOpen ? body_?.html : withoutQuote?.html ?? body_?.html }
    private var shownText: String { (quoteOpen ? nil : withoutQuote?.text) ?? body_?.text ?? "" }

    /// "See More" when a quote is left out, and what can be done with this one letter.
    private var footer: some View {
        HStack(spacing: 14) {
            if withoutQuote != nil && !quoteOpen {
                Button("Показать ещё") { quoteOpen = true }
                    .font(.subheadline.weight(.medium))
                    .buttonStyle(.borderless)
            }
            Spacer(minLength: 0)
            if AIAssistant.isReady && summary == nil && !summarizing {
                Button { Task { await summarize() } } label: { Label("Кратко", systemImage: "text.line.3.summary").labelStyle(.iconOnly) }
                    .disabled(body_ == nil)
                    .help("Кратко")
            }
            Button { Task { await store.compose(.reply, to: message) } } label: {
                Label("Ответить", systemImage: "arrowshape.turn.up.left").labelStyle(.iconOnly)
            }
            .help("Ответить")
            Menu { menu() } label: { Label("Ещё", systemImage: "ellipsis").labelStyle(.iconOnly).frame(minWidth: 24, minHeight: 24).contentShape(Rectangle()) }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.tint)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            // "1 message" and Summarise, above everything else — as in Apple Mail.
            if !inConversation { HStack {
                Text("Писем в переписке: \(1)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if AIAssistant.isReady && summary == nil && !summarizing {
                    // As in Apple Mail: Summarise at the top of the letter.
                    Button {
                        Task { await summarize() }
                    } label: {
                        Label("Кратко", systemImage: "text.line.3.summary")
                            .font(.subheadline.weight(.medium))
                    }
                    .glassButton()
                    .controlSize(.small)
                    .disabled(body_ == nil)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            } }
            if summarizing || summary != nil {
                SummaryCard(summary: summary, working: summarizing)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: .top)),
                        removal: .opacity))
            }

            if let warning { ForgeryBanner(warning: warning) }
            MailingListBanner(message: message)
            if isNew, warning == nil { NewPersonBanner(message: message, words: withoutQuote?.text ?? words, keep: $keep) }

            // Who it is from, to whom, and when.
            HStack(alignment: .top, spacing: 4) {
                addressBlock
                if let close {
                    Button(action: close) {
                        Image(systemName: "chevron.up")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, -6)
                    .padding(.trailing, -10)
                    .accessibilityLabel("Свернуть")
                }
            }

            SealLine(message: message)

            if !inConversation {
                Divider()
                Text(message.subject.isEmpty ? "(без темы)" : message.subject)
                    .font(.title2.weight(.bold))
                    .padding(.top, 2)
            } else if !message.subject.lowercased().hasSuffix(commonSubject.lowercased()) {
                Text(message.subject.isEmpty ? "(без темы)" : message.subject)
                    .font(.headline)
            }

            // What the letter shows itself, where the sender put it, is not listed here again.
            // The calendar file of an invitation is the card below, not a file to open.
            if let attachments = body_?.attachments.filter({ !$0.shownInline && !$0.mimeType.lowercased().hasPrefix("text/calendar") && !$0.mimeType.lowercased().contains("pkcs7") }), !attachments.isEmpty {
                attachmentStrip(attachments)
            }
            if let code { CodeCard(code: code, message: message) }
            // Only with the letter there: then its cards stand from the first picture on.
            if let body_, bodyOf == message.key { MailEventCards(message: message, letter: body_).id(LetterCards.key(message, body_)) }
            if hasBlockableContent && !showRemoteContent {
                remoteContentBanner
            }
            TranslationBanner(message: message, translation: translation)
        }
        // Apple Mail keeps 24 pt from the edges here (measured: 72 px at 3×).
        .padding(.horizontal, inConversation ? 16 : 24)
        .padding(.top, inConversation ? 14 : 16)
        .padding(.bottom, inConversation ? 6 : 16)
        .animation(Motion.smooth, value: summary)
        .animation(Motion.smooth, value: summarizing)
    }

    /// Who wrote it: named in blue, a tap opens the card.
    private var sender: MailPerson { MailPerson(name: message.fromName, address: message.fromAddr, message: message) }

    private var myAddress: String { store.accounts.first { $0.id == message.accountId }?.email ?? "" }

    /// Shown with every address and the full date (after a tap), as in Apple Mail.
    @State private var headerOpen = false
    /// The one-time code in the letter.
    @State private var code: String?
    @State private var certificateFile: CertificateFile?
    /// The person whose card is open.
    @State private var card: MailPerson?
    @State private var allPeople = false

    private var toPeople: [MailPerson] { people(message.toAddrs) }
    private var ccPeople: [MailPerson] { people(message.ccAddrs) }
    /// Reply-To, when it says something From does not.
    private var replyPeople: [MailPerson] {
        let list = people(message.replyTo)
        return list.count == 1 && list[0].address.lowercased() == message.fromAddr.lowercased() ? [] : list
    }

    private func people(_ field: String) -> [MailPerson] {
        field.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { MailPerson.parse($0) }
    }

    /// Apple Mail's header, measured from its screenshots (3×): a 44 pt avatar 10 pt
    /// from the text; the sender 17 pt semibold with the day (15 pt) on the right; "To:" and
    /// "Reply To:" at 15 pt, the label black and the names grey with a chevron.
    /// A tap anywhere opens it: "From:", every name in blue (a tap on one opens
    /// its card), Cc, and the full date in grey underneath. A tap off the names
    /// closes it again.
    private var addressBlock: some View {
        HStack(alignment: .top, spacing: 10) {
            // The sender alone, as in Apple Mail (the list shows everyone who took part).
            AvatarCluster(people: [AvatarCluster.Person(address: message.fromAddr, name: message.fromName)], size: 44)
                .offset(y: -0.7)
            Group {
                if headerOpen { openHeader } else { closedHeader }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture { Motion.run(Motion.smooth) { headerOpen.toggle() } }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(headerOpen ? Text("Скрыть подробности") : Text("Показать подробности"))
    }

    private var closedHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(sender.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(MailFormat.headerDate(message.dateUnix))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !toPeople.isEmpty || ccPeople.isEmpty {
                closedLine("Кому:", names: toPeople.isEmpty ? [MailPerson.parse("—")] : toPeople, more: ccPeople.count)
            } else {
                closedLine("Копия:", names: ccPeople, more: 0)
            }
            if !replyPeople.isEmpty {
                closedLine("Ответить:", names: replyPeople, more: 0)
            }
        }
    }

    /// "To: Anna Muster ›": one name, then how many more.
    private func closedLine(_ label: LocalizedStringKey, names: [MailPerson], more: Int) -> some View {
        let others = names.count - 1 + more
        return HStack(spacing: 4) {
            Text(label).padding(.trailing, 1)
            Text(names[0].title).foregroundStyle(.secondary).lineLimit(1)
            if others > 0 {
                Text("и ещё \(others)").foregroundStyle(.secondary).lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    private var openHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            openLine("От:", people: [sender], font: .body, nameWeight: .semibold)
            if !toPeople.isEmpty { openLine("Кому:", people: toPeople) }
            if !ccPeople.isEmpty { openLine("Копия:", people: ccPeople) }
            if !replyPeople.isEmpty { openLine("Ответить:", people: replyPeople) }
            Text(Date(timeIntervalSince1970: TimeInterval(message.dateUnix)).formatted(date: .long, time: .shortened))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    /// "To: Ann ›": every person has one line, the chevron at its end; a name too long for it ends in three dots and
    /// the card says the rest. A long list shows its first and opens with a touch.
    private func openLine(_ label: LocalizedStringKey, people: [MailPerson], font: Font = .subheadline,
                          nameWeight: Font.Weight = .regular) -> some View {
        let shown = allPeople || people.count <= 4 ? people : Array(people.prefix(3))
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label).fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, person in
                    Button { card = person } label: {
                        HStack(spacing: 6) {
                            Text(person.title).fontWeight(nameWeight).foregroundStyle(.tint).lineLimit(1).truncationMode(.tail)
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                        .grows("card|\(message.key)|\(person)")
                    }
                    .buttonStyle(.plain)
                }
                if shown.count < people.count {
                    Button("и ещё \(people.count - shown.count)") { withAnimation(Motion.smooth) { allPeople = true } }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
        }
        .font(font)
    }

    private func summarize() async {
        summarizing = true
        defer { summarizing = false }
        guard let text = try? await store.engine.messagePlainText(
            accountId: message.accountId, mailbox: message.mailbox, uid: message.uid), !text.isEmpty else { return }
        summary = await AIAssistant.summary(of: text, subject: message.subject, in: TranslateTarget.englishName, code: TranslateTarget.code, store: store, sentences: 3,
                                              from: message.fromName, earlier: await AIAssistant.earlier(message, store: store))
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView().padding(40).frame(maxWidth: .infinity)
        } else if translation.showsBlocks {
            // A text letter in another language: paragraph by paragraph, so the
            // translation comes in without the whole letter flickering.
            TranslatedLetterText(translation: translation)
                .padding(.bottom, endRoom)
        } else if translation.showing, !translation.isPage, let translated = translation.text {
            // A text letter's translation, laid out as the letter: shown as plain text, never as markup.
            Text(translated)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .padding(.bottom, endRoom)
        } else if let html = shownHTML, !html.isEmpty {
            // The page itself; when translated, its words are swapped where they
            // stand, growing as the translation comes in, with nothing reloaded.
            pageView(html, translations: translation.showing ? translation.pairs : [:],
                     translating: translation.showing && translation.phase == .loading,
                     progress: translation.progress)
        } else {
            pageView(Self.page(of: shownText), plain: true)
        }
    }

    @ViewBuilder
    private func pageView(_ html: String, translations: [String: String] = [:], translating: Bool = false,
                          progress: Double = 0, plain: Bool = false) -> some View {
        #if os(iOS)
        HTMLBodyView(html: html, showRemoteContent: showRemoteContent, translations: translations,
                     translating: translating, progress: progress,
                     attachments: inlineContext, openAttachment: openInline, marks: marks, openDate: touch, openedLink: { UsedLetters.opened($0, in: message) }, contacts: contacts, sender: message.fromAddr, onContact: act, attachmentMenu: menuInline, height: $htmlHeight,
                     onReady: { if !pageReady { Motion.run(.easeOut(duration: 0.18)) { pageReady = true } } }, onCard: inConversation, plain: plain)
            .frame(height: max(htmlHeight, 60))
            // White as the page (see its stylesheet), so the letter goes on under the bar to the edge.
            // Not a taller web view: it would report that height as the letter's and grow again.
            .padding(.bottom, endRoom)
            // Only there: white under the page as well made the page brighter than its end while fading.
            .background(alignment: .bottom) { (plain ? Color.clear : .white).frame(height: endRoom > 0 ? endRoom + 0.5 : 0) }
            .opacity(pageReady ? 1 : 0)
        #else
        HTMLBodyView(html: html, showRemoteContent: showRemoteContent, translations: translations,
                     translating: translating, progress: progress,
                     attachments: inlineContext, openAttachment: openInline, marks: marks, openDate: touch, openedLink: { UsedLetters.opened($0, in: message) }, contacts: contacts, sender: message.fromAddr, onContact: act, attachmentMenu: menuInline, height: $htmlHeight, onCard: inConversation, plain: plain)
            .frame(height: max(htmlHeight, 60))
        #endif
    }

    /// Which letter the page's own pictures and file cards come from.
    private var inlineContext: InlineAttachmentContext? {
        InlineAttachmentContext(message, body_?.attachments ?? [])
    }

    /// Holding an attachment in the letter: open it, share it, or save it to Files.
    private func menuInline(_ index: UInt32, _ action: AttachmentMenuAction) {
        guard let item = body_?.attachments.first(where: { $0.index == index }) else { return }
        Task {
            switch action {
            case .open: await open(item)
            case .share:
                #if os(iOS)
                if let url = await store.attachmentFile(for: message, item) { AttachmentPresenter.share(url) }
                #endif
            case .save:
                #if os(iOS)
                if let url = await store.attachmentFile(for: message, item) { AttachmentPresenter.saveToFiles(url) }
                #endif
            }
        }
    }

    private func openInline(_ index: UInt32) {
        guard let item = body_?.attachments.first(where: { $0.index == index }) else { return }
        Task { await open(item) }
    }

    /// Tap opens the file in Quick Look; the menu saves or shares it. Both go
    /// through the same temporary copy, written by the store.
    private func attachmentStrip(_ attachments: [AttachmentInfo]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.index) { item in
                    Button { Task { await open(item) } } label: {
                        HStack(spacing: 6) {
                            if openingAttachment == item {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: item.symbol)
                            }
                            VStack(alignment: .leading) {
                                Text(item.filename).lineLimit(1)
                                Text(MailFormat.size(item.size))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(8)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { saveButton(for: item) }
                }
            }
        }
    }

    @ViewBuilder
    private func saveButton(for item: AttachmentInfo) -> some View {
        Button("Сохранить…") {
            Task {
                guard let url = await store.attachmentFile(for: message, item) else { return }
                #if os(macOS)
                AttachmentSaver.save(url, suggesting: item.filename)
                #else
                previewURL = url
                #endif
            }
        }
    }

    private func open(_ item: AttachmentInfo) async {
        openingAttachment = item
        defer { openingAttachment = nil }
        guard let url = await store.attachmentFile(for: message, item) else { return }
        if CertificateFile.isOne(name: item.filename, mime: item.mimeType), let data = try? Data(contentsOf: url) { certificateFile = CertificateFile(data: data); return }
        // A ticket goes to Wallet; anything else is shown.
        if !WalletPresenter.open(url, mime: item.mimeType) { previewURL = url }
    }

    private var remoteContentBanner: some View {
        HStack {
            Image(systemName: "eye.slash")
            Text("Удалённое содержимое заблокировано — оно сообщает отправителю, что письмо открыли.")
                .font(.caption)
            Spacer()
            Menu {
                Button("Показать в этом письме") { showRemoteContent = true }
                Button("Всегда показывать для \(myAddress)") {
                    RemoteContent.set(.always, for: message.accountId)
                    showRemoteContent = true
                }
            } label: {
                Text("Показать")
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var hasBlockableContent: Bool {
        guard let html = body_?.html else { return false }
        return html.contains("http://") || html.contains("https://")
    }
}
