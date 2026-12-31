//
//  PromptDefaults.swift
//  kmgccc_player
//
//  The preferences domain that holds prompt state.
//

import Foundation
import MuciFoundation

/// Where install history, What's New, tip budgets and discovery progress live.
///
/// Release builds always use the standard domain. A debug run started with
/// `KMGCCC_DEBUG_PROMPTS_SANDBOX=<name>` keeps all of it in a separate domain,
/// so upgrade and fresh-install scenarios can be replayed without touching the
/// real prompt state. Test mode without a sandbox uses a scratch domain that
/// starts as a copy of the standard prompt state.
enum PromptDefaults {
    static let store: UserDefaults = {
        #if DEBUG
        let options = PromptDebugLaunchOptions.current
        if let suiteName = options.sandboxSuiteName,
           let sandbox = UserDefaults(suiteName: suiteName) {
            if options.copiesPromptState {
                PromptDebugLaunchOptions.copyPromptState(from: .standard, to: sandbox, suiteName: suiteName)
            }
            Log.info("[PromptDebug] prompt state sandbox: \(suiteName)", category: .ui)
            return sandbox
        }
        #endif
        return .standard
    }()
}
