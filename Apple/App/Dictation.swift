import AVFoundation
import Speech
import SwiftUI

/// Speech to text on the device, live while the person speaks. Nothing is recorded to a file and
/// nothing leaves the phone; a language that is not there yet is loaded from Apple once.
@Observable @MainActor
final class Dictation {
    enum State: Equatable { case off, preparing, loading, listening, denied, failed(String) }

    private(set) var state = State.off
    /// What was said so far: the settled words, and the last ones as they are still being heard.
    private(set) var settled = ""
    private(set) var hearing = ""
    /// How loud it is now, 0…1, for the ring around the button.
    private(set) var level = 0.0
    var text: String { (settled + hearing).trimmingCharacters(in: .whitespacesAndNewlines) }

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var tapped = false
    /// What hears: Apple's analyser, or before iOS 26 the older recogniser.
    @ObservationIgnored private var endFeed: (() -> Void)?
    @ObservationIgnored private var endHearing: ((_ keep: Bool) async -> Void)?
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// Goes up with every start and stop: what an earlier start was still waiting for is then dropped.
    @ObservationIgnored private var turn = 0

    // MARK: Languages

    static let languageKey = "dictationLanguage"

    /// The person's languages first, then the others the system can hear.
    static func languages() async -> (own: [Locale], others: [Locale]) {
        let all: [Locale]
        if #available(iOS 26.0, *) { all = await DictationTranscriber.supportedLocales } else {
            #if os(iOS)
            all = OldEar.languages
            #else
            all = []
            #endif
        }
        var own: [Locale] = []
        for code in Locale.preferredLanguages {
            let wanted = Locale(identifier: code)
            let hit = all.first { $0.identifier(.bcp47) == wanted.identifier(.bcp47) }
                ?? all.first { $0.language.languageCode == wanted.language.languageCode && $0.region == Locale.current.region }
                ?? all.first { $0.language.languageCode == wanted.language.languageCode && $0.region?.identifier == home(of: wanted) }
                ?? all.first { $0.language.languageCode == wanted.language.languageCode }
            if let hit, !own.contains(where: { $0.language.languageCode == hit.language.languageCode }) { own.append(hit) }
        }
        var seen = Set(own.compactMap { $0.language.languageCode })
        let others = all.sorted { name($0) < name($1) }.filter { l in l.language.languageCode.map { seen.insert($0).inserted } ?? false }
        return (own, others)
    }

    /// Where a language is at home: "en" is en-US, "de" is de-DE.
    private static func home(of locale: Locale) -> String? {
        locale.language.languageCode.flatMap { Locale.Language(identifier: $0.identifier).maximalIdentifier.split(separator: "-").last.map(String.init) }
    }

    static func name(_ locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier ?? locale.identifier
        return (Locale.current.localizedString(forLanguageCode: code) ?? code).localizedCapitalized
    }

    // MARK: Listening

    func start(_ locale: Locale, hints: [String]) async {
        await stop()
        turn += 1
        let mine = turn
        settled = ""
        hearing = ""
        state = .preparing
        guard await AVCaptureDevice.requestAccess(for: .audio) else { if mine == turn { state = .denied }; return }
        guard mine == turn else { return }
        guard #available(iOS 26.0, *) else {
            #if os(iOS)
            await startOld(locale, hints: hints, mine: mine)
            #endif
            return
        }
        do {
            let ear = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
            if let load = try await AssetInventory.assetInstallationRequest(supporting: [ear]) {
                guard mine == turn else { return }
                state = .loading
                try await load.downloadAndInstall()
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [ear]) else { throw CocoaError(.featureUnsupported) }
            guard mine == turn else { return }
            let analyzer = SpeechAnalyzer(modules: [ear])
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try? await analyzer.setContext(context)
            let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
            try await analyzer.start(inputSequence: input)
            guard mine == turn else { await analyzer.cancelAndFinishNow(); return }
            endFeed = { feed.finish() }
            endHearing = { [weak self] keep in
                guard keep else { return await analyzer.cancelAndFinishNow() }
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
                await self?.reading?.value
            }
            reading = Task { [weak self] in
                do {
                    for try await result in ear.results {
                        guard let self, mine == self.turn else { return }
                        let words = String(result.text.characters)
                        if result.isFinal { self.settled += words; self.hearing = "" } else { self.hearing = words }
                    }
                } catch {
                    guard let self, mine == self.turn, self.state == .listening else { return }
                    self.silence()
                    self.state = .failed(error.localizedDescription)
                }
            }
            try listen(as: format) { feed.yield(AnalyzerInput(buffer: $0)) }
            state = .listening
            Haptics.play(.selection)
        } catch {
            guard mine == turn else { return }
            silence()
            state = .failed(error.localizedDescription)
        }
    }

    #if os(iOS)
    private func startOld(_ locale: Locale, hints: [String], mine: Int) async {
        guard await OldEar.allowed() else { if mine == turn { state = .denied }; return }
        guard mine == turn else { return }
        do {
            guard let ear = OldEar(locale, hints: hints) else { throw CocoaError(.featureUnsupported) }
            endHearing = { keep in if keep { await ear.finish() } else { ear.cancel() } }
            ear.listen { [weak self] words, last in
                guard let self, mine == self.turn else { return }
                (self.settled, self.hearing) = last ? (words, "") : ("", words)
            } failed: { [weak self] why in
                guard let self, mine == self.turn, self.state == .listening else { return }
                self.silence()
                self.state = .failed(why)
            }
            try listen(as: nil, into: ear.tap)
            state = .listening
            Haptics.play(.selection)
        } catch {
            guard mine == turn else { return }
            silence()
            state = .failed(error.localizedDescription)
        }
    }
    #endif

    /// Ends the listening and gives everything that was said, the last words included.
    @discardableResult
    func stop() async -> String {
        guard state != .off else { return text }
        let wasListening = state == .listening
        silence()
        if !wasListening { turn += 1 }
        await endHearing?(wasListening)
        endHearing = nil
        reading = nil
        state = .off
        return text
    }

    /// `wanted`: the sound the listener asks for; nil, as the microphone gives it.
    private func listen(as wanted: AVAudioFormat?, into feed: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
        #if DEBUG
        // `-debugDictationAudio <file>`: heard instead of the microphone, at the speed of speech.
        if let path = UserDefaults.standard.string(forKey: "debugDictationAudio") {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path)), own = file.processingFormat, format = wanted ?? own
            guard let converter = AVAudioConverter(from: own, to: format) else { throw CocoaError(.featureUnsupported) }
            let tap = Self.tap(converter, format, feed) { [weak self] now in Task { @MainActor in self?.level = now } }
            Task {
                while let buffer = AVAudioPCMBuffer(pcmFormat: own, frameCapacity: 4096), (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 {
                    tap(buffer, AVAudioTime(hostTime: 0))
                    try? await Task.sleep(for: .seconds(Double(buffer.frameLength) / own.sampleRate))
                }
            }
            return
        }
        #endif
        let mic = engine.inputNode, own = mic.outputFormat(forBus: 0), format = wanted ?? own
        guard own.sampleRate > 0, own.channelCount > 0, let converter = AVAudioConverter(from: own, to: format) else { throw CocoaError(.featureUnsupported) }
        converter.primeMethod = .none
        let loud: @Sendable (Double) -> Void = { [weak self] now in Task { @MainActor in self?.level = now } }
        mic.installTap(onBus: 0, bufferSize: 4096, format: own, block: Self.tap(converter, format, feed, loud))
        tapped = true
        engine.prepare()
        try engine.start()
    }

    /// Made outside the main actor: the microphone calls it on its own thread.
    private nonisolated static func tap(_ converter: AVAudioConverter, _ format: AVAudioFormat, _ feed: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
                                        _ loud: @escaping @Sendable (Double) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let room = AVAudioFrameCount((Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate).rounded(.up)) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
            var given = false
            converter.convert(to: out, error: nil) { _, status in
                status.pointee = given ? .noDataNow : .haveData
                defer { given = true }
                return given ? nil : buffer
            }
            if out.frameLength > 0 { feed(out) }
            guard let wave = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += wave[i] * wave[i] }
            let decibel = 10 * log10(max(sum / Float(buffer.frameLength), 1e-9))
            loud(min(max((Double(decibel) + 50) / 40, 0), 1))
        }
    }

    private func silence() {
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        if engine.isRunning { engine.stop() }
        endFeed?()
        endFeed = nil
        level = 0
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    // MARK: Names it should know

    /// Names speech alone would get wrong ("Аполло кино" was heard as "около кино"): people of the
    /// address book, the person's places, where their events were, and cinemas. A hundred at most.
    static func hints(for locale: Locale, model: CalendarStore) async -> [String] {
        let cyrillic = ["ru", "uk", "bg"].contains(locale.language.languageCode?.identifier ?? "")
        var names = MyPlaces.shared.places.map(\.name)
        // Few of them: with a long list of cinemas none is heard (tried 2026-12-23). "Аполло кино" as it is
        // said in a sentence helps, "Аполло Кино" does not.
        names += cyrillic ? ["Аполло", "Аполло кино", "Синеплекс"] : ["Apollo", "Apollo Kino", "Caligari", "Cineplex"]
        let events = await model.events(from: .now.addingTimeInterval(-120 * 86400), to: .now.addingTimeInterval(60 * 86400))
        names += events.map { PlaceMaps.title(of: EventPlace($0.location)) }.filter { (3...40).contains($0.count) && !$0.contains("://") }
        names += await ContactSuggestions.shared.knownNames()
        var out: [String] = [], seen = Set<String>()
        for name in names {
            var name = name
            if cyrillic, SpokenEvent.isLatin(name) { name = name.applyingTransform(StringTransform("Latin-Cyrillic"), reverse: false) ?? name }
            if name.count > 2, seen.insert(name.lowercased()).inserted { out.append(name) }
            if out.count == 100 { break }
        }
        return out
    }
}

