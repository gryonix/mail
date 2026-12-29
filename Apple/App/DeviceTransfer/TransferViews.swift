import SwiftUI

/// The sending side: QR code, the question, the dots
struct QuickTransferSendView: View {
    @StateObject var model: QuickTransferSendModel
    @Environment(\.dismiss) private var dismiss
    @State private var scatteredAt: Date?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    ways
                    stage
                    caption
                }
                .padding(24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Отправить по QR-коду")
            .inlineTitle()
            .toolbar { closeButton }
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 720)
            #endif
        }
        .task { await model.start() }
        .onDisappear { model.stop() }
        .onChange(of: model.phase) { _, phase in
            if case .asking = phase { scatteredAt = Date() }
            if case .showing = phase { scatteredAt = nil }
        }
    }

    /// Who shows the code and who reads it, while that is still open.
    @ViewBuilder
    private var ways: some View {
        if model.phase == .showing || model.phase == .scanning { QuickTransferWayPicker(way: model.way) { model.choose($0) } }
    }

    @ViewBuilder
    private var stage: some View {
        switch model.phase {
        case .starting:
            ProgressView().frame(height: 300)
        case .scanning:
            QuickTransferScannerView { model.scanned($0) }
        case .connecting:
            QuickTransferDotsView(from: QuickTransferDevice.current, to: "qrcode").padding(.vertical, 60)
        case .showing, .asking:
            QuickTransferQRView(modules: model.modules, scatteredAt: scatteredAt)
                .frame(maxWidth: 380)
                .overlay { if case .asking(_, let code) = model.phase { QuickTransferCodeBadge(code: code) } }
        case .sending:
            QuickTransferDotsView(from: QuickTransferDevice.current, to: "iphone").padding(.vertical, 60)
        case .sent:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 72)).foregroundStyle(.green)
                .symbolEffect(.bounce, value: model.phase)
                .sensoryFeedback(.success, trigger: model.phase)
                .padding(.vertical, 40)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56)).foregroundStyle(.orange).padding(.vertical, 40)
        }
    }

    @ViewBuilder
    private var caption: some View {
        switch model.phase {
        case .starting:
            Text("Подготовка…").foregroundStyle(.secondary)
        case .showing:
            QuickTransferHint(title: "Отсканируйте этот код в gryonixMail на другом устройстве", place: "Получить по QR-коду", way: "Сканировать")
        case .scanning:
            QuickTransferHint(title: "Наведите камеру на код на другом устройстве", place: "Получить по QR-коду")
        case .connecting:
            Text("Подключение…").foregroundStyle(.secondary)
        case .asking(let device, _):
            askingCaption(device)
        case .sending(let device):
            Text("Отправка на «\(device)»…").foregroundStyle(.secondary)
        case .sent(let device):
            sentCaption(device)
        case .failed(let message):
            failedCaption(message)
        }
    }

    private func askingCaption(_ device: String) -> some View {
        VStack(spacing: 14) {
            Text("«\(device)» хочет получить вашу почту, календари и настройки").multilineTextAlignment(.center).font(.headline)
            Text("Разрешайте, только если на другом устройстве тот же код.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Отклонить", role: .cancel) { model.decline() }.buttonStyle(.glass)
                Button("Разрешить") { model.allow() }.buttonStyle(.glassProminent)
                    .accessibilityIdentifier("quicktransfer.allow")
            }
            .controlSize(.large)
        }
    }

    private func sentCaption(_ device: String) -> some View {
        VStack(spacing: 14) {
            Text("Отправлено на «\(device)»").font(.headline)
            Button("Готово") { dismiss() }.buttonStyle(.glassProminent).controlSize(.large)
        }
    }

    private func failedCaption(_ message: String) -> some View {
        VStack(spacing: 14) {
            Text(verbatim: message).multilineTextAlignment(.center)
            Button("Попробовать ещё раз") { Task { await model.start() } }.buttonStyle(.glassProminent)
        }
    }

    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(isFinished ? "Готово" : "Отмена") { dismiss() }
        }
    }

    private var isFinished: Bool {
        if case .sent = model.phase { return true }
        return false
    }
}

