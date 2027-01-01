#if DEBUG
import AppIntents
import Foundation

/// Developer check: `-gmIntentTest` on the launch line runs some of the Siri
/// actions against the stored mail and writes what they answered into the app's
/// tmp folder (gm-intent-test.txt). Siri itself cannot be driven from here.
enum IntentSelfTest {
    @MainActor
    static func runIfAsked() {
        if #available(iOS 27.0, macOS 27.0, *), UITest.server != nil, let file = ProcessInfo.processInfo.environment["GM_UITEST_SIRI"] {
            Task { try? await Task.sleep(for: .seconds(3)); await SiriSelfTest.run(into: file) }
        }
        guard ProcessInfo.processInfo.arguments.contains("-gmIntentTest") else { return }
        Task { @MainActor in
            var out: [String] = []
            func say(_ line: String) { out.append(line) }
            func finish() {
                try? out.joined(separator: "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("gm-intent-test.txt"), atomically: true, encoding: .utf8)
            }
            do {
                let unread = try await UnreadCountIntent().perform()
                say("unread: \(String(describing: unread.value))")
                let latest = try await LatestMailIntent().perform()
                let message = latest.value
                say("latest: \(message?.subject ?? "-") / \(IntentSupport.name(of: message?.sender)) / read=\(message?.isRead ?? false) / account=\(message?.account.name ?? "-") / folder=\(message?.mailbox.name ?? "-")")
                let search = SearchMailIntent()
                search.text = "отчёт"
                let found = try await search.perform()
                say("search: \(found.value?.count ?? -1) found, first=\(found.value?.first?.subject ?? "-")")
                let suggested = try await MailMessageQuery().suggestedEntities()
                say("suggested: \(suggested.map { $0.subject ?? "" })")
                say("folders: \(MailFolderEntity.all().map { "\($0.name)(\($0.unread)/\($0.total))" })")
                if let message {
                    let update = UpdateMailIntent()
                    update.target = [message]
                    update.isRead = true
                    update.isFlagged = true
                    do {
                        _ = try await update.perform()
                        let after = MailMessageEntity(id: message.id)
                        say("after update: read=\(after.isRead) flagged=\(after.isFlagged)")
                    } catch {
                        say("update refused, said aloud: \(MailStore.text(for: error))")
                    }
                }
                let day = try await DaySummaryIntent().perform()
                say("day: \(String(describing: day.value))")
                let people = IntentSupport.people(from: "\"Doe, Anna\" <anna@x.org>, bob@y.org")
                say("people: \(people.map { IntentSupport.name(of: $0) + "=" + (IntentSupport.address(of: $0) ?? "?") })")
            } catch {
                say("ERROR: \(error)")
            }
            finish()
        }
    }
}
#endif
