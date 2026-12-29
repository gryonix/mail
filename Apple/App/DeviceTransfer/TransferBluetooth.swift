import CoreBluetooth
import Foundation

/// Characteristic numbers both platforms use
enum QuickTransferBluetooth {
    static let inbox = CBUUID(string: "7F3A0001-9C4B-4E8B-A1D2-3B6C8E5F0A11")
    static let outbox = CBUUID(string: "7F3A0002-9C4B-4E8B-A1D2-3B6C8E5F0A11")
}

final class QuickTransferBluetoothSender: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {
    private let service: CBUUID
    private let onLink: @Sendable (any QuickTransferLink) -> Void
    private let queue = DispatchQueue(label: "quicktransfer.peripheral")
    private var manager: CBPeripheralManager?
    private var outbox: CBMutableCharacteristic?
    private var links: [UUID: QuickTransferPeripheralLink] = [:]
    private var accepting = true

    init(service: UUID, onLink: @escaping @Sendable (any QuickTransferLink) -> Void) {
        self.service = CBUUID(nsuuid: service)
        self.onLink = onLink
    }

    func start() {
        queue.async { [self] in
            manager = CBPeripheralManager(delegate: self, queue: queue)
        }
    }

    /// Takes no one new; the chosen receiver stays connected
    func stopAdvertising() {
        queue.async { [self] in
            accepting = false
            manager?.stopAdvertising()
        }
    }

    func stop() {
        queue.async { [self] in
            links.values.forEach { $0.finish() }
            links.removeAll()
            manager?.stopAdvertising()
            manager?.removeAllServices()
            manager?.delegate = nil
            manager = nil
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral.state == .poweredOn else { return }
        let inbox = CBMutableCharacteristic(type: QuickTransferBluetooth.inbox, properties: [.write],
                                            value: nil, permissions: [.writeable])
        let outbox = CBMutableCharacteristic(type: QuickTransferBluetooth.outbox, properties: [.notify],
                                             value: nil, permissions: [.readable])
        let session = CBMutableService(type: service, primary: true)
        session.characteristics = [inbox, outbox]
        self.outbox = outbox
        peripheral.add(session)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [self.service]])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard accepting, let outbox, characteristic.uuid == QuickTransferBluetooth.outbox,
              links[central.identifier] == nil else { return }
        let link = QuickTransferPeripheralLink(manager: peripheral, central: central,
                                               outbox: outbox, queue: queue)
        links[central.identifier] = link
        onLink(link)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        links.removeValue(forKey: central.identifier)?.finish()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests where request.characteristic.uuid == QuickTransferBluetooth.inbox {
            if let value = request.value { links[request.central.identifier]?.deliver(value) }
        }
        if let first = requests.first { peripheral.respond(to: first, withResult: .success) }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        links.values.forEach { $0.resumeSending() }
    }
}

/// One subscribed central, seen as a link
final class QuickTransferPeripheralLink: QuickTransferLink, @unchecked Sendable {
    private let manager: CBPeripheralManager
    private let central: CBCentral
    private let outbox: CBMutableCharacteristic
    private let queue: DispatchQueue
    private let inbound = QuickTransferInbound()
    private var waiting: CheckedContinuation<Void, Never>?
    /// About ten seconds of a receiver that takes nothing
    private static let maximumWaits = 50

    init(manager: CBPeripheralManager, central: CBCentral, outbox: CBMutableCharacteristic, queue: DispatchQueue) {
        self.manager = manager
        self.central = central
        self.outbox = outbox
        self.queue = queue
    }

    func deliver(_ bytes: Data) { inbound.append(bytes) }

    func finish() { inbound.finish() }

    func resumeSending() {
        let resume = waiting
        waiting = nil
        resume?.resume()
    }

    func send(_ payload: Data) async throws {
        let size = max(20, central.maximumUpdateValueLength)
        for chunk in QuickTransferInbound.chunks(of: QuickTransferFrames.frame(payload), size: size) {
            var tries = 0
            while !(await update(chunk)) {
                tries += 1
                if tries > Self.maximumWaits { throw QuickTransferError.closed }
                await waitUntilReady()
            }
        }
    }

    /// Resumes on the ready callback, or retries shortly anyway
    private func waitUntilReady() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.waiting = continuation
                self.queue.asyncAfter(deadline: .now() + 0.2) { self.resumeSending() }
            }
        }
    }

    private func update(_ chunk: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.manager.updateValue(chunk, for: self.outbox,
                                                                       onSubscribedCentrals: [self.central]))
            }
        }
    }

    func receive() async throws -> Data { try await inbound.next() }

    func close() { inbound.finish() }
}


