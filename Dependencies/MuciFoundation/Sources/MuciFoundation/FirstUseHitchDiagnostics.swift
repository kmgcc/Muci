//
//  FirstUseHitchDiagnostics.swift
//  kmgccc_player
//
//  What is running on the main thread, and how long a first use takes.
//

import Foundation
import OSLog

public nonisolated struct FirstUseHitchToken: Sendable {
    let id: UUID
    let key: String
    let occurrence: Int
    let startedAtUptime: TimeInterval

    var phase: String {
        occurrence == 1 ? "cold" : "warm"
    }
}

public nonisolated enum FirstUseHitchDiagnostics {
    private struct StackEntry: Sendable {
        let id: UUID
        let description: String
        let startedAtUptime: TimeInterval
    }

    struct RingEvent: Sendable {
        let timestamp: TimeInterval
        let description: String
        let isBegin: Bool
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var countsByKey: [String: Int] = [:]
    /// Operation stack — supports nested operations on the main thread.
    private nonisolated(unsafe) static var operationStack: [StackEntry] = []
    /// Ring buffer of recent begin/end events (all threads).
    private nonisolated(unsafe) static var ringBuffer: [RingEvent] = []
    private static let ringCapacity = 64
    private static let ringLookbackSeconds: TimeInterval = 2.0
    private nonisolated(unsafe) static var signpostStates: [UUID: OSSignpostIntervalState] = [:]
    private static let signposter = OSSignposter(
        subsystem: "kmg.myplayer2",
        category: "first_use_hitch"
    )

    // MARK: - Begin / End

    public nonisolated static func begin(_ key: String, detail: String? = nil) -> FirstUseHitchToken {
        let id = UUID()
        let occurrence: Int
        let state = signposter.beginInterval("FirstUseHitch", id: signposter.makeSignpostID())

        lock.lock()
        occurrence = (countsByKey[key] ?? 0) + 1
        countsByKey[key] = occurrence
        signpostStates[id] = state

        let desc = operationDescription(key: key, occurrence: occurrence, detail: detail)
        let uptime = ProcessInfo.processInfo.systemUptime
        if Thread.isMainThread {
            operationStack.append(StackEntry(id: id, description: desc, startedAtUptime: uptime))
        }
        ringBuffer.append(RingEvent(timestamp: uptime, description: "begin:\(desc)", isBegin: true))
        if ringBuffer.count > ringCapacity {
            ringBuffer.removeFirst(ringBuffer.count - ringCapacity)
        }
        lock.unlock()

        if LogConfig.perfDebugEnabled {
            if !isHighFrequencyMenuEvent(key) || LogConfig.menuDiagnosticsVerbose {
                Log.info(
                    "[FirstUseHitch] begin key=\(key) phase=\(occurrence == 1 ? "cold" : "warm") occurrence=\(occurrence) thread=\(Thread.isMainThread ? "main" : "background")\(detail.map { " detail=\($0)" } ?? "")",
                    category: .perf
                )
            }
        }

        return FirstUseHitchToken(
            id: id,
            key: key,
            occurrence: occurrence,
            startedAtUptime: ProcessInfo.processInfo.systemUptime
        )
    }

    public nonisolated static func end(_ token: FirstUseHitchToken, detail: String? = nil) {
        let durationMs = (ProcessInfo.processInfo.systemUptime - token.startedAtUptime) * 1000
        let state: OSSignpostIntervalState?

        lock.lock()
        state = signpostStates.removeValue(forKey: token.id)
        // Remove from stack (may not be top if nested operations ended out of order).
        if let idx = operationStack.lastIndex(where: { $0.id == token.id }) {
            operationStack.remove(at: idx)
        }
        let desc = operationDescription(
            key: token.key,
            occurrence: token.occurrence,
            detail: detail
        )
        ringBuffer.append(RingEvent(
            timestamp: ProcessInfo.processInfo.systemUptime,
            description: "end:\(desc)",
            isBegin: false
        ))
        if ringBuffer.count > ringCapacity {
            ringBuffer.removeFirst(ringBuffer.count - ringCapacity)
        }
        lock.unlock()

        if let state {
            signposter.endInterval("FirstUseHitch", state)
        }

        if LogConfig.perfDebugEnabled {
            if !isHighFrequencyMenuEvent(token.key) || LogConfig.menuDiagnosticsVerbose {
                Log.info(
                    "[FirstUseHitch] end key=\(token.key) phase=\(token.phase) occurrence=\(token.occurrence) durationMs=\(String(format: "%.1f", durationMs))\(detail.map { " detail=\($0)" } ?? "")",
                    category: .perf
                )
            }
        }
    }

    private nonisolated static func isHighFrequencyMenuEvent(_ key: String) -> Bool {
        let lowerKey = key.lowercased()
        return lowerKey.contains("bodyupdate")
            || lowerKey.contains("contextmenu.build")
            || lowerKey.contains("contextmenu.submenubuild")
            || lowerKey.contains("contextmenu.actioninvoke")
            || lowerKey.contains("trackactionmenucontent")
            || lowerKey.contains("playlistactionsubmenu")
    }

    // MARK: - Accessors

    /// Top-of-stack operation description (backward compatible).
    public nonisolated static func currentMainOperationDescription() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return operationStack.last?.description
    }

    /// Full operation stack as "op1 > op2 > op3" (deepest last).
    public nonisolated static func currentOperationStack() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard !operationStack.isEmpty else { return "none" }
        return operationStack.map(\.description).joined(separator: " > ")
    }

    /// Recent events within the lookback window, formatted as compact strings.
    public nonisolated static func recentEvents(maxCount: Int = 8) -> String {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        let cutoff = now - ringLookbackSeconds
        let recent = ringBuffer.filter { $0.timestamp >= cutoff }.suffix(maxCount)
        guard !recent.isEmpty else { return "none" }
        return recent.map { "\($0.isBegin ? "+" : "-")\($0.description)" }.joined(separator: ", ")
    }

    // MARK: - Measure

    @discardableResult
    public nonisolated static func measure<T>(_ key: String, detail: String? = nil, _ body: () throws -> T) rethrows -> T {
        let token = begin(key, detail: detail)
        defer { end(token) }
        return try body()
    }

    // MARK: - Privacy-safe helpers

    /// First 8 characters of a UUID string for log prefixes.
    public nonisolated static func trackIDPrefix(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        return String(id.uuidString.prefix(8))
    }

    // MARK: - Private

    private nonisolated static func operationDescription(
        key: String,
        occurrence: Int,
        detail: String?
    ) -> String {
        "\(key)#\(occurrence == 1 ? "cold" : "warm")\(detail.map { ":\($0)" } ?? "")"
    }
}
