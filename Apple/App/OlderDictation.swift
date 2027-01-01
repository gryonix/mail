#if os(iOS)
import AVFoundation
import Speech

/// Speech to text before iOS 26: Apple's older recogniser, and only where it works on the device itself.
/// A language that would be heard on a server is not offered.
@MainActor
final class OldEar {
    private let recogniser: SFSpeechRecognizer
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var over: CheckedContinuation<Void, Never>?
    private var isOver = false

    static var languages: [Locale] {
        SFSpeechRecognizer.supportedLocales().filter { SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true }
    }

    static func allowed() async -> Bool {
        await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
    }

    init?(_ locale: Locale, hints: [String]) {
        guard let r = SFSpeechRecognizer(locale: locale), r.supportsOnDeviceRecognition else { return nil }
        recogniser = r
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = hints
    }

    /// Every buffer of the microphone, on its own thread.
    var tap: @Sendable (AVAudioPCMBuffer) -> Void { { [request] in request.append($0) } }

    /// `heard`: all of it so far, and whether it is settled.
    func listen(_ heard: @escaping @MainActor (String, Bool) -> Void, failed: @escaping @MainActor (String) -> Void) {
        task = recogniser.recognitionTask(with: request) { [weak self] result, error in
            let words = result?.bestTranscription.formattedString, last = result?.isFinal ?? false, why = error?.localizedDescription
            Task { @MainActor in
                if let words { heard(words, last) }
                if !last, let why, self?.isOver == false, self?.over == nil { failed(why) }
                if last || why != nil { self?.end() }
            }
        }
    }

    private func end() {
        isOver = true
        over?.resume()
        over = nil
    }

    /// Waits for the last words.
    func finish() async {
        request.endAudio()
        guard !isOver else { return }
        let late = Task { try await Task.sleep(for: .seconds(4)); task?.cancel(); end() }
        await withCheckedContinuation { over = $0 }
        late.cancel()
    }

    func cancel() { isOver = true; task?.cancel() }

    /// The words of a recording.
    static func read(_ file: URL, _ locale: Locale) async throws -> String {
        guard await allowed(), let r = SFSpeechRecognizer(locale: locale), r.supportsOnDeviceRecognition else { throw CocoaError(.featureUnsupported) }
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        return try await withCheckedThrowingContinuation { c in
            var told = false
            r.recognitionTask(with: request) { result, error in
                guard !told else { return }
                if let result, result.isFinal { told = true; c.resume(returning: result.bestTranscription.formattedString) }
                else if let error { told = true; c.resume(throwing: error) }
            }
        }
    }
}
#endif
