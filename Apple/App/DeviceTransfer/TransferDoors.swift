import Foundation

/// Who holds the code and who reads it. Either side may do either: a phone's camera reads the code on a Mac's
/// screen far better than the Mac's camera reads the phone's (2026-12-25: it did not read it at all).
enum QuickTransferWay: Hashable {
    case show, scan

    /// As when a new iPhone is set up: the new device shows the code, the old one reads it. A Mac always shows.
    static var sending: QuickTransferWay {
        #if os(macOS)
        .show
        #else
        .scan
        #endif
    }
    static let receiving = QuickTransferWay.show
}

/// The side that shows the code: a port on the network and a Bluetooth service, open while the code is up.
@MainActor
final class QuickTransferDoors {
    private var listener: QuickTransferTCPListener?
    private var bluetooth: QuickTransferBluetoothSender?
    private var closed = false

    /// Opens both and returns the code's content; nil when closed meanwhile.
    func open(receives: Bool, onLink: @escaping @MainActor (any QuickTransferLink) -> Void) async -> QuickTransferTicket? {
        let listener = try? QuickTransferTCPListener()
        self.listener = listener
        let port = (try? await listener?.start { link in Task { @MainActor in onLink(link) } }) ?? 0
        guard !closed else {
            stopAccepting()
            return nil
        }
        let ticket = QuickTransferTicket.fresh(port: port, addresses: port == 0 ? [] : QuickTransferAddresses.current(), receives: receives)
        // A test copy of the app must not make the Mac ask about Bluetooth.
        if Bundle.main.bundleIdentifier?.hasPrefix("com.example.") != true {
            let bluetooth = QuickTransferBluetoothSender(service: ticket.bluetoothService) { link in Task { @MainActor in onLink(link) } }
            bluetooth.start()
            self.bluetooth = bluetooth
        }
        return ticket
    }

    /// Takes no one new; the links that are there stay open.
    func stopAccepting() {
        listener?.stop()
        listener = nil
        bluetooth?.stopAdvertising()
    }

    func close() {
        closed = true
        stopAccepting()
        bluetooth?.stop()
        bluetooth = nil
    }
}

/// The side that read the code: the network first; Bluetooth joins a moment later.
enum QuickTransferReach {
    static func link(for ticket: QuickTransferTicket) async throws -> any QuickTransferLink {
        var attempts: [QuickTransferRace.Attempt] = []
        if !ticket.addresses.isEmpty, ticket.port != 0 {
            attempts.append {
                try await QuickTransferTCPLink.connectFirst(to: ticket.addresses, port: ticket.port, timeout: 35)
            }
        }
        attempts.append {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return try await QuickTransferBluetoothReceiver.connect(service: ticket.bluetoothService)
        }
        // Long enough to read and answer iOS's questions about the local network and Bluetooth, the first time.
        return try await QuickTransferRace.first(of: attempts, timeout: 40)
    }
}
