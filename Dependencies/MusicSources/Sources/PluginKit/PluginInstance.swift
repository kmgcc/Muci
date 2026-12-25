import Foundation

/// A plugin at work for one connection. Every call goes through `run`, which
/// gives it a time limit, ends it when the plugin is switched off and learns
/// from the outcome.
///
/// `@unchecked Sendable`: every stored `var` is guarded by `lock`.
public final class PluginInstance: @unchecked Sendable {
    public struct NewerInterface: Error, Equatable {}

    public let descriptor: PluginDescriptor
    private let capabilities: PluginCapabilities
    private let lock = NSLock()
    private var ledger: OperationLedger
    private var running = true
    private var calls: [UUID: @Sendable () -> Void] = [:]

    public init(_ plugin: any MuciPlugin, host: any PluginHost,
                client: Set<PluginOperation> = Set(PluginOperation.allCases)) throws {
        descriptor = plugin.descriptor
        guard descriptor.interface <= PluginDescriptor.currentInterface else { throw NewerInterface() }
        capabilities = plugin.capabilities(using: host)
        ledger = OperationLedger(client: client)
    }

    public var isRunning: Bool { lock.withLock { running } }

    public func start() { lock.withLock { running = true } }

    /// Ends everything under way. Data already brought in is not touched.
    public func stop() {
        let ending = lock.withLock {
            running = false
            defer { calls = [:] }
            return Array(calls.values)
        }
        for end in ending { end() }
    }

    public func status(of operation: PluginOperation, on target: OperationTarget = .anything) -> OperationStatus {
        lock.withLock {
            ledger.status(of: operation, on: target, provided: capabilities.provides(operation), running: running)
        }
    }

    /// For what the app learns by itself, such as a changed account.
    public func updateLedger(_ change: (inout OperationLedger) -> Void) { lock.withLock { change(&ledger) } }

    /// Starts over with what is known: asks the server who it is and what it can do.
    public func connect(timeout: Duration = .seconds(20)) async throws -> ServerReport? {
        updateLedger { $0.forget() }
        guard let server = capabilities.server else { return nil }
        do {
            let report = try await limited(timeout) { try await server.probe() }
            updateLedger { $0.learn(report) }
            return report
        } catch {
            updateLedger { $0.failed(.browse, with: error) }
            throw error
        }
    }

    public func run<Provider: Sendable, Answer: Sendable>(
        _ operation: PluginOperation,
        on target: OperationTarget = .anything,
        with provider: KeyPath<PluginCapabilities, Provider?>,
        timeout: Duration = .seconds(30),
        _ body: @escaping @Sendable (Provider) async throws -> Answer
    ) async throws -> Answer {
        guard let provider = capabilities[keyPath: provider] else { throw SourceError.notOffered(operation) }
        do {
            let answer = try await limited(timeout) { try await body(provider) }
            updateLedger {
                $0.succeeded(operation, on: target)
                if let playlists = answer as? [SourcePlaylist] { $0.learn(playlists) }
            }
            return answer
        } catch {
            updateLedger { $0.failed(operation, on: target, with: error) }
            throw error
        }
    }

    private func limited<Answer: Sendable>(
        _ timeout: Duration, _ body: @escaping @Sendable () async throws -> Answer
    ) async throws -> Answer {
        try Task.checkCancellation()
        let id = UUID()
        let work = Task { try await body() }
        let isAccepted = lock.withLock {
            if running { calls[id] = { work.cancel() } }
            return running
        }
        guard isAccepted else {
            work.cancel()
            throw SourceError.stopped
        }
        let limit = Task {
            try await Task.sleep(for: timeout)
            work.cancel()
        }
        defer {
            limit.cancel()
            _ = lock.withLock { calls.removeValue(forKey: id) }
        }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        // Whoever cancelled decides what the caller hears, not the error the
        // interrupted work happened to end with.
        guard work.isCancelled else { return try result.get() }
        if !isRunning { throw SourceError.stopped }
        if Task.isCancelled { throw CancellationError() }
        throw SourceError.timedOut
    }
}
