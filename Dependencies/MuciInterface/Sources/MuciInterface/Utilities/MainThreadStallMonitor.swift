//
//  MainThreadStallMonitor.swift
//  kmgccc_player
//

import Dispatch
import Foundation
import MuciFoundation

@MainActor
public final class MainThreadStallMonitor {
    private var timer: DispatchSourceTimer?
    private var expectedFireTime = DispatchTime.now()

    private let interval: DispatchTimeInterval = .milliseconds(50)
    private let intervalNanoseconds: UInt64 = 50_000_000
    private let warningThresholdMs = 50.0
    private let criticalThresholdMs = 100.0

    /// Closure that returns the current playback state for stall diagnostics.
    /// Set by AppSessionHost after dependencies are ready.
    public var playbackStateProvider: (() -> (isPlaying: Bool, trackIDPrefix: String, activeSurface: String))?

    public init() {}

    public func start() {
        guard timer == nil else { return }

        expectedFireTime = .now() + interval

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: expectedFireTime, repeating: interval, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.tick()
            }
        }
        self.timer = timer
        timer.resume()

        if LogConfig.mainThreadStallLoggingEnabled {
            Log.info("[MainThreadStall] monitor started thresholdMs=50", category: .perf)
        }
    }

    private func tick() {
        let now = DispatchTime.now()
        let delayNs = now.uptimeNanoseconds > expectedFireTime.uptimeNanoseconds
            ? now.uptimeNanoseconds - expectedFireTime.uptimeNanoseconds
            : 0
        let delayMs = Double(delayNs) / 1_000_000.0

        if LogConfig.mainThreadStallLoggingEnabled, delayMs >= warningThresholdMs {
            let severity = delayMs >= criticalThresholdMs ? "critical" : "warning"
            let stack = FirstUseHitchDiagnostics.currentOperationStack()
            let recent = FirstUseHitchDiagnostics.recentEvents()

            let state = playbackStateProvider?()
            let isPlaying = state?.isPlaying ?? false
            let trackPrefix = state?.trackIDPrefix ?? "n/a"
            let surface = state?.activeSurface ?? "n/a"
            let contextMenu = ContextMenuDiagnostics.currentStateDescription()

            Log.warning(
                "[MainThreadStall] delayMs=\(String(format: "%.1f", delayMs)) severity=\(severity) thread=main operationStack=[\(stack)] recentEvents=[\(recent)] isPlaying=\(isPlaying) trackID=\(trackPrefix) surface=\(surface) contextMenu=[\(contextMenu)]",
                category: .perf
            )
            // The unified-log copy above is private, so a measurement run cannot
            // read it back. Mirror the same stall through the debug hook channel,
            // which is public and only active with KMGCCC_DEBUG_UI_HOOKS=1.
            DebugUIHooks.record(String(
                format: "main-stall delay=%.1fms severity=%@ surface=%@ stack=[%@] recent=[%@]",
                delayMs,
                severity,
                surface,
                stack,
                recent
            ))
        }

        expectedFireTime = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + intervalNanoseconds)
    }
}
