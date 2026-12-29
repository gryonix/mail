import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Shows the code or reads the sender's, takes everything in
@MainActor
final class QuickTransferReceiveModel: ObservableObject {
    enum Phase: Equatable {
        case starting
        case showing
        case scanning
        case connecting
        case confirming(code: String)
        case receiving
        case received(lines: [CarriedLine])
        case failed(String)
    }

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var ticket: QuickTransferTicket?
    @Published private(set) var modules: [[Bool]] = []
    @Published private(set) var way = QuickTransferWay.receiving

    private var doors: QuickTransferDoors?
    private var task: Task<Void, Never>?
    /// Who has knocked and not answered yet. The same sender may come over the network and Bluetooth at once.
    private var guests: [QuickTransferChannel] = []
    private var answered = false
    private var nonce = Data()
    private var stopped = false

    /// Puts a fresh code on screen, or opens the camera
    func start() async {
        task?.cancel()
        leaveAll()
        ticket = nil
        answered = false
        guard !stopped else { return }
        guard way == .show else {
            phase = .scanning
            return
        }
        phase = .starting
        // One for everybody who comes to this code: it gives the four digits both screens show.
        nonce = TransferSeal.randomBytes(16)
        let doors = QuickTransferDoors()
        self.doors = doors
        guard let fresh = await doors.open(receives: true, onLink: { [weak self] in self?.offer($0) }), self.doors === doors else { return }
        ticket = fresh
        modules = QuickTransferModules.grid(for: fresh.text)
        phase = .showing
    }

    func choose(_ new: QuickTransferWay) {
        guard new != way, phase == .showing || phase == .scanning else { return }
        way = new
        Task { await start() }
    }

    /// A scanned text; true when it is the code of a device that sends
    @discardableResult
    func scanned(_ text: String) -> Bool {
        guard phase == .scanning, let ticket = QuickTransferTicket(text: text), !ticket.receives else { return false }
        phase = .connecting
        task = Task { await run(ticket) }
        return true
    }

    func retry() {
        Task { await start() }
    }

    func stop() {
        stopped = true
        task?.cancel()
        if answered { doors?.stopAccepting() } else { leaveAll() }
    }

    private func leaveAll() {
        guests.forEach { $0.close() }
        guests = []
        doors?.close()
        doors = nil
    }

    /// The code was read: says hello and waits until the sender allows it.
    private func offer(_ link: any QuickTransferLink) {
        guard !answered, !stopped, let ticket else { return link.close() }
        let channel = QuickTransferChannel(link: link, key: ticket.key, role: .receiver)
        guests.append(channel)
        Task {
            do {
                phase = .confirming(code: try await QuickTransferFlow.knock(channel, device: Self.deviceName, nonce: nonce))
                try await QuickTransferFlow.awaitAnswer(channel)
            } catch {
                channel.close()
                guard !answered, self.ticket == ticket else { return }
                guests.removeAll { $0 === channel }
                if error as? QuickTransferError == .declined {
                    leaveAll()
                    phase = .failed(Self.message(for: error))
                } else if guests.isEmpty, case .confirming = phase {
                    // They left before allowing anything: the code is there for the next try.
                    phase = .showing
                }
                return
            }
            guard !answered, self.ticket == ticket else { return channel.close() }
            answered = true
            doors?.stopAccepting()
            await takeIn(channel)
        }
    }

    private func takeIn(_ channel: QuickTransferChannel) async {
        defer { Self.closeSoon(channel, doors) }
        do {
            phase = .receiving
            let bundle = try await QuickTransferFlow.collect(channel)
            // Once it is here it is put in whole, also when the page is closed meanwhile.
            let lines = try await Task { try await DeviceTransfer.unpack(bundle) }.value
            phase = .received(lines: lines)
        } catch is CancellationError {
            return
        } catch {
            phase = .failed(Self.message(for: error))
        }
    }

    private func run(_ ticket: QuickTransferTicket) async {
        do {
            let link = try await QuickTransferReach.link(for: ticket)
            let channel = QuickTransferChannel(link: link, key: ticket.key, role: .receiver)
            do {
                phase = .confirming(code: try await QuickTransferFlow.knock(channel, device: Self.deviceName))
                try await QuickTransferFlow.awaitAnswer(channel)
            } catch {
                Self.closeSoon(channel, nil)
                throw error
            }
            await takeIn(channel)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(Self.message(for: error))
        }
    }

    /// Lets the last reply leave before the link goes
    private static func closeSoon(_ channel: QuickTransferChannel, _ doors: QuickTransferDoors?) {
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            channel.close()
            doors?.close()
        }
    }

    static func message(for error: Error) -> String {
        switch error as? QuickTransferError {
        case .declined:
            return String(localized: "Другое устройство отклонило перенос.")
        case .notOurs:
            return String(localized: "Этот код от другого переноса. Отсканируйте тот, что сейчас на экране.")
        case .timedOut, .closed:
            return String(localized: "Не удалось связаться с другим устройством. Держите устройства рядом с включённым Bluetooth или подключите их к одной сети Wi-Fi.")
        case .unexpected, .tooLarge:
            return String(localized: "Перенос прервался. Попробуйте ещё раз.")
        case nil:
            return MailStore.text(for: error)
        }
    }

    static var deviceName: String { DeviceSync.name }
}
