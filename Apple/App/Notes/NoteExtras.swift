import AVFoundation
import QuickLook
import Speech
import SwiftUI
#if os(iOS)
import VisionKit
#endif

/// The way to a note from another one.
enum NoteLink {
    static func to(_ note: Note) -> String { "gryonixmail://note?id=" + note.id }
    static func id(in url: URL) -> String? {
        guard url.scheme?.lowercased() == "gryonixmail", url.host?.lowercased() == "note" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
    }
}

/// "Add Link": an address, or one of the notes.
struct NoteLinkPage: View {
    let writer: NoteWriter
    let from: String
    @State private var to = ""
    @State private var name = ""
    @State private var chosen: Note?
    @State private var store = NotesStore.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var here: Bool

    private var found: [Note] {
        let words = to.trimmingCharacters(in: .whitespaces)
        if words.contains("://") || chosen != nil { return [] }
        return Array((words.isEmpty ? store.list(nil, order: .edited) : store.search(words)).filter { $0.id != from }.prefix(12))
    }
    private var address: String? {
        if let chosen { return NoteLink.to(chosen) }
        let s = to.trimmingCharacters(in: .whitespaces)
        guard s.contains("."), !s.contains(" ") else { return nil }
        return URL(string: s.contains("://") || s.hasPrefix("mailto:") ? s : s.contains("@") ? "mailto:" + s : "https://" + s)?.absoluteString
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Ссылка на") {
                    if let chosen {
                        HStack {
                            Label(chosen.title.isEmpty ? String(localized: "Новая заметка") : chosen.title, systemImage: "note.text")
                            Spacer()
                            Button { self.chosen = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain).accessibilityLabel("Удалить ссылку")
                        }
                    } else {
                        TextField("Название заметки или адрес", text: $to).focused($here).autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never).keyboardType(.webSearch)
                            #endif
                            .onSubmit(add)
                            .accessibilityIdentifier("note.link.to")
                    }
                }
                if !found.isEmpty {
                    Section("Заметки") {
                        ForEach(found) { n in
                            Button { withAnimation(Motion.smooth) { chosen = n } } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(n.title.isEmpty ? String(localized: "Новая заметка") : n.title).foregroundStyle(.primary).lineLimit(1)
                                    Text(store.name(of: store.home(of: n))).font(.footnote).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Section("Название") { TextField("Название", text: $name, prompt: Text(chosen?.title ?? String(localized: "Необязательно"))) }
            }
            .formStyle(.grouped)
            .navigationTitle(writer.tools.link == nil ? "Добавить ссылку" : "Изменить ссылку")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CancelButton { dismiss() }.tint(.primary) }
                ToolbarItem(placement: .confirmationAction) { ConfirmButton(action: add).disabled(address == nil) }
            }
        }
        .tint(.notes)
        .onAppear {
            here = true
            if let r = writer.view?.selected, r.length > 0 { name = (writer.storage.string as NSString).substring(with: r).replacingOccurrences(of: "\n", with: " ") }
        }
        #if os(macOS)
        .frame(width: 420, height: 440)
        #endif
    }

    private func add() {
        guard let address else { return }
        let n = name.trimmingCharacters(in: .whitespaces)
        dismiss()
        writer.link(address, name: n.isEmpty ? chosen?.title ?? "" : n)
    }
}

// MARK: - Everything that is attached

/// "View Attachments": what lies in the notes of a place, by kind.
struct NoteAttachments: View {
    let notes: [Note]
    let open: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var shown: URL?

    private struct Item: Identifiable { let id: String; let note: Note; let line: NoteLine }

    private func items(_ fit: (NoteLine) -> Bool) -> [Item] {
        notes.flatMap { n in NotesStore.shared.lines(of: n).enumerated().filter { fit($0.element) }.map { Item(id: "\(n.id)-\($0.offset)", note: n, line: $0.element) } }
    }

