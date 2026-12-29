#if os(macOS)
import AVFoundation
import AppKit
import SwiftUI
import UserNotifications

/// "Urgent" reminders on the Mac, which has no AlarmKit: while the app runs, a small window comes over everything at the
/// due time and the sound goes on until it is stopped or put off. When the app does not run, the ordinary notification comes.
@MainActor
enum UrgentAlarms {
    struct Ring: Identifiable, Equatable {
        let id: String, title: String, list: String, symbol: String, rgb: [Double], at: Date
    }

    static let snooze: TimeInterval = 9 * 60
    /// Woken later than that, the Mac does not ring for it any more.
    private static let late: TimeInterval = 3600
    private static var waiting: Task<Void, Never>?
    private static var planned: [Ring] = []
    /// Rung already, by reminder and time.
    private static var rung: Set<String> = []
    private static var later: [Ring] = []
    private(set) static var ringing: [Ring] = []

    static func reschedule(_ items: [Reminder]) {
        let extras = ReminderExtras.shared, store = RemindersStore.shared
        guard store.loaded else { return }
        let urgent = items.filter { !$0.completed && $0.hasTime && extras.isUrgent($0.id) }
        planned = urgent.compactMap { r in
            guard let due = r.due else { return nil }
            let list = store.list(r.listKey)
            return Ring(id: r.id, title: r.title.isEmpty ? String(localized: "Напоминание") : r.title, list: list?.title ?? "",
                        symbol: extras.icon(r.listKey), rgb: list?.rgb ?? [0.89, 0.36, 0.55], at: due)
        }
        // Ticked off, deleted or moved: it stops.
        later.removeAll { l in !urgent.contains { $0.id == l.id } }
        ringing.removeAll { a in !planned.contains { $0.id == a.id && $0.at == a.at } && !urgent.contains { $0.id == a.id && ($0.due ?? .now) <= .now } }
        show()
        wait()
    }

    private static func key(_ r: Ring) -> String { "\(r.id)@\(r.at.timeIntervalSince1970)" }

    private static func wait() {
        waiting?.cancel()
        let next = (planned + later).filter { !rung.contains(key($0)) && $0.at > .now.addingTimeInterval(-late) }.min { $0.at < $1.at }
        guard let next else { return }
        // Of those that were due before the app was opened the notification has told.
        if next.at < Self.started { rung.insert(key(next)); return wait() }
        waiting = Task {
            // This clock goes on while the Mac sleeps.
            try? await Task.sleep(for: .seconds(max(0, next.at.timeIntervalSinceNow)), clock: .continuous)
            guard !Task.isCancelled else { return }
            rung.insert(key(next))
            later.removeAll { $0 == next }
            ringing.append(next)
            show()
            wait()
        }
    }
    private static let started = Date.now

    static func stop(_ r: Ring) { ringing.removeAll { $0 == r }; quiet(r); show() }
    static func again(_ r: Ring) {
        later.append(Ring(id: r.id, title: r.title, list: r.list, symbol: r.symbol, rgb: r.rgb, at: .now.addingTimeInterval(snooze)))
        stop(r)
        wait()
    }

    /// The notification of the same moment is not needed any more.
    private static func quiet(_ r: Ring) {
        let center = UNUserNotificationCenter.current(), id = r.id
        center.getDeliveredNotifications { shown in
            center.removeDeliveredNotifications(withIdentifiers: shown.filter { $0.request.content.userInfo["reminderID"] as? String == id }.map(\.request.identifier))
        }
    }

    // MARK: The window and the sound

    private static var panel: NSPanel?
    private static var player: AVAudioPlayer?
    private static var silence: Task<Void, Never>?

    private static func show() {
        guard !ringing.isEmpty else {
            panel?.close()
            (panel, player) = (nil, nil)
            silence?.cancel()
            return
        }
        let view = NSHostingView(rootView: UrgentAlarmWindow(rings: ringing))
        // The empty title bar takes no room over the words.
        view.safeAreaRegions = []
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.isReleasedWhenClosed = false
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isMovableByWindowBackground = true
            return p
        }()
        p.contentView = view
        p.setContentSize(view.fittingSize)
        if panel == nil, let room = NSScreen.main?.visibleFrame {
            p.setFrameTopLeftPoint(NSPoint(x: room.maxX - p.frame.width - 16, y: room.maxY - 16))
        }
        panel = p
        p.orderFrontRegardless()
        guard player == nil, let sound = Bundle.main.url(forResource: "gm-bell", withExtension: "caf") else { return }
        player = try? AVAudioPlayer(contentsOf: sound)
        player?.numberOfLoops = -1
        player?.play()
        // Nobody is there: the window stays, the noise does not.
        silence?.cancel()
        silence = Task {
            try? await Task.sleep(for: .seconds(600))
            if !Task.isCancelled { player?.stop() }
        }
    }
}

private struct UrgentAlarmWindow: View {
    let rings: [UrgentAlarms.Ring]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(rings) { r in
                HStack(spacing: 12) {
                    Image(systemName: "alarm.fill").font(.title2).foregroundStyle(Color(red: r.rgb[0], green: r.rgb[1], blue: r.rgb[2]))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title).font(.headline).lineLimit(3)
                        Text(r.list.isEmpty ? r.at.formatted(date: .omitted, time: .shortened) : "\(r.at.formatted(date: .omitted, time: .shortened)) · \(r.list)")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    Button("Отложить") { UrgentAlarms.again(r) }
                    Button("Остановить") { UrgentAlarms.stop(r) }.buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(18)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
