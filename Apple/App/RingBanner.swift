#if os(iOS)
import AudioToolbox
import SwiftUI

/// A ring while the app is on screen. iOS does not show an app's own island over that app, and an ordinary
/// notification is not wanted for reminders and events: the app draws the island itself.
@MainActor @Observable
final class RingBanner {
    static let shared = RingBanner()
    private(set) var ring: CalendarEventAttributes?
    @ObservationIgnored private var leaving: Task<Void, Never>?

    func show(_ a: CalendarEventAttributes) {
        ring = a
        DebugLog.write("ring banner: shown")
        AudioServicesPlayAlertSound(1007)
        leaving?.cancel()
        leaving = Task {
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { ring = nil }
        }
    }

    func close() {
        leaving?.cancel()
        ring = nil
    }
}

struct RingBannerView: View {
    @Environment(\.openURL) private var openURL
    private var model: RingBanner { .shared }

    var body: some View {
        VStack {
            if let a = model.ring {
                Button {
                    model.close()
                    if let url = Self.url(a.eventID) { openURL(url) }
                } label: { card(a) }
                .buttonStyle(.plain)
                .gesture(DragGesture(minimumDistance: 8).onEnded { if $0.translation.height < 0 { model.close() } })
                .transition(.scale(scale: 0.3, anchor: .top).combined(with: .opacity).combined(with: .move(edge: .top)))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .animation(.spring(duration: 0.45, bounce: 0.25), value: model.ring?.eventID)
    }

    private func card(_ a: CalendarEventAttributes) -> some View {
        let reminder = a.eventID.hasPrefix(ReminderIsland.prefix)
        let tint = Color(red: Double(a.rgb >> 16 & 255) / 255, green: Double(a.rgb >> 8 & 255) / 255, blue: Double(a.rgb & 255) / 255)
        let start = reminder ? nil : AlertIsland.parse(a.eventID)?.start ?? a.start
        return HStack(spacing: 14) {
            Image(systemName: reminder ? "checklist" : "calendar").font(.title2).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: a.title).font(.headline).foregroundStyle(.white).lineLimit(2)
                let line = [start?.formatted(date: .omitted, time: .shortened) ?? "", a.place].filter { !$0.isEmpty }.joined(separator: " · ")
                if !line.isEmpty { Text(verbatim: line).font(.subheadline).foregroundStyle(.white.opacity(0.6)).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .background(.black, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private static func url(_ id: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "gryonixmail"
        parts.host = id.hasPrefix(ReminderIsland.prefix) ? "reminder" : "event"
        parts.queryItems = [URLQueryItem(name: "id", value: id)]
        return parts.url
    }
}
#endif