    var body: some View {
        let pictures = items { $0.kind == .picture }, scans = items { $0.scan == true }, drawings = items { $0.kind == .drawing }
        let files = items { $0.kind == .file && $0.scan != true }, sounds = items { $0.kind == .audio }
        let sites = items { $0.runs.contains { $0.link?.hasPrefix("http") == true } }
        let none = pictures.isEmpty && scans.isEmpty && drawings.isEmpty && files.isEmpty && sounds.isEmpty && sites.isEmpty
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if !pictures.isEmpty {
                        part("Фото и видео") {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
                                ForEach(pictures) { i in
                                    Color.clear.aspectRatio(1, contentMode: .fit)
                                        .overlay { if let f = i.line.file, let image = NotePictures.image(f) { Image(note: image).resizable().scaledToFill() } }
                                        .clipShape(.rect(cornerRadius: 10, style: .continuous)).contentShape(Rectangle())
                                        .onTapGesture { shown = NoteFileAccess.url(i.line) }.contextMenu { menu(i) }.accessibilityLabel("Изображение").accessibilityAddTraits(.isButton)
                                }
                            }
                        }
                    }
                    if !drawings.isEmpty {
                        part("Рисунки") {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                                ForEach(drawings) { i in
                                    NoteDrawingImage(line: i.line, width: 160).frame(height: 110).frame(maxWidth: .infinity)
                                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10, style: .continuous)).contentShape(Rectangle())
                                        .onTapGesture { dismiss(); open(i.note.id) }.contextMenu { menu(i) }.accessibilityLabel("Рисунок").accessibilityAddTraits(.isButton)
                                }
                            }
                        }
                    }
                    if !scans.isEmpty { part("Отсканированное") { ForEach(scans) { row($0, "doc.viewfinder") } } }
                    if !files.isEmpty { part("Документы") { ForEach(files) { row($0, "doc") } } }
                    if !sounds.isEmpty { part("Аудио") { ForEach(sounds) { row($0, "waveform") } } }
                    if !sites.isEmpty { part("Сайты") { ForEach(sites) { site($0) } } }
                }
                .padding(18)
            }
            .overlay { if none { ContentUnavailableView("Нет вложений", systemImage: "paperclip") } }
            .quickLookPreview($shown)
            .navigationTitle("Вложения")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() }.tint(.primary) } }
        }
        .tint(.notes)
        #if os(macOS)
        .frame(width: 560, height: 520)
        #endif
    }

    private func part(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) { Text(title).font(.title3.bold()); content() }
    }

    @ViewBuilder private func menu(_ i: Item) -> some View {
        Button { dismiss(); open(i.note.id) } label: { Label("Показать в заметке", systemImage: "note.text") }
        if let url = NoteFileAccess.url(i.line) { ShareLink(item: url) { Label("Поделиться", systemImage: "square.and.arrow.up") } }
    }

    private func row(_ i: Item, _ symbol: String) -> some View {
        Button { if i.line.kind == .audio { NotePlayer.shared.toggle(i.line) } else { shown = NoteFileAccess.url(i.line) } } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title3).foregroundStyle(Color.notes).frame(width: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(i.line.name ?? "").foregroundStyle(.primary).lineLimit(1)
                    Text(i.note.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12, style: .continuous)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).contextMenu { menu(i) }
    }

    @ViewBuilder private func site(_ i: Item) -> some View {
        ForEach(i.line.runs.compactMap(\.link).filter { $0.hasPrefix("http://") || $0.hasPrefix("https://") }, id: \.self) { l in
            Button { if let url = URL(string: l) { openURL(url) } } label: {
                HStack(spacing: 12) {
                    Image(systemName: "safari").font(.title3).foregroundStyle(Color.notes).frame(width: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(string: l)?.host() ?? l).foregroundStyle(.primary).lineLimit(1)
                        Text(i.note.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12, style: .continuous)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { Button { dismiss(); open(i.note.id) } label: { Label("Показать в заметке", systemImage: "note.text") } }
        }
    }
}

// MARK: - Recording

/// Records a sound for a note.
@MainActor @Observable
final class NoteRecorder {
    private(set) var runs = false
    private(set) var paused = false
    private(set) var denied = false
    private(set) var seconds = 0.0
    private(set) var levels: [CGFloat] = []
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var clock: Task<Void, Never>?
    let url = URL.temporaryDirectory.appending(path: "note-\(UUID().uuidString).m4a")

    func start() async {
        guard await AVAudioApplication.requestRecordPermission() else { denied = true; return }
        NotePlayer.shared.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        guard let r = try? AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]) else { return }
        r.isMeteringEnabled = true
        r.record()
        recorder = r
        runs = true
        clock = Task {
            while !Task.isCancelled {
                if !paused {
                    r.updateMeters()
                    seconds = r.currentTime
                    levels.append(CGFloat(pow(10, r.averagePower(forChannel: 0) / 28)))
                    if levels.count > 46 { levels.removeFirst() }
                }
                try? await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    func pause() { if paused { recorder?.record() } else { recorder?.pause() }; paused.toggle() }

    func stop() {
        clock?.cancel()
        recorder?.stop()
        recorder = nil
        runs = false
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

struct NoteRecordPage: View {
    let done: (URL, Double, String) -> Void
    @State private var recorder = NoteRecorder()
    @State private var name = String(localized: "Новая запись")
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 26) {
                TextField("Название записи", text: $name).font(.title2.bold()).multilineTextAlignment(.center).textFieldStyle(.plain)
                HStack(spacing: 4) {
                    ForEach(Array(recorder.levels.enumerated()), id: \.offset) { _, l in
                        Capsule().fill(Color.notes).frame(width: 3, height: 4 + 90 * min(max(l, 0), 1))
                    }
                }
                .frame(height: 100).frame(maxWidth: .infinity)
                .animation(.linear(duration: 0.07), value: recorder.levels.count)
                Text(Duration.seconds(recorder.seconds).formatted(.time(pattern: .minuteSecond))).font(.system(size: 44, weight: .light)).monospacedDigit().contentTransition(.numericText())
                if recorder.denied {
                    VStack(spacing: 8) {
                        Text("Разрешите доступ к микрофону в Настройках.").foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        #if os(iOS)
                        Button("Открыть Настройки") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                        #endif
                    }
                }
                Button {
                    Haptics.play(.tap)
                    if recorder.runs { recorder.pause() } else { Task { await recorder.start() } }
                } label: {
                    Image(systemName: recorder.runs && !recorder.paused ? "pause.fill" : recorder.paused ? "play.fill" : "circle.fill")
                        .font(.system(size: recorder.runs ? 26 : 44)).foregroundStyle(.red).contentTransition(.symbolEffect(.replace))
                        .frame(width: 72, height: 72).contentShape(.circle)
                }
                .buttonStyle(.plain).frosted(.regular.interactive(), in: .circle)
                .accessibilityLabel(recorder.runs && !recorder.paused ? "Приостановить" : "Записать")
            }
            .padding(24)
            .navigationTitle("Записать аудио")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CancelButton { recorder.stop(); dismiss() }.tint(.primary) }
                ToolbarItem(placement: .confirmationAction) {
                    ConfirmButton { let s = recorder.seconds; recorder.stop(); done(recorder.url, s, name); dismiss() }.disabled(recorder.seconds < 0.3)
                }
            }
        }
        .tint(.notes)
        .interactiveDismissDisabled(recorder.runs)
        .task { await recorder.start() }
        .onDisappear { recorder.stop() }
        #if os(iOS)
        .presentationDetents([.medium])
        #else
        .frame(width: 380, height: 420)
        #endif
    }
}

