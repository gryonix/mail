#if os(macOS)
import AppKit
import SwiftUI

/// Which app opens addresses on this Mac. macOS does not let a sandboxed app make itself the one: the person
/// chooses it in the settings of Apple's Mail.
struct DefaultMailSection: View {
    @State private var chosen: URL?

    private var isOurs: Bool { chosen.flatMap { Bundle(url: $0)?.bundleIdentifier } == Bundle.main.bundleIdentifier }
    private var name: String {
        guard let chosen else { return "—" }
        let shown = FileManager.default.displayName(atPath: chosen.path)
        return isOurs ? "gryonixMail" : shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
    }

    var body: some View {
        Section {
            LabeledContent("Почта по умолчанию") {
                HStack(spacing: 6) {
                    if isOurs { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    Text(name)
                }
            }
            if !isOurs {
                Button("Открыть Apple Mail") {
                    NSWorkspace.shared.openApplication(at: URL(filePath: "/System/Applications/Mail.app"), configuration: .init())
                }
            }
        } footer: {
            if !isOurs {
                Text("Чтобы адреса открывались в gryonixMail, откройте Apple Mail, затем «Настройки» ▸ «Основные», и выберите gryonixMail в первой строке. Изменить это само приложение не может: так решает macOS.")
            }
        }
        .onAppear(perform: read)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in read() }
    }

    private func read() { chosen = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "mailto:a@b.c")!) }
}
#endif
