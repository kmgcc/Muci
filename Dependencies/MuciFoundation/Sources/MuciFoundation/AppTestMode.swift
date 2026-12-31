//
//  AppTestMode.swift
//  kmgccc_player
//
//  The switch for automated runs of a Debug build.
//

import Foundation

/// Whether this launch is an automated test run, started with
/// `KMGCCC_TEST_MODE=1`.
///
/// Test mode installs `DebugUIActions` and holds back what the App shows on its
/// own initiative: prompts, guides, update checks and the seasonal decoration.
/// Whatever a run asks for explicitly still appears. Prompt state is read as
/// usual and written to a scratch domain (see `PromptDebugLaunchOptions`), so
/// the next normal launch finds it unchanged.
public nonisolated enum AppTestMode {
    /// Release builds never read the variable; the compiler folds this to `false`.
    public static let isEnabled: Bool = {
        #if DEBUG
        isRequested(in: ProcessInfo.processInfo.environment)
        #else
        false
        #endif
    }()

    #if DEBUG
    public static func isRequested(in environment: [String: String]) -> Bool {
        environment["KMGCCC_TEST_MODE"] == "1"
    }
    #endif
}
