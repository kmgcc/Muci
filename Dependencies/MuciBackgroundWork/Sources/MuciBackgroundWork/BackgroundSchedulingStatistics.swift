import Foundation

nonisolated enum SystemThermalLevel: Int, Comparable, Sendable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    nonisolated static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    nonisolated init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }
}

public nonisolated enum SystemMemoryPressureLevel: Int, Comparable, Sendable {
    case normal = 0
    case warning = 1
    case critical = 2

    public nonisolated static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension BackgroundWaitReason {
    /// Stable key used by the anonymous scheduling statistics.
    nonisolated var statisticsKey: String {
        switch self {
        case .disabled: "disabled"
        case .launching: "launching"
        case .onBattery: "on_battery"
        case .lowPowerMode: "low_power_mode"
        case .thermal: "thermal"
        case .memoryPressure: "memory_pressure"
        case .systemBusy: "system_busy"
        case .confirmingIdle: "confirming_idle"
        case .storage: "storage"
        case .libraryBusy: "library_busy"
        case .importing: "importing"
        case .userActive: "user_active"
        case .playbackSupply: "playback_supply"
        case .resting: "resting"
        case .offline: "offline"
        case .expensiveNetwork: "expensive_network"
        }
    }
}

/// Session totals of how the Mac and the scheduler behaved, kept as time in
/// each state. It holds only durations and no content; the anonymous
/// statistics and the daily log line are built from it.
nonisolated struct BackgroundSchedulingStatistics: Sendable {
    nonisolated struct State: Equatable, Sendable {
        var onACPower = true
        var thermal: SystemThermalLevel = .nominal
        var memory: SystemMemoryPressureLevel = .normal
        /// Idle batch work exists, whether running, paused or waiting.
        var idlePending = false
        var idleRunning = false
        var waitReason: BackgroundWaitReason?

        nonisolated init() {}
    }

    private(set) var startedAt: TimeInterval
    private var lastTime: TimeInterval
    private var state = State()

    private(set) var sessionSeconds: Double = 0
    private(set) var onACSeconds: Double = 0
    private(set) var thermalSeconds: [SystemThermalLevel: Double] = [:]
    private(set) var memorySeconds: [SystemMemoryPressureLevel: Double] = [:]
    private(set) var idlePendingSeconds: Double = 0
    private(set) var idleRunningSeconds: Double = 0
    private(set) var waitSeconds: [BackgroundWaitReason: Double] = [:]
    /// Waiting time while on AC power; the blockers that matter for tuning.
    private(set) var waitSecondsOnAC: [BackgroundWaitReason: Double] = [:]

    nonisolated init(now: TimeInterval) {
        startedAt = now
        lastTime = now
    }

    /// Attributes the time since the last call to the previous state, then
    /// switches to `newState`.
    nonisolated mutating func advance(to now: TimeInterval, state newState: State) {
        let delta = max(0, now - lastTime)
        if delta > 0 {
            sessionSeconds += delta
            if state.onACPower { onACSeconds += delta }
            if state.thermal != .nominal { thermalSeconds[state.thermal, default: 0] += delta }
            if state.memory != .normal { memorySeconds[state.memory, default: 0] += delta }
            if state.idlePending {
                idlePendingSeconds += delta
                if state.idleRunning {
                    idleRunningSeconds += delta
                } else if let reason = state.waitReason {
                    waitSeconds[reason, default: 0] += delta
                    if state.onACPower { waitSecondsOnAC[reason, default: 0] += delta }
                }
            }
        }
        lastTime = now
        state = newState
    }

    /// Share of idle-pending time lost to each reason, largest first.
    nonisolated func waitShares(onACOnly: Bool = false) -> [(reason: BackgroundWaitReason, share: Double)] {
        let source = onACOnly ? waitSecondsOnAC : waitSeconds
        let total = source.values.reduce(0, +)
        guard total > 0 else { return [] }
        return source
            .map { (reason: $0.key, share: $0.value / total) }
            .sorted { $0.share > $1.share }
    }

    /// One line for the daily log.
    nonisolated func logLine() -> String {
        func percent(_ value: Double) -> Int { Int((value * 100).rounded()) }
        let session = max(sessionSeconds, 1)
        let waits = waitShares(onACOnly: true).prefix(4)
            .map { "\($0.reason.statisticsKey)=\(percent($0.share))%" }
            .joined(separator: " ")
        return "[Background] day summary session=\(Int(sessionSeconds))s "
            + "ac=\(percent(onACSeconds / session))% "
            + "idlePending=\(percent(idlePendingSeconds / session))% "
            + "idleRunning=\(percent(idleRunningSeconds / session))% "
            + "waitOnAC[\(waits)]"
    }
}

/// The anonymous per-session summary: bands and ratios only.
nonisolated struct BackgroundSchedulingSummary: Equatable, Sendable {
    var cpuBaselineBand: String?
    var acPowerRatio: Double
    var thermalRatios: [String: Double]
    var memoryRatios: [String: Double]
    var idlePendingRatio: Double
    var idleRunRatio: Double
    var waitRatios: [String: Double]
    var pacing: String
    var preparationEnabled: Bool

    /// Bands for the learned baseline of the other processes' CPU load.
    nonisolated static func baselineBand(_ percent: Double) -> String {
        switch percent {
        case ..<10: "lt10"
        case ..<20: "10_20"
        case ..<30: "20_30"
        case ..<40: "30_40"
        default: "ge40"
        }
    }

    nonisolated init(
        statistics: BackgroundSchedulingStatistics,
        learnedBaseline: Double?,
        pacing: BackgroundPacingMode,
        preparationEnabled: Bool
    ) {
        let session = max(statistics.sessionSeconds, 1)
        func ratio(_ seconds: Double, of total: Double) -> Double {
            guard total > 0 else { return 0 }
            return (min(1, max(0, seconds / total)) * 100).rounded() / 100
        }
        cpuBaselineBand = learnedBaseline.map(Self.baselineBand)
        acPowerRatio = ratio(statistics.onACSeconds, of: session)
        thermalRatios = [
            "fair": ratio(statistics.thermalSeconds[.fair] ?? 0, of: session),
            "serious": ratio(statistics.thermalSeconds[.serious] ?? 0, of: session),
            "critical": ratio(statistics.thermalSeconds[.critical] ?? 0, of: session),
        ]
        memoryRatios = [
            "warning": ratio(statistics.memorySeconds[.warning] ?? 0, of: session),
            "critical": ratio(statistics.memorySeconds[.critical] ?? 0, of: session),
        ]
        idlePendingRatio = ratio(statistics.idlePendingSeconds, of: session)
        idleRunRatio = ratio(statistics.idleRunningSeconds, of: session)
        var waits: [String: Double] = [:]
        for (reason, seconds) in statistics.waitSeconds {
            waits[reason.statisticsKey] = ratio(seconds, of: statistics.idlePendingSeconds)
        }
        waitRatios = waits
        self.pacing = pacing.rawValue
        self.preparationEnabled = preparationEnabled
    }
}

/// Bounded aggregates for the consented telemetry session. No task identifiers
/// or error descriptions cross this boundary.
public nonisolated struct BackgroundTaskSampling: Sendable {
    static let histogramBoundsMS = [250, 1_000, 5_000, 15_000, 60_000, 300_000, 900_000, 3_600_000, 21_600_000]

    struct Context: Codable, Sendable {
        var observed_ms = 0
        var running_ms = 0
        var idle_ms: [String: Int] = [:]
        var cpu_running_ms: [String: Int] = [:]
        var cpu_other_ms: [String: Int] = [:]
        var memory_running_ms: [String: Int] = [:]
        var memory_other_ms: [String: Int] = [:]
        var thermal_running_ms: [String: Int] = [:]
        var thermal_other_ms: [String: Int] = [:]
        var supply_running = 0
        var supply_other = 0
        var overlapping_blocks: [String: Int] = [:]
    }

    struct Domain: Codable, Sendable {
        var submitted = 0
        var started = 0
        var completed = 0
        var failed = 0
        var cancelled = 0
        var retried = 0
        var paused = 0
        var interrupted = 0
        var queued_ms = Array(repeating: 0, count: BackgroundTaskSampling.histogramBoundsMS.count + 1)
        var execution_ms = Array(repeating: 0, count: BackgroundTaskSampling.histogramBoundsMS.count + 1)
        var work_ms = 0
        var backlog = 0
        var derived_backlog: Int?
        var oldest_queued_ms: Int?
    }

    public struct Snapshot: Codable, Sendable {
        var version = 2
        var strategy = 1
        var contexts: [String: Context] = [:]
        var domains: [String: Domain] = [:]
    }

    struct State: Sendable {
        var context: String
        var anyRunning: Bool
        var idleActivity: String?
        var cpuBand: String
        var thermal: Int
        var memory: Int
    }

    private(set) var snapshot = Snapshot()
    private var previous: State?
    private var lastMS: Int?

    /// Quantize at interval boundaries so all duration partitions use the same delta.
    mutating func advance(to now: TimeInterval, state: State?) {
        let nowMS = Int((now * 1_000).rounded())
        if let previous, let lastMS, nowMS > lastMS {
            let duration = nowMS - lastMS
            let key = previous.context
            snapshot.contexts[key, default: Context()].observed_ms += duration
            if let activity = previous.idleActivity {
                snapshot.contexts[key, default: Context()].idle_ms[activity, default: 0] += duration
            }
            if previous.anyRunning {
                snapshot.contexts[key, default: Context()].running_ms += duration
                snapshot.contexts[key, default: Context()].cpu_running_ms[previous.cpuBand, default: 0] += duration
                snapshot.contexts[key, default: Context()].memory_running_ms[String(previous.memory), default: 0] += duration
                snapshot.contexts[key, default: Context()].thermal_running_ms[String(previous.thermal), default: 0] += duration
            } else {
                snapshot.contexts[key, default: Context()].cpu_other_ms[previous.cpuBand, default: 0] += duration
                snapshot.contexts[key, default: Context()].memory_other_ms[String(previous.memory), default: 0] += duration
                snapshot.contexts[key, default: Context()].thermal_other_ms[String(previous.thermal), default: 0] += duration
            }
        }
        previous = state
        lastMS = nowMS
    }

    mutating func recordShortfall() {
        guard let state = previous else { return }
        if state.anyRunning {
            snapshot.contexts[state.context, default: Context()].supply_running += 1
        } else {
            snapshot.contexts[state.context, default: Context()].supply_other += 1
        }
    }

    mutating func recordOverlappingBlocks(_ reasons: Set<String>, primary: String?) {
        guard let state = previous else { return }
        for reason in reasons where reason != primary {
            snapshot.contexts[state.context, default: Context()].overlapping_blocks[reason, default: 0] += 1
        }
    }

    mutating func editDomain(_ domain: BackgroundWorkDomain, _ update: (inout Domain) -> Void) {
        update(&snapshot.domains[domain.rawValue, default: Domain()])
    }

    static func bucket(for seconds: TimeInterval) -> Int {
        let milliseconds = max(0, seconds) * 1_000
        return histogramBoundsMS.firstIndex { milliseconds <= Double($0) } ?? histogramBoundsMS.count
    }
}