/// The receiving side: camera, the code, the arrival
struct QuickTransferReceiveView: View {
    @StateObject var model: QuickTransferReceiveModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    ways
                    stage
                    caption
                }
                .padding(24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Получить по QR-коду")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isFinished ? "Готово" : "Отмена") { dismiss() }
                }
            }
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 720)
            #endif
        }
        .task { await model.start() }
        .onDisappear { model.stop() }
    }

    private var isFinished: Bool {
        if case .received = model.phase { return true }
        return false
    }

    /// Who shows the code and who reads it, while that is still open.
    @ViewBuilder
    private var ways: some View {
        if model.phase == .showing || model.phase == .scanning { QuickTransferWayPicker(way: model.way) { model.choose($0) } }
    }

    @ViewBuilder
    private var stage: some View {
        switch model.phase {
        case .starting:
            ProgressView().frame(height: 300)
        case .showing:
            QuickTransferQRView(modules: model.modules, scatteredAt: nil).frame(maxWidth: 380)
        case .scanning:
            QuickTransferScannerView { model.scanned($0) }
        case .connecting, .receiving:
            QuickTransferDotsView(from: "qrcode", to: QuickTransferDevice.current).padding(.vertical, 60)
        case .confirming(let code):
            QuickTransferCodeBadge(code: code).padding(.vertical, 40)
        case .received(let lines):
            QuickTransferArrivalView(lines: lines)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56)).foregroundStyle(.orange).padding(.vertical, 40)
        }
    }

    @ViewBuilder
    private var caption: some View {
        switch model.phase {
        case .starting:
            Text("Подготовка…").foregroundStyle(.secondary)
        case .showing:
            QuickTransferHint(title: "Отсканируйте этот код в gryonixMail на другом устройстве", place: "Отправить по QR-коду", way: "Сканировать")
        case .scanning:
            QuickTransferHint(title: "Наведите камеру на код на другом устройстве", place: "Отправить по QR-коду", way: "Показать код")
        case .connecting:
            Text("Подключение…").foregroundStyle(.secondary)
        case .confirming:
            QuickTransferHint(title: "Проверьте, что на другом устройстве тот же код",
                              detail: "Затем разрешите перенос там.")
        case .receiving:
            Text("Получение…").foregroundStyle(.secondary)
        case .received:
            Button("Готово") { dismiss() }.buttonStyle(.glassProminent).controlSize(.large)
        case .failed(let message):
            VStack(spacing: 14) {
                Text(verbatim: message).multilineTextAlignment(.center)
                Button("Попробовать ещё раз") { model.retry() }.buttonStyle(.glassProminent)
            }
        }
    }
}

/// Showing the code here, or reading the other device's.
struct QuickTransferWayPicker: View {
    let way: QuickTransferWay
    let choose: (QuickTransferWay) -> Void

    var body: some View {
        Picker("QR-код переноса", selection: Binding { way } set: { choose($0) }) {
            Text("Показать код").tag(QuickTransferWay.show)
            Text("Сканировать").tag(QuickTransferWay.scan)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 380)
    }
}

/// Title and a quieter line under it
struct QuickTransferHint: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?
    /// The button to press on the other device, and what to choose there: the way to it is told in the words
    /// its screens carry.
    var place: LocalizedStringResource?
    var way: LocalizedStringResource?

    private func steps(_ start: [LocalizedStringResource]) -> String {
        (start + [place, way].compactMap { $0 }).map { String(localized: $0) }.joined(separator: " › ")
    }

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.headline)
            if let detail { Text(detail).foregroundStyle(.secondary) }
            if place != nil {
                Text(verbatim: steps(["Настройки", "Синхронизация"])).foregroundStyle(.secondary)
                Text("Работает в одной сети Wi-Fi или по Bluetooth, когда устройства рядом.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
    }
}

/// The four-digit check code, large
struct QuickTransferCodeBadge: View {
    let code: String

    var body: some View {
        Text(verbatim: code)
            .font(.system(size: 56, weight: .semibold, design: .rounded).monospacedDigit())
            .kerning(10)
            .padding(.horizontal, 28)
            .padding(.vertical, 14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .transition(.scale.combined(with: .opacity))
            .accessibilityIdentifier("quicktransfer.code")
    }
}

private extension View {
    @ViewBuilder func inlineTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}

/// Opens one way of a transfer: a button with its own sheet, for the places that need only that.
struct DeviceReceiveButton: View {
    @State private var receiving = false

    var body: some View {
        Button("Получить по QR-коду") { receiving = true }
            .sheet(isPresented: $receiving) { QuickTransferReceiveView(model: QuickTransferReceiveModel()) }
    }
}

/// The two ways of a transfer, for the page of the synchronisation.
struct DeviceTransferSection: View {
    @State private var sending = false
    @State private var receiving = false

    var body: some View {
        Section {
            // Each sheet hangs on its own row: on the section it belongs to every row at once, and the
            // page of the mailboxes closed together with it.
            Button { sending = true } label: { Label("Отправить по QR-коду", systemImage: "qrcode") }
                .sheet(isPresented: $sending) { QuickTransferSendView(model: QuickTransferSendModel()) }
            Button { receiving = true } label: { Label("Получить по QR-коду", systemImage: "qrcode.viewfinder") }
                .sheet(isPresented: $receiving) { QuickTransferReceiveView(model: QuickTransferReceiveModel()) }
        } header: {
            InfoHeader(String(localized: "Перенос на другое устройство"), note: String(localized: "Один раз и без iCloud: ящики с паролями, всё из «На моих устройствах» и все настройки. Данные идут напрямую с устройства на устройство в зашифрованном виде."))
        }
    }
}
