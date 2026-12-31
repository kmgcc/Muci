//
//  AudioHostActivity.swift
//  kmgccc_player
//

import Foundation
import Synchronization

/// What the App around the audio code is busy with. The spectrum publishes
/// less often while a part of the App is shown for the first time, and its
/// diagnostics name what was going on. The App says so once, at launch.
public nonisolated enum AudioHostActivity {
    private struct Reports: Sendable {
        var isShowingSomethingNew: @Sendable () -> Bool = { false }
        var operations: @Sendable () -> String = { "none" }
    }

    private static let reports = Mutex(Reports())

    public static func report(
        isShowingSomethingNew: @escaping @Sendable () -> Bool,
        operations: @escaping @Sendable () -> String
    ) {
        reports.withLock { $0 = Reports(isShowingSomethingNew: isShowingSomethingNew, operations: operations) }
    }

    static var isShowingSomethingNew: Bool { reports.withLock { $0.isShowingSomethingNew }() }
    static var operations: String { reports.withLock { $0.operations }() }
}
