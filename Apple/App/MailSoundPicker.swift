import SwiftUI
import AVFoundation

/// Plays a sound once so the person hears it as they pick.
@MainActor
enum SoundPreview {
    private static var player: AVAudioPlayer?

    #if os(macOS)
    /// Apple Mail's own, read where the system keeps it; without it the system's whoosh.
    private static let whoosh = ["/System/Applications/Mail.app/Contents/Resources/Mail Sent.aiff",
                                 "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/AlertTones/Classic/Swoosh.m4r"]
        .lazy.compactMap { NSSound(contentsOfFile: $0, byReference: true) }.first
    #endif

    /// A letter has gone out. On the iPhone the system's sound of sent mail, silent when the phone is.
    @discardableResult static func sent() -> Bool {
        #if os(macOS)
        whoosh?.stop()
        return whoosh?.play() ?? false
        #else
        AudioServicesPlaySystemSound(1001)
        return true
        #endif
    }

    static func play(_ sound: MailSound) {
        player?.stop()
        player = nil
        guard sound != .none else { return }
        if sound == .system {
            #if os(macOS)
            NSSound(named: "Glass")?.play()
            #else
            AudioServicesPlaySystemSound(1007)
            #endif
            return
        }
        guard let url = Bundle.main.url(forResource: sound.rawValue, withExtension: "caf") else { return }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.play()
    }
}

/// The sound of new mail: for one mailbox ("like all" is allowed) or for all of them.
struct MailSoundPicker: View {
    /// Nil is the one for all mailboxes.
    let account: String?
    @State private var choice: String

    init(account: String?) {
        self.account = account
        _choice = State(initialValue: account.map { MailSounds.own($0)?.rawValue ?? "same" } ?? MailSounds.general.rawValue)
    }

    var body: some View {
        Picker("Звук новой почты", selection: $choice) {
            if account != nil { Text("Как у всех ящиков").tag("same") }
            ForEach(MailSound.allCases) { Text($0.title).tag($0.rawValue) }
        }
        .onChange(of: choice) { _, new in
            let sound = MailSound(rawValue: new)
            if let account { MailSounds.setOwn(sound, for: account) } else if let sound { MailSounds.general = sound }
            SoundPreview.play(sound ?? MailSounds.general)
        }
    }
}