/// What was said in a recording, written under it. On the device itself.
@MainActor
enum NoteTranscript {
    static func add(_ model: NoteBlockModel) async {
        guard let url = NoteFileAccess.url(model.line), let file = try? AVAudioFile(forReading: url) else { return }
        let (own, _) = await Dictation.languages()
        guard let locale = own.first else { return model.ask(.say(String(localized: "Для этого языка расшифровки нет."))) }
        do {
            let text = try await words(of: file, url, locale).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { model.ask(.say(String(localized: "В этой записи нет слов."))) } else { say(model, text) }
        } catch {
            DebugLog.write("notes: no transcript: \(error)")
            model.ask(.say(String(localized: "Расшифровать запись не удалось.")))
        }
    }

    private static func words(of file: AVAudioFile, _ url: URL, _ locale: Locale) async throws -> String {
        guard #available(iOS 26.0, *) else {
            #if os(iOS)
            return try await OldEar.read(url, locale)
            #else
            throw CocoaError(.featureUnsupported)
            #endif
        }
        let reader = DictationTranscriber(locale: locale, preset: .longDictation)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [reader]) { try await request.downloadAndInstall() }
        let work = SpeechAnalyzer(modules: [reader])
        let words = Task { var all = ""; for try await r in reader.results where r.isFinal { all += String(r.text.characters) }; return all }
        if let last = try await work.analyzeSequence(from: file) { try await work.finalizeAndFinish(through: last) } else { await work.cancelAndFinishNow() }
        return try await words.value
    }

    private static func say(_ model: NoteBlockModel, _ text: String) {
        model.writer?.replace(model, with: [model.line, NoteLine(.quote, text), NoteLine()])
    }
}

// MARK: - The camera

#if os(iOS)
/// Pages from the camera, kept together as one PDF.
struct NoteScanner: UIViewControllerRepresentable {
    let done: (Data?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let c = VNDocumentCameraViewController()
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let done: (Data?) -> Void
        init(_ done: @escaping (Data?) -> Void) { self.done = done }

        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let pages = (0..<scan.pageCount).map(scan.imageOfPage)
            done(Self.pdf(pages))
        }
        func documentCameraViewControllerDidCancel(_ c: VNDocumentCameraViewController) { done(nil) }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFailWithError error: any Error) { done(nil) }

        static func pdf(_ pages: [UIImage]) -> Data? {
            guard !pages.isEmpty else { return nil }
            return UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842)).pdfData { c in
                for p in pages {
                    let box = CGRect(x: 0, y: 0, width: 595, height: 595 * p.size.height / max(p.size.width, 1))
                    c.beginPage(withBounds: box, pageInfo: [:])
                    // A photo in full size would make a PDF of many megabytes.
                    (p.preparingThumbnail(of: CGSize(width: 1500, height: 1500 * box.height / box.width)).flatMap { $0.jpegData(compressionQuality: 0.7) }.flatMap(UIImage.init(data:)) ?? p).draw(in: box)
                }
            }
        }
    }
}

struct NoteCamera: UIViewControllerRepresentable {
    enum Taken { case photo(UIImage), video(URL) }
    let done: (Taken?) -> Void

    static var isThere: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let c = UIImagePickerController()
        c.sourceType = .camera
        c.mediaTypes = ["public.image", "public.movie"]
        c.videoQuality = .typeMedium
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (Taken?) -> Void
        init(_ done: @escaping (Taken?) -> Void) { self.done = done }
        func imagePickerController(_ c: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let url = info[.mediaURL] as? URL { done(.video(url)) } else { done((info[.originalImage] as? UIImage).map(Taken.photo)) }
        }
        func imagePickerControllerDidCancel(_ c: UIImagePickerController) { done(nil) }
    }
}
#endif
