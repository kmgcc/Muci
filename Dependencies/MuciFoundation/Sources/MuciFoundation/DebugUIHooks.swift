//
//  DebugUIHooks.swift
//  kmgccc_player
//
//  Measurement lines for local performance work.
//

import Foundation
import OSLog

/// Measurement lines any part of the App may write, and the notifications its
/// views answer. Inactive unless the process is launched with
/// `KMGCCC_DEBUG_UI_HOOKS=1` or in test mode (`AppTestMode`). The actions a
/// script can ask for are in `DebugUIActions`.
@MainActor
public enum DebugUIHooks {
    /// Release has no hook path at all: the compiler folds this to `false`, so
    /// `record` and `DebugUIActions` cost nothing and no notification is
    /// registered. The call sites stay readable instead of being wrapped in
    /// `#if DEBUG` one by one.
    private nonisolated static let isEnabled: Bool = {
        #if DEBUG
        isRequested(in: ProcessInfo.processInfo.environment)
        #else
        false
        #endif
    }()
    #if DEBUG
    public nonisolated static func isRequested(in environment: [String: String]) -> Bool {
        environment["KMGCCC_DEBUG_UI_HOOKS"] == "1" || AppTestMode.isRequested(in: environment)
    }
    #endif
    public nonisolated static var diagnosticsEnabled: Bool { isEnabled }
    public static let fullscreenLyricsToggleNotification = Notification.Name("kmgccc.player.debug.fullscreen.lyrics.toggle")
    public static let fullscreenQuickPanelToggleNotification = Notification.Name("kmgccc.player.debug.fullscreen.quickpanel.toggle")
    public static let searchTextNotification = Notification.Name("kmgccc.player.debug.search.text")
    // The `ui` log category with public text: the measurement script reads
    // these lines from `log stream`, where `Log` interpolations are redacted.
    private nonisolated static let logger = Logger(subsystem: "kmg.myplayer2", category: LogCategory.ui.rawValue)

    /// Logs a measurement from any thread when the hooks are enabled, such as
    /// how long an offscreen render took.
    public nonisolated static func record(_ line: @autoclosure () -> String) {
        guard isEnabled else { return }
        write("debug-ui " + line())
    }

    /// Writes a finished line whether or not the hooks are enabled.
    public nonisolated static func write(_ line: String) {
        logger.notice("\(line, privacy: .public)")
    }
}
