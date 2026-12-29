import Foundation
import LocalAuthentication

/// Shows the code or reads the receiver's, asks, sends everything
@MainActor
final class QuickTransferSendModel: ObservableObject {
    enum Phase: Equatable {
        case starting
        case showing
        case scanning
        case connecting
        case asking(device: String, code: String)
        case sending(device: String)
        case sent(device: String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var ticket: QuickTransferTicket?
    @Published private(set) var modules: [[Bool]] = []
    @Published private(set) var way = QuickTransferWay.sending

    private var doors: QuickTransferDoors?
    private var peer: QuickTransferChannel?
    private var task: Task<Void, Never>?
    private var confirmed = false
    private var stopped = false

    /// Puts a fresh code on screen, or opens the camera
    func start() async {
        task?.cancel()
        doors?.close()
        doors = nil
        peer = nil
        ticket = nil
        phase = .starting
        // Passwords go along: only the owner of the device may send.
        let owner = await isOwner()
        // Closed while the question was up: no door opens behind a page that is gone.
        guard !stopped else { return }
        guard owner else {
            phase = .failed(String(localized: "Без подтверждения перенос не начнётся: вместе с почтой передаются пароли."))
            return
        }
        guard way == .show else {
            phase = .scanning
            return
        }
        let doors = QuickTransferDoors()
        self.doors = doors
        guard let fresh = await doors.open(receives: false, onLink: { [weak self] in self?.offer($0) }), self.doors === doors else { return }
        ticket = fresh
        modules = QuickTransferModules.grid(for: fresh.text)
        phase = .showing
    }

    func choose(_ new: QuickTransferWay) {
        guard new != way, phase == .showing || phase == .scanning else { return }
        way = new
        Task { await start() }
    }

    /// A scanned text; true when it is the code of a device that wants to receive
    @discardableResult
    func scanned(_ text: String) -> Bool {
        guard phase == .scanning, let read = QuickTransferTicket(text: text), read.receives else { return false }
        ticket = read
        phase = .connecting
        task = Task {
            do {
                let link = try await QuickTransferReach.link(for: read)
                guard !stopped, !Task.isCancelled else { return link.close() }
                let channel = QuickTransferChannel(link: link, key: read.key, role: .sender)
                peer = channel
                let hello = try await QuickTransferFlow.greet(channel)
                phase = .asking(device: hello.device, code: hello.code)
            } catch is CancellationError {
                return
            } catch {
                guard !stopped, !Task.isCancelled else { return }
                phase = .failed(QuickTransferReceiveModel.message(for: error))
            }
        }
        return true
    }

    private func offer(_ link: any QuickTransferLink) {
        guard peer == nil, let ticket else { return link.close() }
        let channel = QuickTransferChannel(link: link, key: ticket.key, role: .sender)
        Task {
            guard let hello = try? await QuickTransferFlow.greet(channel), peer == nil else {
                return channel.close()
            }
            peer = channel
            doors?.stopAccepting()
            phase = .asking(device: hello.device, code: hello.code)
        }
    }

    func allow() {
        guard let peer, case .asking(let device, _) = phase else { return }
        phase = .sending(device: device)
        Task {
            do {
                try await QuickTransferFlow.accept(peer)
                try await QuickTransferFlow.deliver(peer, bundle: DeviceTransfer.pack())
                phase = .sent(device: device)
            } catch {
                phase = .failed(String(localized: "Перенос прервался. Попробуйте ещё раз."))
            }
            peer.close()
        }
    }

    /// Face ID, Touch ID or the passcode, once per opening; a device without a passcode has nothing to ask.
    private static func ask() async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Вместе с почтой передаются пароли."))) ?? false
    }

    #if DEBUG
    func skipOwner() { confirmed = true }
    #endif

    private func isOwner() async -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-debugTransferNoAsk") { return true }
        #endif
        if !confirmed { confirmed = await Self.ask() }
        return confirmed
    }

    /// Refuses this device and starts anew
    func decline() {
        if let peer { Task { await QuickTransferFlow.decline(peer) } }
        // The answer still has to leave over the open door.
        let open = doors
        doors = nil
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            open?.close()
        }
        Task { await start() }
    }

    func stop() {
        stopped = true
        task?.cancel()
        doors?.close()
        doors = nil
        peer?.close()
        peer = nil
    }
}
