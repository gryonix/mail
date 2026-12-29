import SwiftUI

/// Connects two devices for good, with a QR code: one shows it, the other reads it. From then on
/// they are kept alike directly, with iCloud or without. Not to be taken for the transfer, which happens once.
struct PairSheet: View {
    @State private var link = InstantLink.shared
    @State private var way: QuickTransferWay = {
        #if os(macOS)
        .show
        #else
        .scan
        #endif
    }()
    @State private var modules: [[Bool]] = []
    @State private var searching = false
    @State private var late = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) { if let name = link.joined { done(name) } else { ways } }
                    .padding(24)
                    .frame(maxWidth: 480)
                    .frame(maxWidth: .infinity)
                    .animation(Motion.smooth, value: link.joined)
            }
            .navigationTitle("Подключить по QR-коду")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #else
            .frame(minWidth: 440, minHeight: 640)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть", systemImage: "xmark") { dismiss() }.accessibilityIdentifier("pair.close") } }
        }
        .task(id: way) { begin() }
        .task(id: searching) {
            guard searching, (try? await Task.sleep(for: .seconds(20))) != nil, link.joined == nil else { return }
            late = true
        }
        .onChange(of: link.joined) { _, name in if name != nil { Haptics.play(.success) } }
        .onDisappear { link.endPairing() }
    }

    @ViewBuilder private var ways: some View {
        if late {
            Image(systemName: "wifi.exclamationmark").font(.system(size: 56)).foregroundStyle(.orange).padding(.vertical, 40)
            Text("Устройства не нашли друг друга. Откройте приложение на обоих и подключите их к одной сети Wi-Fi.").multilineTextAlignment(.center)
            Button("Попробовать ещё раз") { begin() }.buttonStyle(.glassProminent).controlSize(.large)
        } else if searching {
            QuickTransferDotsView(from: QuickTransferDevice.current, to: "qrcode").padding(.vertical, 60)
            Text("Подключение…").foregroundStyle(.secondary)
        } else {
            QuickTransferWayPicker(way: way) { way = $0 }
            if way == .show { QuickTransferQRView(modules: modules, scatteredAt: nil).frame(maxWidth: 380) } else {
                QuickTransferScannerView { text in
                    guard link.scanned(text) else { return false }
                    withAnimation(Motion.smooth) { searching = true }
                    return true
                }
            }
            VStack(spacing: 8) {
                Text(way == .show ? "Отсканируйте этот код в gryonixMail на другом устройстве" : "Наведите камеру на код на другом устройстве").font(.headline)
                Text(verbatim: ["Настройки", "Синхронизация", "Подключить по QR-коду"].map { (s: LocalizedStringResource) in String(localized: s) }.joined(separator: " › ")).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
        }
    }

    @ViewBuilder private func done(_ name: String) -> some View {
        Image(systemName: "checkmark.circle.fill").font(.system(size: 72)).foregroundStyle(.green).padding(.vertical, 40)
        Text("Подключено: «\(name)»").font(.headline).multilineTextAlignment(.center)
        Button("Готово") { dismiss() }.buttonStyle(.glassProminent).controlSize(.large)
    }

    private func begin() {
        (searching, late) = (false, false)
        if way == .show { modules = QuickTransferModules.grid(for: link.offer()) } else { link.endPairing() }
    }
}