/// The page that listens: the words as they are heard, the button that ends it, the language.
struct DictationPage: View {
    let model: CalendarStore
    let write: () -> Void
    let done: (String) -> Void

    @State private var ear = Dictation()
    @State private var own: [Locale] = []
    @State private var others: [Locale] = []
    @State private var locale: Locale?
    @State private var ending = false
    @AppStorage(Dictation.languageKey) private var remembered = ""
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if ear.text.isEmpty { hint } else {
                        (Text(ear.settled) + Text(ear.hearing).foregroundStyle(.secondary))
                            .font(.title2)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            Text(status).font(.footnote).foregroundStyle(.secondary).padding(.bottom, 12)
            controls.padding(.bottom, 24)
        }
        .animation(Motion.smooth, value: ear.state)
        .task {
            (own, others) = await Dictation.languages()
            let all = own + others
            locale = all.first { $0.identifier == remembered } ?? own.first ?? others.first
            await listen()
        }
        .onDisappear { Task { await ear.stop() } }
    }

    @ViewBuilder private var hint: some View {
        switch ear.state {
        case .denied:
            ContentUnavailableView {
                Label("Нет доступа к микрофону", systemImage: "mic.slash")
            } description: {
                Text("Разрешите микрофон в Настройках, чтобы диктовать события.")
            } actions: {
                #if os(iOS)
                Button("Открыть Настройки") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                #endif
                Button("Ввести текст", action: write)
            }
        case .failed(let why):
            ContentUnavailableView {
                Label("Не получилось послушать", systemImage: "waveform.slash")
            } description: { Text(why) } actions: { Button("Ввести текст", action: write) }
        default:
            Text("Скажите, что, когда, где и с кем").font(.title2)
            Text("Например: «12 января с 16:45 до 18 часов стоматолог, Вильгельмштрассе 5, Висбаден» или «в пятницу в 15 часов кино Аполло, пригласи Анну».")
                .foregroundStyle(.secondary)
        }
    }

    private var status: LocalizedStringKey {
        switch ear.state {
        case .loading: "Загружается язык…"
        case .preparing: "Секунду…"
        case .listening: "Слушаю. Нажмите, когда закончите."
        default: "Нажмите, чтобы говорить"
        }
    }

    private var controls: some View {
        ZStack {
            Button { Task { await press() } } label: {
                Image(systemName: ear.state == .listening ? "stop.fill" : "mic.fill")
                    .font(.title).foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .opacity(busy ? 0 : 1)
                    .frame(width: 76, height: 76)
                    .background(ear.state == .listening ? AnyShapeStyle(.red) : AnyShapeStyle(.tint), in: .circle)
                    .background {
                        Circle().fill(.red.opacity(0.22))
                            .scaleEffect(ear.state == .listening && !still ? 1 + ear.level * 0.55 : 1)
                            .animation(.easeOut(duration: 0.12), value: ear.level)
                    }
                    .overlay { if busy { ProgressView().controlSize(.large).tint(.white) } }
            }
            .buttonStyle(.plain)
            .disabled(busy || locale == nil)
            .accessibilityLabel(ear.state == .listening ? "Готово" : "Диктовать")
            HStack {
                languageMenu
                Spacer()
            }
            .padding(.horizontal, 20)
        }
    }

    private var busy: Bool { ending || ear.state == .preparing || ear.state == .loading }

    private var languageMenu: some View {
        Menu {
            ForEach(own, id: \.identifier) { choice($0) }
            if !others.isEmpty { Menu("Другие языки") { ForEach(others, id: \.identifier) { choice($0) } } }
        } label: {
            Label(locale?.language.languageCode?.identifier.uppercased() ?? "…", systemImage: "globe").font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .contentShape(Capsule())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Язык диктовки")
    }

    private func choice(_ l: Locale) -> some View {
        Toggle(Dictation.name(l), isOn: Binding(get: { locale?.identifier == l.identifier }, set: { _ in
            locale = l
            remembered = l.identifier
            Task { await listen() }
        }))
    }

    private func listen() async {
        guard let locale else { return }
        await ear.start(locale, hints: await Dictation.hints(for: locale, model: model))
    }

    private func press() async {
        guard ear.state == .listening else { return await listen() }
        ending = true
        let said = await ear.stop()
        ending = false
        Haptics.play(.selection)
        if said.count > 3 { done(said) }
    }
}