/// Reassembles payloads from Bluetooth chunks
final class QuickTransferInbound: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = QuickTransferFrames()
    private let stream = AsyncThrowingStream<Data, Error>.makeStream()
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator

    init() { iterator = stream.stream.makeAsyncIterator() }

    func append(_ bytes: Data) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try frames.append(bytes).forEach { stream.continuation.yield($0) }
        } catch {
            stream.continuation.finish(throwing: error)
        }
    }

    func finish() { stream.continuation.finish() }

    func next() async throws -> Data {
        guard let payload = try await iterator.next() else { throw QuickTransferError.closed }
        return payload
    }

    static func chunks(of data: Data, size: Int) -> [Data] {
        stride(from: 0, to: data.count, by: size).map { start in
            Data(data[data.startIndex + start ..< data.startIndex + min(start + size, data.count)])
        }
    }
}

/// Finds the sender's session over Bluetooth and connects to it
final class QuickTransferBluetoothReceiver: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate,
    QuickTransferLink, @unchecked Sendable {
    private let service: CBUUID
    private let queue = DispatchQueue(label: "quicktransfer.central")
    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var inbox: CBCharacteristic?
    private var connected: CheckedContinuation<Void, Error>?
    private var written: CheckedContinuation<Void, Error>?
    private let inbound = QuickTransferInbound()

    init(service: UUID) {
        self.service = CBUUID(nsuuid: service)
    }

    /// Scans, connects and subscribes; returns once ready
    static func connect(service: UUID) async throws -> any QuickTransferLink {
        let receiver = QuickTransferBluetoothReceiver(service: service)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                receiver.queue.async {
                    receiver.connected = continuation
                    receiver.manager = CBCentralManager(delegate: receiver, queue: receiver.queue)
                }
            }
        } onCancel: {
            receiver.close()
        }
        return receiver
    }

    private func finishConnecting(_ error: Error?) {
        let pending = connected
        connected = nil
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }

    // MARK: - Central

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: central.scanForPeripherals(withServices: [service])
        case .unauthorized, .unsupported, .poweredOff: finishConnecting(QuickTransferError.closed)
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finishConnecting(QuickTransferError.closed)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        finishConnecting(QuickTransferError.closed)
        failWrite()
        inbound.finish()
    }

    // MARK: - Peripheral

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let found = peripheral.services?.first(where: { $0.uuid == service }) else {
            return finishConnecting(QuickTransferError.closed)
        }
        peripheral.discoverCharacteristics([QuickTransferBluetooth.inbox, QuickTransferBluetooth.outbox], for: found)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let characteristics = service.characteristics ?? []
        inbox = characteristics.first { $0.uuid == QuickTransferBluetooth.inbox }
        guard inbox != nil, let outbox = characteristics.first(where: { $0.uuid == QuickTransferBluetooth.outbox })
        else { return finishConnecting(QuickTransferError.closed) }
        peripheral.setNotifyValue(true, for: outbox)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        finishConnecting(error == nil && characteristic.isNotifying ? nil : QuickTransferError.closed)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == QuickTransferBluetooth.outbox, let value = characteristic.value else { return }
        inbound.append(value)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let pending = written
        written = nil
        if error != nil { pending?.resume(throwing: QuickTransferError.closed) } else { pending?.resume() }
    }

    private func failWrite() {
        let pending = written
        written = nil
        pending?.resume(throwing: QuickTransferError.closed)
    }

    // MARK: - Link

    func send(_ payload: Data) async throws {
        guard let peripheral, inbox != nil else { throw QuickTransferError.closed }
        let size = max(20, min(512, peripheral.maximumWriteValueLength(for: .withoutResponse)))
        for chunk in QuickTransferInbound.chunks(of: QuickTransferFrames.frame(payload), size: size) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { self.write(chunk, answering: continuation) }
            }
        }
    }

    /// Runs on the central's queue
    private func write(_ chunk: Data, answering continuation: CheckedContinuation<Void, Error>) {
        guard let peripheral, let inbox else {
            continuation.resume(throwing: QuickTransferError.closed)
            return
        }
        written = continuation
        peripheral.writeValue(chunk, for: inbox, type: .withResponse)
    }

    func receive() async throws -> Data { try await inbound.next() }

    func close() {
        queue.async { [self] in
            manager?.stopScan()
            if let peripheral { manager?.cancelPeripheralConnection(peripheral) }
            finishConnecting(CancellationError())
            failWrite()
            inbound.finish()
        }
    }
}
