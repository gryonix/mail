import SwiftUI
import UniformTypeIdentifiers

struct ComposeSheet: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// What the composer opens with: empty for a new message, filled in by the
    /// core for a reply or a forward.
    let draft: OutgoingMessage
    /// The message this answers, when it answers one.
    var original: MessageHeader?
    /// Opened again from the bar: closing it asks what to do with it, as it was written to.
    var restored = false
    /// "Wait for an Answer", as chosen before it was taken back.
    var wait: AnswerWait?

    @State private var to = ""
    @State private var cc = ""
    @State private var subject = ""
    /// What the person writes. The letter being answered is not in it, see `quote`.
    @State private var text = ""
    /// The letter being answered, shown under the text; empty once removed or taken into the text.
    @State private var quote = ""
    @State private var attachments: [OutgoingAttachment] = []
    @State private var isSending = false
    @State private var isSaving = false
    @State private var isPickingFile = false
    @State private var choosingTime = false
    /// The letter comes back into the inbox when nobody answers it by then.
    @State private var waiting: AnswerWait?
    @State private var choosingWait = false
    @State private var offeringTime = false
    /// The letter speaks of a file and carries none: when it was to go (nil: now), while that is asked.
    @State private var withoutFile: SendTime?
    @State private var editingTemplates: TemplateEditing?
    @State private var translating = false
    @State private var untranslated: BeforeTranslation?
    /// The text of the letter being answered: its language is that of the free hours.
    @State private var answered = ""
    @State private var savedTo: String?
    @State private var selection: TextSelection?
    @State private var addedOriginalAttachments = false
    @State private var suggestions: [ReplyWriting.Answer] = []
    @State private var editingExample = false
    /// The address this goes out as: empty is the mailbox's own.
    @State private var from = ""
    @State private var fromName = ""
    @State private var fromOnce = false
    @State private var choosingSender = false
    @State private var senderChosen = false

    /// S/MIME, where the person said so for this letter; nil: as the settings and the letter being answered have it.
    @State private var encryptChoice: Bool?
    @State private var signChoice: Bool?
    @State private var cannotEncrypt: SealTime?

    fileprivate enum Field: Hashable { case to, cc, bcc, subject, body, ask }
    @FocusState private var focused: Field?
    @State private var people = PeopleSearch()
    @State private var bcc = ""
    @State private var showsCcBcc = false
    @State private var askingAboutDraft = false
    @Namespace private var glass
    /// "Write with Apple Intelligence": the panel, what was asked, and the model at work.
    @State private var writing = false
    @State private var writePrompt = ""
    @State private var writeBusy = false
    @State private var writeProblem: String?
    /// Sent, saved or thrown away: nothing is left to wait in the bar.
    @State private var finished = false
    @State private var baselineSnapshot = ""

    private var fullText: String { ComposeQuote.join(text, quote: quote) }

    /// What the letter holds right now, to tell whether it was touched.
    private var snapshot: String {
        [to, cc, bcc, subject, fullText, from, store.composingAccount?.id ?? "", String(attachments.count)].joined(separator: "\u{1}")
    }

    var body: some View {
        // The Mac's sheet has a bar of its own: a stack would put an empty title bar over it.
        Group {
            #if os(macOS)
            page
            #else
            NavigationStack { page }
            #endif
        }
        .task {
            // Once, when the sheet appears: the draft is the starting point,
            // not a binding, so typing is never fought by a reload.
            to = draft.to.joined(separator: ", ")
            cc = draft.cc.joined(separator: ", ")
            subject = draft.subject
            (from, fromName, fromOnce) = (draft.from, draft.fromName, draft.fromOnce)
            let parts = ComposeQuote.split(draft.bodyText, quote: draft.quotePlain)
            text = parts.typed
            quote = parts.quote
            attachments = draft.attachments
            waiting = wait
            if draft.encrypt { encryptChoice = true }
            if restored { (encryptChoice, signChoice) = (draft.encrypt, draft.sign) }
            baselineSnapshot = restored ? "" : snapshot
            // Before anything that takes time: the cursor used to arrive seconds later, at the
            // very end, and pulled the screen down with it. Above a signature it starts at the
            // top; after words already written it goes on from their end.
            selection = TextSelection(insertionPoint: text.hasPrefix("\n") ? text.startIndex : text.endIndex)
            // A long letter opened again is shown from its beginning, to be read; a tap goes on
            // writing. With the keyboard up only its last lines were seen.
            focused = to.isEmpty ? .to : Self.isLong(text) ? nil : .body
            // "Include Attachments with Replies: Always".
            if let original, !draft.inReplyTo.isEmpty, !restored, Prefs.attachmentsInReplies == "always" {
                let untouched = snapshot == baselineSnapshot
                attachments += await store.originalAttachments(of: original)
                addedOriginalAttachments = true
                if untouched { baselineSnapshot = snapshot }
            }
            if let original, !draft.inReplyTo.isEmpty {
                answered = (try? store.engine.cachedPlainText(accountId: original.accountId, mailbox: original.mailbox, uid: original.uid, maxChars: 2000)) ?? ""
            }
            // Smart replies: three ways to start, from the model the person chose.
            #if DEBUG
            if ProcessInfo.processInfo.environment["GM_COMPOSE_TEST"] == "replies" {
                await AIAssistant.smartReplies(to: ComposeTestView.letter, from: "Maximilian Berger", me: "Daniel Example", signature: "",
                                               example: ReplyExample.text.isEmpty ? ComposeTestView.example : ReplyExample.text) { suggestions.append($0) }
            }
            #endif
            if let original, !draft.inReplyTo.isEmpty, Prefs.smartReplies, AIAssistant.isReady,
               // What came encrypted goes to no model unasked.
               Certificates.shared.seals[original.key]?.isEncrypted != true,
               let letter = try? await store.engine.messagePlainText(
                    accountId: original.accountId, mailbox: original.mailbox, uid: original.uid) {
                await AIAssistant.smartReplies(to: letter, from: sender(of: original), me: store.composingAccount?.displayName ?? "",
                                               signature: AccountSignatures.effective(original.accountId, answering: true),
                                               example: ReplyExample.text(of: address(of: original.accountId))) { answer in
                    if !suggestions.contains(where: { $0.short == answer.short }) { suggestions.append(answer) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 540, idealHeight: 680)
        #endif
        #if os(iOS)
        // Swiped down with something written: the letter is not lost, it waits in the
        // bar above the tabs, as in Apple Mail.
        .onDisappear {
            if !finished, snapshot != baselineSnapshot {
                store.minimized.append(ComposeRequest(message: message, original: original,
                                                      accountID: store.composeAccountID ?? store.selectedAccountID, wait: waiting))
            }
        }
        #endif
    }

    // MARK: Screen

    private var page: some View {
        content
            .handoffCompose(to: to, cc: cc, subject: subject, text: fullText)
            #if os(iOS)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarItems }
            #endif
            .fileImporter(
                isPresented: $isPickingFile,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                attach(result)
            }
            .overlay { progress }
            .sheet(isPresented: $choosingTime) { SendLaterSheet { date in Task { await sendLater(at: date) } } }
            .sheet(isPresented: $choosingWait) { AnswerWaitSheet { waiting = $0 } }
            .sheet(isPresented: $offeringTime) { FreeTimeSheet(letter: answered.isEmpty ? quote + text : answered, insert: insert) }
            .sheet(isPresented: $translating) {
                OwnLetterTranslationSheet(text: written, subject: answers ? "" : subject.trimmingCharacters(in: .whitespaces), answered: answered.isEmpty ? quote : answered,
                                          people: [store.composingAccount?.displayName ?? "", original?.fromName ?? ""] + recipients(to), insert: putTranslation)
            }
            .sheet(item: $editingTemplates) { TemplatesSheet(start: $0.template) }
            .alert("Вы забыли вложение?", isPresented: Binding(get: { withoutFile != nil }, set: { if !$0 { withoutFile = nil } }), presenting: withoutFile) { time in
                Button("Вложить файл") { isPickingFile = true }
                Button("Отправить без него") { Task { await deliver(at: time.date, asIs: true) } }
                Button("Отмена", role: .cancel) {}
            } message: { _ in
                Text("В письме говорится о вложении, но файла в нём нет.")
            }
            .alert("Письмо нельзя зашифровать", isPresented: Binding(get: { cannotEncrypt != nil }, set: { if !$0 { cannotEncrypt = nil } }), presenting: cannotEncrypt) { time in
                Button("Отправить без шифрования", role: .destructive) { encryptChoice = false; Task { await deliver(at: time.date) } }
                Button("Отмена", role: .cancel) {}
            } message: { _ in Text(sealProblem ?? "") }
            .alert("Черновик сохранён", isPresented: .constant(savedTo != nil)) {
                Button("Понятно") { savedTo = nil }
            } message: {
                Text("Лежит в папке «\(savedTo ?? "")» на сервере.")
            }
            .confirmationDialog("", isPresented: $askingAboutDraft) {
                Button("Сохранить черновик") { Task { await saveDraft(); finished = true; dismiss() } }
                Button("Удалить черновик", role: .destructive) { finished = true; dismiss() }
                Button("Отмена", role: .cancel) {}
            }
    }

    private var content: some View {
        #if os(macOS)
        letterContent.safeAreaInset(edge: .top, spacing: 0) { macBar }
        #else
        letterContent
        #endif
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button { leave() } label: { Text("Отмена") }
            .accessibilityLabel("Отмена")
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Черновик") { Task { await saveDraft() } }
                .disabled(isSending || isSaving)
        }
        ToolbarItem(placement: .confirmationAction) {
            // As in Apple Mail: a tap sends, a longer press offers the times.
            Menu { laterMenu } label: { Image(systemName: "arrow.up").foregroundStyle(canSend ? .white : .secondary) } primaryAction: { Task { await send() } }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.borderedProminent)
                // Without it the button is an oval with a second one showing from under it.
                .buttonBorderShape(.circle)
                .disabled(!canSend || isSending)
                .accessibilityLabel("Отправить")
        }
    }
    #endif

    private func leave() { if snapshot == baselineSnapshot { finished = true; dismiss() } else { askingAboutDraft = true } }

    #if os(macOS)
    /// One bar over the letter, in the order of Apple Mail: close, send, what the letter is called, and the tools in
    /// glass groups at the right.
    private var macBar: some View {
        HStack(spacing: 10) {
            Button { leave() } label: { Image(systemName: "xmark").frame(width: 34, height: 34).contentShape(Circle()) }
                .buttonStyle(.plain)
                .frosted(.regular.interactive(), in: .circle)
                .keyboardShortcut(.cancelAction)
                .help("Закрыть").accessibilityLabel("Закрыть")
            HStack(spacing: 0) {
                Button { Task { await send() } } label: { Image(systemName: "paperplane.fill").frame(width: 40, height: 34).contentShape(Rectangle()) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .help("Отправить").accessibilityLabel("Отправить")
                Divider().frame(height: 16).overlay(.white.opacity(0.35))
                Menu { laterMenu } label: { Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).frame(width: 24, height: 34).contentShape(Rectangle()) }
                    .menuStyle(.button).menuIndicator(.hidden)
                    .help("Отправить позже").accessibilityLabel("Отправить позже")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .fixedSize()
            .frosted(.regular.tint(canSend && !isSending ? .accentColor : .gray.opacity(0.5)).interactive(), in: .capsule)
            .disabled(!canSend || isSending)
            Text(subject.isEmpty ? title : subject).font(.headline).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4)
            tools {
                Button { isPickingFile = true } label: { tool("Вложить файл", "paperclip") }
                    .help("Вложить файл")
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Button { Task { await saveDraft() } } label: { tool("Черновик", "square.and.arrow.down") }
                    .help("Черновик")
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(isSending || isSaving)
            }
            tools {
                writeWithAI.frame(width: 34, height: 34)
                Button { translating = true } label: { tool("Перевести письмо", "translate") }
                    .help("Перевести письмо")
                    .disabled(written.isEmpty || isSending)
                Button { showWritingTools() } label: { tool("Инструменты письма", "text.badge.checkmark") }
                    .help("Инструменты письма Apple Intelligence: исправить, переписать, сделать короче или вежливее")
                if Prefs.quoteLevelButton, answers {
                    Button { increaseQuoteLevel() } label: { tool("Увеличить уровень цитаты", "increase.quotelevel") }
                        .help("Увеличить уровень цитаты")
                }
            }
            tools {
                Button { offeringTime = true } label: { tool("Свободное время", "calendar.badge.clock") }
                    .help("Вставить свободное время из календаря")
                Menu { templateMenu } label: { tool("Готовые тексты", "text.document") }.help("Готовые тексты")
                Menu { waitMenu } label: { tool("Ждать ответа", Self.waitSymbol).foregroundStyle(waiting == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint)) }
                    .help("Если не ответят, письмо вернётся во входящие")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    /// One capsule of glass with its buttons.
    private func tools<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0) { content() }
            .labelStyle(.iconOnly).buttonStyle(.plain).menuStyle(.button).menuIndicator(.hidden)
            .font(.system(size: 14))
            .padding(.horizontal, 4)
            .fixedSize()
            .frosted(.regular.interactive(), in: .capsule)
    }

    private func tool(_ title: LocalizedStringKey, _ symbol: String) -> some View {
        Label(title, systemImage: symbol).frame(width: 34, height: 34).contentShape(Rectangle())
    }
    #endif

    #if os(macOS)
    private static let side: CGFloat = 20, line: CGFloat = 9
    #else
    private static let side: CGFloat = 16, line: CGFloat = 12
    #endif

    /// As the system Mail's new message, on the phone and on the Mac: plain rows with a label
    /// each and a hairline between, the letter underneath, no boxes.
    private var letterContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                #if os(iOS)
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    addressRow(Text("Кому") + Text(":"), text: $to, field: .to)
                    if showsLock { lockButton.padding(.trailing, 14) }
                }
                #else
                addressRow(Text("Кому") + Text(":"), text: $to, field: .to)
                #endif
                hairline
                if showsCcBcc || !cc.isEmpty || !bcc.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        addressRow(Text("Копия") + Text(":"), text: $cc, field: .cc)
                        hairline
                        addressRow(Text("Скрытая копия") + Text(":"), text: $bcc, field: .bcc)
                        hairline
                    }
                    // Opens downward out of the "To" line, and folds back into it.
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)),
                        removal: .opacity))
                } else {
                    Button {
                        withAnimation(Self.smooth) { showsCcBcc = true }
                        focused = .cc
                    } label: {
                        HStack {
                            Text("Копия, скрытая копия") + Text(":")
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Self.side).padding(.vertical, Self.line)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    hairline
                    .transition(.opacity)
                }
                #if os(macOS)
                HStack(spacing: 0) {
                    senderRow
                    if hasSignatures {
                        Menu { signatureMenu } label: {
                            HStack(spacing: 6) {
                                (Text("Подпись") + Text(":")).foregroundStyle(.secondary)
                                Text(signatureName).lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .padding(.trailing, Self.side)
                    }
                }
                #else
                senderRow
                #endif
                hairline
                if !outsideDomains.isEmpty {
                    Label("Вне ваших доменов: \(outsideDomains.joined(separator: ", "))", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, Self.side).padding(.vertical, 8)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if encrypts, !recipients(to).isEmpty, let sealProblem {
                    Label(sealProblem, systemImage: "lock.slash.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, Self.side).padding(.vertical, 8)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                HStack(spacing: 6) {
                    Text("Тема") + Text(":")
                    TextField("", text: $subject)
                        .focused($focused, equals: .subject)
                        .foregroundStyle(.primary)
                    #if os(macOS)
                    if showsLock { lockButton; sealButton }
                    #endif
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, Self.side).padding(.vertical, Self.line)
                hairline
                if let waiting {
                    waitRow(waiting)
                    hairline
                }
                if !attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Group {
                            #if os(macOS)
                            WrapLayout(spacing: 8) { attachmentTiles }.frame(maxWidth: .infinity, alignment: .leading)
                            #else
                            VStack(alignment: .leading, spacing: 8) { attachmentRows }
                            #endif
                        }
                        .padding(.horizontal, Self.side).padding(.vertical, 10)
                        hairline
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
                if !suggestions.isEmpty {
                    suggestionRow.padding(.vertical, 8)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if let untranslated, written == untranslated.newText {
                    HStack(spacing: 8) {
                        Label("Переведено на \(TranslateTarget.ownName(of: untranslated.language))", systemImage: "translate").foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("Вернуть свой текст") { takeBackTranslation(untranslated) }
                    }
                    .font(.footnote)
                    .padding(.horizontal, Self.side).padding(.vertical, 8)
                    .transition(.opacity)
                }
                TextEditor(text: $text, selection: $selection)
                    .focused($focused, equals: .body)
                    #if os(iOS)
                    .onChange(of: text) { if focused == .body { CaretFollow.show() } }
                    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                        if focused == .body { CaretFollow.show() }
                    }
                    #endif
                    // Apple Intelligence's Writing Tools on what is being written (right-click, or the toolbar).
                    .writingToolsBehavior(.complete)
                    .scrollContentBackground(.hidden)
                    .font(.body)
                    // With a letter under it the field is as tall as what is written.
                    .frame(minHeight: quote.isEmpty ? 360 : 64)
                    .padding(.horizontal, Self.side - 4).padding(.top, 8)
                if !quote.isEmpty {
                    ComposeQuote(plain: quote, html: draft.quotedHtml, original: original) {
                        text = fullText
                        quote = ""
                    } remove: {
                        withAnimation(Self.smooth) { quote = "" }
                    }
                    .transition(.opacity)
                }
            }
            // Everything above the letter eases to its new height as fields
            // open and close, addresses wrap, files and suggestions come and go.
            .animation(Self.smooth, value: layoutKey)
        }
        .peopleList(people)
        .task { await PeopleSearch.readWritten() }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor: .systemBackground))
        // Attach and quote level ride just above the keyboard, a little clear
        // of it rather than lying on its edge.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The row of buttons itself grows into the field for the model, and back.
            FrostGroup {
                if writing {
                    askPanel
                        .frosted(.regular.interactive(), in: .rect(cornerRadius: 28, style: .continuous))
                        .frostedID("tools", in: glass)
                        .intelligenceGlow(writeBusy, cornerRadius: 28, settled: true)
                        .padding(.horizontal, 16).padding(.bottom, 14)
                        .onAppear { KeyboardDismissButton.unwanted = true }
                        .onDisappear { KeyboardDismissButton.unwanted = false }
                } else { accessoryBar }
            }
        }
        #else
        .background(Color(nsColor: .textBackgroundColor))
        #endif
    }

    /// More than fits above the keyboard.
    private static func isLong(_ text: String) -> Bool {
        text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + 1 + $1.count / 40 } > 10
    }

    /// One easing for every change of shape on this screen.
    private static let smooth = Animation.smooth(duration: 0.3)

    /// What changes the height of the part above the letter.
    private var layoutKey: [Int] {
        [showsCcBcc ? 1 : 0, recipients(to).count, recipients(cc).count, recipients(bcc).count,
         attachments.count, waiting == nil ? 0 : 1, suggestions.count, outsideDomains.count, fromOnce ? 1 : 0, encrypts && sealProblem != nil ? 1 : 0]
    }

    #if os(iOS)
    private var accessoryBar: some View {
        // With every button there they stand closer, or the last one lies under the one that hides the keyboard.
        let more = (hasSignatures ? 1 : 0) + (Prefs.quoteLevelButton && answers ? 1 : 0), all = more > 0, tool: CGFloat = more == 2 ? 36 : all ? 41 : 46
        return HStack(spacing: all ? 0 : 4) {
            Button { isPickingFile = true } label: {
                Image(systemName: "paperclip").frame(width: tool, height: 44)
            }
            .accessibilityLabel("Вложить файл")
            writeWithAI
                .labelStyle(.iconOnly)
                .frame(width: tool, height: 44)
            Button { translating = true } label: { Image(systemName: "translate").frame(width: tool, height: 44) }
                .disabled(written.isEmpty || isSending)
                .opacity(written.isEmpty ? 0.35 : 1)
                .accessibilityLabel("Перевести письмо")
            Button { offeringTime = true } label: {
                Image(systemName: "calendar.badge.clock").frame(width: tool, height: 44)
            }
            .accessibilityLabel("Свободное время")
            Menu { templateMenu } label: { Image(systemName: "text.document").frame(width: tool, height: 44) }
                .accessibilityLabel("Готовые тексты")
            if hasSignatures {
                Menu { signatureMenu } label: { Image(systemName: "signature").frame(width: tool, height: 44) }
                    .accessibilityLabel("Подпись")
            }
            Menu { waitMenu } label: {
                Image(systemName: Self.waitSymbol).foregroundStyle(waiting == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    .frame(width: tool, height: 44)
            }
            .accessibilityLabel("Ждать ответа")
            if Prefs.quoteLevelButton, answers {
                Button { increaseQuoteLevel() } label: {
                    Image(systemName: "increase.quotelevel").frame(width: tool, height: 44)
                }
                .accessibilityLabel("Увеличить уровень цитаты")
            }
        }
        .font(.title3)
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .frosted(.regular.interactive(), in: .capsule)
        .frostedID("tools", in: glass)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 16)
        .padding(.bottom, 22)
    }
    #endif

    private var currentSender: String {
        from.isEmpty ? (store.composingAccount?.email ?? "—") : from
    }

    /// "From": the whole row opens the choice of every mailbox and its aliases, the arrows at its right end.
    /// Always there: it used to hide with Cc and Bcc, and knew the mailbox the letter came to only.
    private var senderRow: some View {
        Button { choosingSender = true } label: {
            HStack(spacing: 6) {
                (Text("От") + Text(":")).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(currentSender).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                    if let rule = SenderRules.match(recipients(to)), rule.choice == sender {
                        Text("Всегда для \(rule.key)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if fromOnce {
                        Text("Только для этого письма").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, Self.side).padding(.vertical, Self.line)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $choosingSender) {
            SenderPicker(current: sender, recipients: recipients(to)) { choice in
                senderChosen = true
                send(as: choice)
            }
        }
        // Somebody whose letters always go out from a certain address: until one is chosen by hand.
        .onChange(of: to) {
            let written = recipients(to)
            guard !senderChosen, written != draft.to, let rule = SenderRules.match(written)?.choice, rule != sender,
                  store.accounts.contains(where: { $0.id == rule.accountID }) else { return }
            send(as: rule)
        }
    }

    private var sender: SenderChoice {
        SenderChoice(accountID: store.composingAccount?.id ?? "", address: from, name: fromName, once: fromOnce)
    }

    /// The letter goes out as somebody else of the person's: another mailbox brings its own signature.
    private func send(as choice: SenderChoice) {
        let answering = !draft.inReplyTo.isEmpty
        let old = AccountSignatures.found(in: text, of: store.composingAccount?.id) ?? AccountSignatures.effective(store.composingAccount?.id, answering: answering)
        let new = AccountSignatures.effective(choice.accountID, answering: answering)
        let another = store.composeAccountID != choice.accountID
        store.composeAccountID = choice.accountID
        (from, fromName, fromOnce) = (choice.address, choice.name, choice.once)
        // Another address of the same mailbox: the signature chosen for this letter stays.
        if another { sign(with: new, insteadOf: old) }
    }

    /// The signatures of the mailbox, the one in the letter ticked.
    @ViewBuilder private var signatureMenu: some View {
        let id = store.composingAccount?.id, all = id.map { AccountSignatures.set(of: $0).list } ?? []
        let now = AccountSignatures.found(in: text, of: id) ?? ""
        let general = Prefs.signature
        ForEach(all) { s in
            let words = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            Toggle(s.shownName, isOn: Binding(get: { now == words }, set: { _ in sign(with: words, insteadOf: now) }))
        }
        if all.isEmpty, !general.isEmpty { Toggle("Общая", isOn: Binding(get: { now == general }, set: { _ in sign(with: general, insteadOf: now) })) }
        Divider()
        Toggle("Без подписи", isOn: Binding(get: { now.isEmpty }, set: { _ in sign(with: "", insteadOf: now) }))
    }

    #if os(macOS)
    private var signatureName: String {
        let id = store.composingAccount?.id, now = AccountSignatures.found(in: text, of: id) ?? ""
        if now.isEmpty { return String(localized: "Без подписи") }
        return id.flatMap { AccountSignatures.set(of: $0).list.first { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == now }?.shownName } ?? String(localized: "Общая")
    }
    #endif

    private var hasSignatures: Bool {
        !Prefs.signature.isEmpty || !(store.composingAccount.map { AccountSignatures.set(of: $0.id).list } ?? []).isEmpty
    }

    private func sign(with new: String, insteadOf old: String) {
        guard old != new else { return }
        while !old.isEmpty, text.last?.isWhitespace == true, !text.hasSuffix(old) { text.removeLast() }
        let body: String
        if !old.isEmpty, text.hasSuffix(old) {
            let written = String(text.dropLast(old.count))
            body = new.isEmpty && written.allSatisfy(\.isNewline) ? "" : written + new
        } else if old.isEmpty {
            body = text + "\n\n" + new
        } else {
            return   // the signature was taken out or changed by hand
        }
        text = body
        selection = TextSelection(insertionPoint: body.hasPrefix("\n") ? body.startIndex : body.endIndex)
    }

    private var hairline: some View {
        Divider().padding(.leading, Self.side)
    }

    /// "To:" and the like: the label, then the addresses as blue capsules and,
    /// after them, the place to type the next one.
    private func addressRow(_ label: Text, text: Binding<String>, field: Field) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            label.foregroundStyle(.secondary)
            AddressTokens(text: text, focus: $focused, field: field, people: people)
        }
        .padding(.horizontal, Self.side).padding(.vertical, Self.line - 1)
    }

    private var suggestionRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(suggestions, id: \.self) { answer in
                    Button {
                        let reply = answer.letter
                        text = reply + text
                        selection = TextSelection(insertionPoint: text.index(text.startIndex, offsetBy: reply.count))
                        // A long one is read first, from its beginning.
                        focused = Self.isLong(reply) ? nil : .body
                        suggestions = []
                    } label: {
                        Label(answer.short, systemImage: Intelligence.symbol)
                            .labelStyle(SummaryLabelStyle())
                            .font(.callout)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            // A long one takes two lines rather than the whole row.
                            .frame(width: answer.short.count > 32 ? 280 : nil, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 20))
                    }
                    .buttonStyle(.plain)
                }
                // How these should sound: the person's own example.
                Button { editingExample = true } label: {
                    Image(systemName: "square.and.pencil").padding(10).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Пример ответа")
                .help("Пример ответа")
            }
            .padding(.horizontal, 16)
        }
        .sheet(isPresented: $editingExample) {
            NavigationStack {
                ReplyExampleView().toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { editingExample = false } }
                }
            }
            #if os(macOS)
            .frame(width: 460, height: 420)
            #endif
        }
    }

    private func address(of accountID: String) -> String? { store.allAccounts.first { $0.id == accountID }?.email }

    /// The name on the letter being answered, or its address.
    private func sender(of original: MessageHeader) -> String {
        original.fromName.isEmpty ? original.fromAddr : original.fromName
    }

    // MARK: Apple Intelligence

    /// "Write": tell the model in a few words what the letter should say and it writes the text.
    /// Only the model on the device; what was asked and the letter answered never leave it.
    private var writeWithAI: some View {
        Button { ask(!writing) } label: {
            Label("Написать с ИИ", systemImage: Intelligence.symbol)
        }
        .help("Написать письмо с Apple Intelligence")
        .disabled(!canAsk)
        #if os(macOS)
        .popover(isPresented: $writing, arrowEdge: .bottom) { askPanel.frame(width: 380) }
        #endif
    }

    private var canAsk: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["GM_FAKE_DRAFT"] != nil { return true }
        #endif
        return AIAssistant.isReady
    }

    private func ask(_ on: Bool) {
        withAnimation(Motion.smooth) { writing = on; writeProblem = nil }
        // The keyboard stays up on the way there and back.
        focused = on ? .ask : .body
    }

    /// What the letter is to say, in the person's own few words.
    private var askPanel: some View {
        let empty = writePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: Intelligence.symbol).font(.title3).foregroundStyle(Intelligence.gradient(angle: .degrees(30)))
                Text("Написать с ИИ").font(.headline)
                Spacer(minLength: 8)
                Button { ask(false) } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(.secondary)
                        .frame(width: 30, height: 30).background(.quaternary.opacity(0.6), in: .circle).contentShape(.circle)
                }
                .accessibilityLabel("Закрыть")
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Скажите в паре слов, о чём письмо.", text: $writePrompt,
                          prompt: Text(original == nil ? "Скажите в паре слов, о чём письмо." : "Например: согласиться на встречу в пятницу"), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(1...5)
                    .focused($focused, equals: .ask)
                    .submitLabel(.send)
                    .disabled(writeBusy)
                    .onSubmit { startWriting() }
                    // A field of several lines takes Return as a new line.
                    .onChange(of: writePrompt) { if writePrompt.hasSuffix("\n") { writePrompt.removeLast(); startWriting() } }
                    .accessibilityIdentifier("compose.ask")
                    .padding(.vertical, 6)
                Button { startWriting() } label: {
                    ZStack {
                        Circle().fill(empty ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Intelligence.gradient(angle: .degrees(30))))
                        if writeBusy { ProgressView().controlSize(.small).tint(.white) } else {
                            Image(systemName: "arrow.up").font(.body.weight(.bold)).foregroundStyle(empty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white))
                        }
                    }
                    .frame(width: 34, height: 34).contentShape(.circle)
                    .animation(Motion.smooth, value: empty)
                }
                .disabled(empty || writeBusy)
                .accessibilityLabel("Написать")
            }
            if let writeProblem {
                Label(writeProblem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, 18).padding(.trailing, 12).padding(.vertical, 14)
    }

    private func startWriting() {
        guard !writeBusy, !writePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Haptics.play(.tap)
        Task { await writeLetter() }
    }

    private func writeLetter() async {
        writeBusy = true
        writeProblem = nil
        defer { writeBusy = false }
        #if DEBUG
        if let fake = ProcessInfo.processInfo.environment["GM_FAKE_DRAFT"] {
            try? await Task.sleep(for: .seconds(4))
            text = fake + "\n\n" + text.trimmingCharacters(in: .newlines)
            writePrompt = ""
            ask(false)
            return
        }
        #endif
        var letter = ""
        if let original, !draft.inReplyTo.isEmpty {
            letter = (try? await store.engine.messagePlainText(
                accountId: original.accountId, mailbox: original.mailbox, uid: original.uid)) ?? ""
        }
        do {
            let written = try await AIAssistant.draft(asked: writePrompt, replyingTo: letter, from: original.map(sender) ?? "",
                                                      me: store.composingAccount?.displayName ?? "",
                                                      signature: AccountSignatures.effective(original?.accountId ?? store.composingAccount?.id ?? "", answering: original != nil),
                                                      example: ReplyExample.text(of: address(of: original?.accountId ?? store.composingAccount?.id ?? "")))
            guard !written.isEmpty else { writeProblem = String(localized: "Модель ничего не написала. Попробуйте сказать иначе."); return }
            // Above what the letter already holds (a signature), not instead of it.
            let rest = text.trimmingCharacters(in: .newlines)
            text = rest.isEmpty ? written : written + "\n\n" + rest
            if subject.isEmpty, let first = written.split(separator: "\n").first, first.count < 70, original == nil {
                // No subject yet: not guessed; the person writes it.
            }
            writePrompt = ""
            ask(false)
        } catch {
            writeProblem = error.localizedDescription
        }
    }

    /// The system's Writing Tools (proofread, rewrite, friendly, professional, concise, summary)
    /// on the text being written: the same panel Apple Mail opens.
    private func showWritingTools() {
        #if os(macOS)
        focused = .body
        DispatchQueue.main.async {
            if !NSApp.sendAction(NSSelectorFromString("showWritingTools:"), to: nil, from: nil) {
                NSSound.beep()
            }
        }
        #endif
    }

    private var title: String {
        // The subject, as soon as there is one, as Apple's Mail does.
        if !subject.trimmingCharacters(in: .whitespaces).isEmpty { return subject }
        if !draft.inReplyTo.isEmpty { return String(localized: "Ответ") }
        // A forward is a message made from another one; a mailto: link with a subject is new.
        return original == nil ? String(localized: "Новое письмо") : String(localized: "Пересылка")
    }

    #if os(macOS)
    private var attachmentTiles: some View {
        ForEach(Array(attachments.enumerated()), id: \.offset) { index, file in
            HStack(spacing: 8) {
                Image(systemName: "doc.fill").foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 0) {
                    Text(file.filename).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                    Text(MailFormat.size(UInt32(file.data.count))).font(.caption).foregroundStyle(.secondary)
                }
                Button { withAnimation(Self.smooth) { _ = attachments.remove(at: index) } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).accessibilityLabel("Удалить")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
    #else
    private var attachmentRows: some View {
        ForEach(Array(attachments.enumerated()), id: \.offset) { index, file in
            HStack {
                Image(systemName: "doc")
                Text(file.filename).lineLimit(1)
                Spacer()
                Text(MailFormat.size(UInt32(file.data.count)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    withAnimation(.smooth(duration: 0.3)) { _ = attachments.remove(at: index) }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
    }
    #endif

    @ViewBuilder
    private var progress: some View {
        if isSending || isSaving {
            ProgressView(isSending ? "Отправка…" : "Сохранение…")
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var bccList: [String] { recipients(bcc) }

    private var canSend: Bool {
        !recipients(to).isEmpty && store.composingAccount != nil
    }

    private var message: OutgoingMessage {
        OutgoingMessage(
            to: recipients(to),
            cc: recipients(cc),
            bcc: bccList,
            subject: subject,
            bodyText: fullText,
            attachments: attachments,
            // Carried through untouched: these are what make the answer land
            // in the right conversation on the other side.
            inReplyTo: draft.inReplyTo,
            references: draft.references,
            // The quote as the core wrote it; the core decides whether it
            // went out unedited and so may be sent as HTML as well.
            quotePlain: draft.quotePlain,
            quotedHtml: draft.quotedHtml,
            linkCardsHtml: "",
            from: from,
            fromOnce: fromOnce,
            fromName: fromName,
            sign: signs,
            encrypt: encrypts
        )
    }

    // MARK: Signing and encrypting

    private struct SealTime { let date: Date? }

    private var myAddress: String { from.isEmpty ? store.composingAccount?.email ?? "" : from }
    private var hasCertificate: Bool { Certificates.shared.mine(for: myAddress) != nil }
    private var showsLock: Bool { hasCertificate || encrypts }
    private var signs: Bool { hasCertificate && (signChoice ?? Prefs.signLetters) }
    private var encrypts: Bool { encryptChoice ?? (Prefs.encryptLetters && hasCertificate && !recipients(to).isEmpty && sealProblem == nil) }

    /// Why this letter cannot go encrypted; nil when it can.
    private var sealProblem: String? {
        if !hasCertificate { return Smime.SendProblem.noOwn(myAddress).localizedDescription }
        let nobody = Smime.missing(recipients(to) + recipients(cc))
        if !nobody.isEmpty { return Smime.SendProblem.nobody(nobody).localizedDescription }
        let mine = Set(([store.composingAccount?.email ?? "", myAddress] + (store.composingAccount?.aliases.map(\.email) ?? [])).map { $0.lowercased() })
        return bccList.allSatisfy { mine.contains($0.lowercased()) } ? nil : Smime.SendProblem.hiddenCopy.localizedDescription
    }

    /// As in Apple Mail: a closed blue lock when the letter goes encrypted, an open grey one when it does not.
    private var lockButton: some View {
        Button {
            Haptics.play(.selection)
            Motion.run(Motion.smooth) { encryptChoice = !encrypts }
        } label: {
            Image(systemName: encrypts ? sealProblem == nil ? "lock.fill" : "lock.slash.fill" : "lock.open")
                .foregroundStyle(encrypts ? sealProblem == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
                .frame(minWidth: 30, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Шифрование")
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(Text(verbatim: encrypts ? "1" : "0"))
        .help("Шифрование")
    }

    #if os(macOS)
    private var sealButton: some View {
        Button { signChoice = !signs } label: {
            Image(systemName: signs ? "checkmark.seal.fill" : "seal")
                .foregroundStyle(signs ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(minWidth: 30, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasCertificate)
        .accessibilityLabel("Электронная подпись")
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(Text(verbatim: signs ? "1" : "0"))
        .help("Электронная подпись")
    }
    #endif

    @ViewBuilder
    private var laterMenu: some View {
        Button("Отправить сейчас", systemImage: "paperplane") { Task { await send() } }
        ForEach(SendLaterTimes.suggestions(), id: \.date) { choice in
            Button(choice.title, systemImage: "clock") { Task { await sendLater(at: choice.date) } }
        }
        Button("Отправить позже…", systemImage: "calendar.badge.clock") { choosingTime = true }
        Menu { waitMenu } label: { Label("Ждать ответа", systemImage: Self.waitSymbol) }
    }

    private static let waitSymbol = "clock.arrow.trianglehead.counterclockwise.rotate.90"

    @ViewBuilder
    private var waitMenu: some View {
        AnswerWaitChoices(chosen: waiting) { w in
            Haptics.play(.selection)
            withAnimation(Self.smooth) { waiting = w }
        } other: { choosingWait = true }
    }

    /// What was chosen stands in the letter's head until it goes, with the way to take it back.
    private func waitRow(_ wait: AnswerWait) -> some View {
        HStack(spacing: 8) {
            Menu { waitMenu } label: {
                Label("Вернётся во входящие \(wait.due(from: .now).formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))), если не ответят",
                      systemImage: Self.waitSymbol)
                    .font(.subheadline).multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
            Button { withAnimation(Self.smooth) { waiting = nil } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .accessibilityLabel("Не ждать")
        }
        .foregroundStyle(.tint)
        .padding(.horizontal, Self.side).padding(.vertical, 10)
        // Not sliding down over the subject: a touch there would open its menu.
        .transition(.opacity)
    }

    /// Where the cursor stands, on lines of its own.
    private func insert(_ words: String) {
        guard !words.isEmpty else { return }
        var at = text.startIndex
        if let selection, case .selection(let r) = selection.indices, r.upperBound <= text.endIndex { at = r.upperBound }
        let before = text[..<at], after = text[at...]
        let piece = (before.isEmpty || before.hasSuffix("\n") ? "" : "\n") + words + (after.hasPrefix("\n") || after.isEmpty ? "" : "\n")
        let offset = text.distance(from: text.startIndex, to: at) + piece.count
        text = before + piece + after
        selection = TextSelection(insertionPoint: text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex) ?? text.endIndex)
        focused = .body
    }

    // MARK: Another language

    private func putTranslation(_ words: String, _ newSubject: String, _ language: String) {
        let own = written
        // Translated once more, the first own words are still the ones to go back to.
        let before = untranslated.flatMap { $0.newText == own ? $0 : nil }
        let new = words.trimmingCharacters(in: .whitespacesAndNewlines), oldSubject = subject
        guard exchange(own, for: new) else { return }
        if !newSubject.isEmpty { subject = newSubject }
        withAnimation(Self.smooth) {
            untranslated = .init(text: before?.text ?? own, subject: before?.subject ?? oldSubject, newText: written, newSubject: subject, language: language)
        }
    }

    private func takeBackTranslation(_ b: BeforeTranslation) {
        guard exchange(b.newText, for: b.text) else { return }
        if subject == b.newSubject { subject = b.subject }
        withAnimation(Self.smooth) { untranslated = nil }
    }

    /// The own words of the letter for others; the signature under them stays.
    private func exchange(_ old: String, for new: String) -> Bool {
        guard !old.isEmpty, let at = text.range(of: old) else { return false }
        // The cursor points into the text that goes.
        selection = nil
        text.replaceSubrange(at, with: new)
        return true
    }

    // MARK: Ready texts

    private var templateMenu: some View {
        TemplateChoices(insert: { t in Task { insert(t.filled(name: await recipientName())) } }, edit: { editingTemplates = TemplateEditing(template: $0) },
                        written: written)
    }

    /// What the person wrote: neither the signature nor the letter being answered.
    private var written: String {
        let signature = AccountSignatures.found(in: text, of: store.composingAccount?.id) ?? ""
        let own = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (!signature.isEmpty && own.hasSuffix(signature) ? String(own.dropLast(signature.count)) : own).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first name of the one person this goes to; empty for several, or when nobody knows it.
    private func recipientName() async -> String {
        let people = Set(recipients(to).map { $0.lowercased() })
        guard people.count == 1, let address = people.first else { return "" }
        if let original, original.fromAddr.lowercased() == address, !original.fromName.isEmpty { return LetterTemplate.firstName(original.fromName) }
        let book = await ContactSuggestions.shared.names(of: people)
        let known = book[address] ?? store.recipientNames[address] ?? (try? store.engine.senderNames(addresses: [address]))?[address] ?? ""
        return LetterTemplate.firstName(known)
    }

    // MARK: Sending

    private struct SendTime { let date: Date? }

    private func sendLater(at date: Date) async { await deliver(at: date) }
    private func send() async { await deliver(at: nil) }

    private func deliver(at date: Date?, asIs: Bool = false) async {
        isSending = true
        defer { isSending = false }
        let letter = await prepared()
        if !asIs, letter.attachments.isEmpty, MissingAttachment.isMentioned(subject: draft.inReplyTo.isEmpty && original == nil ? subject : "", text: written) {
            // The sheet with the times goes down first.
            if date != nil { try? await Task.sleep(for: .milliseconds(500)) }
            Haptics.play(.failure)
            withoutFile = SendTime(date: date)
            return
        }
        if letter.encrypt, sealProblem != nil {
            if date != nil { try? await Task.sleep(for: .milliseconds(500)) }
            Haptics.play(.failure)
            cannotEncrypt = SealTime(date: date)
            return
        }
        let gone = if let date { await store.sendLater(letter, at: date, wait: waiting) } else { await store.send(letter, wait: waiting) }
        if gone { finished = true; dismiss() }
    }

    /// The letter as it goes out.
    private func prepared() async -> OutgoingMessage {
        var out = message
        // "Include Attachments with Replies: When Adding Recipients".
        if let original, !draft.inReplyTo.isEmpty, !addedOriginalAttachments,
           Prefs.attachmentsInReplies == "whenRecipients", addsRecipients(to: original) {
            out.attachments += await store.originalAttachments(of: original)
        }
        return out
    }

    /// Someone on the reply who was not on the original.
    private func addsRecipients(to original: MessageHeader) -> Bool {
        let known = Set(([original.fromAddr] + original.toAddrs.split(separator: ",").map(String.init)
            + original.ccAddrs.split(separator: ",").map(String.init)
            + [store.composingAccount?.email ?? ""]).map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        return (recipients(to) + recipients(cc)).contains { !known.contains($0.lowercased()) }
    }

    private var outsideDomains: [String] {
        (recipients(to) + recipients(cc)).filter(Prefs.isOutsideMarkedDomains)
    }

    /// Put another "> " in front of every line the selection touches.
    /// An answer or a letter passed on: a new one has nothing to quote.
    private var answers: Bool { original != nil || !draft.inReplyTo.isEmpty || !draft.quotePlain.isEmpty }

    private func increaseQuoteLevel() {
        guard let selection else { return }
        var ranges: [Range<String.Index>] = []
        switch selection.indices {
        case .selection(let r): ranges = [r]
        case .multiSelection(let set): ranges = Array(set.ranges)
        @unknown default: break
        }
        guard let first = ranges.first, let last = ranges.last else { return }
        let lineStart = text[..<first.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let lineEnd = text[last.upperBound...].firstIndex(of: "\n") ?? text.endIndex
        let lines = text[lineStart..<lineEnd].split(separator: "\n", omittingEmptySubsequences: false)
        let quoted = lines.map { $0.hasPrefix(">") ? ">" + $0 : "> " + $0 }.joined(separator: "\n")
        text.replaceSubrange(lineStart..<lineEnd, with: quoted)
    }

    private func saveDraft() async {
        isSaving = true
        defer { isSaving = false }
        savedTo = await store.saveDraft(message)
    }

    /// Files arrive as security-scoped URLs on both platforms; reading them
    /// without asking first silently yields nothing.
    private func attach(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                ?? "application/octet-stream"
            attachments.append(OutgoingAttachment(
                filename: url.lastPathComponent, mimeType: type, data: data))
        }
    }

    /// Commas and spaces both separate addresses — people type either.
    private func recipients(_ field: String) -> [String] {
        field
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains("@") }
    }
}


/// Lays its children out in rows and starts a new row when one does not fit.
struct WrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (index, frame) in result.frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                  proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            // One that is wider than the row alone is shortened to it: a long address pushed the whole letter
            // out of the screen.
            var size = view.sizeThatFits(.unspecified)
            if size.width > width { size = view.sizeThatFits(ProposedViewSize(width: width, height: nil)); size.width = min(size.width, width) }
            if x > 0, x + size.width > width {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: size.width, height: size.height))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (frames, CGSize(width: maxX, height: y + rowHeight))
    }
}

/// The addresses of one field. A finished address (ended with a comma, a space or
/// Return, or left behind when the field is) becomes a blue capsule, red when it
/// is outside the domains the person marked; tapping a capsule opens it for
/// editing again.
private struct AddressTokens: View {
    @Binding var text: String
    var focus: FocusState<ComposeSheet.Field?>.Binding
    let field: ComposeSheet.Field
    let people: PeopleSearch
    @State private var frame: CGRect = .zero

    @State private var done: [String] = []
    @State private var tail = ""

    private static let separators: Set<Character> = [",", ";", " ", "\n"]

    private var composed: String {
        (done + (tail.isEmpty ? [] : [tail])).joined(separator: ", ")
    }

    private var tailBinding: Binding<String> {
        Binding(
            get: { tail },
            set: { value in
                // A name has spaces in it, an address ends with one.
                if let last = value.last, Self.separators.contains(last), last != " " || value.contains("@") {
                    commit(value)
                } else {
                    tail = value
                }
                text = composed
                people.typed(tail, except: done, frame: frame) { address in
                    commit(address)
                    text = composed
                }
            }
        )
    }

    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(Array(done.enumerated()), id: \.element) { index, address in
                token(address)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                    .onTapGesture {
                        if !tail.isEmpty { commit(tail) }
                        done.remove(at: index)
                        tail = address
                        text = composed
                        focus.wrappedValue = field
                    }
            }
            // The place to type is there while the field is being edited, or empty;
            // a finished row has no blank line under its addresses.
            if focus.wrappedValue == field || done.isEmpty {
                TextField("", text: tailBinding)
                    .focused(focus, equals: field)
                    .onSubmit {
                        guard !tail.isEmpty, !people.pickFirst(for: tail) else { return }
                        commit(tail)
                        text = composed
                    }
                    #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .textContentType(.emailAddress)
                    .frame(minWidth: 140)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.25), value: done)
        .animation(.smooth(duration: 0.25), value: focus.wrappedValue == field)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { focus.wrappedValue = field }
        .onAppear { load(text) }
        // The draft arrives after the screen does; so may a mailto: link.
        .onChange(of: text) { _, new in if new != composed { load(new) } }
        .onChange(of: focus.wrappedValue) { _, now in
            guard now != field, !tail.isEmpty else { return }
            people.stop()
            commit(tail)
            text = composed
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0; people.moved(to: $0) }
        .task(id: done) { await people.learn(done) }
    }

    private func token(_ address: String) -> some View {
        let outside = Prefs.isOutsideMarkedDomains(address)
        let colour: Color = outside ? .red : .accentColor
        // As in the system Mail: the name, when somebody knows it.
        return Text(people.names[address.lowercased()] ?? address)
            .lineLimit(1)
            .font(.callout)
            .foregroundStyle(colour)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(colour.opacity(0.15), in: Capsule())
    }

    /// Addresses may stand apart by spaces; a name without an address stays whole.
    private static func parts(_ value: String) -> [String] {
        value.split(whereSeparator: { $0 != " " && separators.contains($0) }).flatMap { part -> [String] in
            let one = part.trimmingCharacters(in: .whitespaces)
            return one.contains("@") ? one.split(separator: " ").map(String.init) : one.isEmpty ? [] : [one]
        }
    }

    /// Whatever was typed, split into addresses, joins the finished ones.
    private func commit(_ typed: String) {
        let parts = Self.parts(typed)
        // The same address twice is one recipient.
        for part in parts where !done.contains(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) {
            done.append(part)
        }
        tail = ""
    }

    private func load(_ value: String) {
        done = Self.parts(value)
        tail = ""
    }
}
