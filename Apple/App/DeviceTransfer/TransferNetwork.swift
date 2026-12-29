import Foundation
import Network

/// A transfer link over one TCP connection
final class QuickTransferTCPLink: QuickTransferLink, @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "quicktransfer.tcp")

    init(connection: NWConnection) {
        self.connection = connection
    }

    /// Connects to the first address that answers
    static func connectFirst(to addresses: [String], port: UInt16,
                                    timeout: TimeInterval = 4) async throws -> QuickTransferTCPLink {
        try await withThrowingTaskGroup(of: QuickTransferTCPLink?.self) { group in
            for address in addresses {
                group.addTask { try? await connect(host: address, port: port, timeout: timeout) }
            }
            for try await link in group {
                if let link {
                    group.cancelAll()
                    return link
                }
            }
            throw QuickTransferError.closed
        }
    }

    static func connect(host: String, port: UInt16,
                               timeout: TimeInterval) async throws -> QuickTransferTCPLink {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw QuickTransferError.closed }
        let link = QuickTransferTCPLink(connection: NWConnection(host: NWEndpoint.Host(host),
                                                                 port: endpointPort, using: .tcp))
        try await withTaskCancellationHandler {
            try await link.start(timeout: timeout)
        } onCancel: {
            link.close()
        }
        return link
    }

    /// Starts the connection and waits until it is ready
    func start(timeout: TimeInterval) async throws {
        let once = QuickTransferOnce()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [connection, queue] state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed, .cancelled:
                    once.run { continuation.resume(throwing: QuickTransferError.closed) }
                case .waiting:
                    // iOS asks the first time whether the app may use the local network, and until the
                    // person answers the connection waits: tried again until the time is up.
                    queue.asyncAfter(deadline: .now() + 0.7) {
                        if case .waiting = connection.state { connection.restart() }
                    }
                default: break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) { [connection] in
                once.run {
                    connection.cancel()
                    continuation.resume(throwing: QuickTransferError.timedOut)
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ payload: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: QuickTransferFrames.frame(payload), completion: .contentProcessed { error in
                if error != nil {
                    continuation.resume(throwing: QuickTransferError.closed)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func receive() async throws -> Data {
        let length = QuickTransferFrames.length(try await read(4))
        guard length <= QuickTransferFrames.maximum else { throw QuickTransferError.tooLarge }
        return try await read(length)
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count, error == nil {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: QuickTransferError.closed)
                }
            }
        }
    }

    func close() { connection.cancel() }
}

/// Waits for receivers on a free TCP port
final class QuickTransferTCPListener: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "quicktransfer.listener")

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    /// Starts listening; returns the port chosen
    func start(onLink: @escaping @Sendable (QuickTransferTCPLink) -> Void) async throws -> UInt16 {
        listener.newConnectionHandler = { connection in
            let link = QuickTransferTCPLink(connection: connection)
            Task {
                guard (try? await link.start(timeout: 10)) != nil else { return }
                onLink(link)
            }
        }
        let once = QuickTransferOnce()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    once.run { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed, .cancelled:
                    once.run { continuation.resume(throwing: QuickTransferError.closed) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }
}

/// Runs a block at most once, from any thread
final class QuickTransferOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ block: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { block() }
    }
}

/// The first link to connect wins; the rest close
enum QuickTransferRace {
    typealias Attempt = @Sendable () async throws -> any QuickTransferLink

    static func first(of attempts: [Attempt], timeout: TimeInterval) async throws -> any QuickTransferLink {
        try await withThrowingTaskGroup(of: (any QuickTransferLink)?.self) { group in
            for attempt in attempts {
                group.addTask { try? await attempt() }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw QuickTransferError.timedOut
            }
            var winner: (any QuickTransferLink)?
            var failures = 0
            while winner == nil, let result = try await group.next() {
                if let result { winner = result } else { failures += 1 }
                if winner == nil, failures == attempts.count { throw QuickTransferError.closed }
            }
            group.cancelAll()
            await closeLosers(in: &group)
            guard let winner else { throw QuickTransferError.closed }
            return winner
        }
    }

    private static func closeLosers(in group: inout ThrowingTaskGroup<(any QuickTransferLink)?, Error>) async {
        while true {
            do {
                guard let late = try await group.next() else { return }
                late?.close()
            } catch {
                continue
            }
        }
    }
}
