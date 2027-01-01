#if os(iOS)
import SwiftUI
import Translation

/// Before iOS 26 Apple's translator works only through a view on the screen: `OldTranslatorHost` lends its session.
/// One text after another; only with languages that are on the device already.
@MainActor @Observable
final class OldTranslator {
    static let shared = OldTranslator()

    struct Job { let texts: [String], from: String, to: String, done: CheckedContinuation<[String]?, Never> }
    @ObservationIgnored private var waiting: [Job] = []
    @ObservationIgnored private var now: Job?
    fileprivate var configuration: TranslationSession.Configuration?

    func translate(_ texts: [String], from: String, to: String) async -> [String]? {
        await withCheckedContinuation { c in
            waiting.append(Job(texts: texts, from: from, to: to, done: c))
            next()
        }
    }

    private func next() {
        guard now == nil, !waiting.isEmpty else { return }
        let job = waiting.removeFirst()
        now = job
        let source = Locale.Language(identifier: job.from), target = Locale.Language(identifier: job.to)
        if configuration?.source == source, configuration?.target == target { configuration?.invalidate() } else { configuration = .init(source: source, target: target) }
    }

    fileprivate func work(_ session: TranslationSession) async {
        guard let job = now else { return }
        let requests = job.texts.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: String($0)) }
        var out: [String]?
        if let answers = try? await session.translations(from: requests), answers.count == job.texts.count {
            var texts = job.texts
            for a in answers { if let i = a.clientIdentifier.flatMap(Int.init), texts.indices.contains(i) { texts[i] = a.targetText } }
            out = texts
        }
        now = nil
        job.done.resume(returning: out)
        next()
    }
}

struct OldTranslatorHost: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) { content } else {
            content.translationTask(OldTranslator.shared.configuration) { await OldTranslator.shared.work($0) }
        }
    }
}
#endif
