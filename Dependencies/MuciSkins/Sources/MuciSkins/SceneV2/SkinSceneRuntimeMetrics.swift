import Foundation
import SwiftUI

@MainActor
public final class SkinSceneRuntimeMetrics {
    public static let shared = SkinSceneRuntimeMetrics()
    public struct Record { public var nodes: Int; public var frames: UInt64 = 0; public var audioReaders: Int = 0 }
    /// One GPU layer's frame pacing since its scene mounted. Times in seconds.
    public struct Pacing {
        public var frames: UInt64 = 0
        /// Frames that came more than one and a half display frames after the previous one.
        public var late: UInt64 = 0
        /// Ticks skipped because the previous frame still waited for its drawable.
        public var skipped: UInt64 = 0
        public var worstGap = 0.0
        public var waitTotal = 0.0
        public var worstWait = 0.0
        /// Presents that waited more than 4 ms for a drawable.
        public var longWaits: UInt64 = 0
    }
    public private(set) var records: [String: Record] = [:]
    /// Keyed by the scene's metrics ID, a slash, and the layer node's ID.
    public private(set) var pacing: [String: Pacing] = [:]
    func mount(_ id: String, nodes: Int) {
        records[id] = Record(nodes: nodes)
        pacing = pacing.filter { !$0.key.hasPrefix(id + "/") }
    }
    func unmount(_ id: String) {
        records.removeValue(forKey: id)
        pacing = pacing.filter { !$0.key.hasPrefix(id + "/") }
    }
    func frame(_ id: String, audioReaders: Int) { records[id]?.frames &+= 1; records[id]?.audioReaders = audioReaders }
    func pace(_ key: String, _ update: (inout Pacing) -> Void) { update(&pacing[key, default: Pacing()]) }
}

extension EnvironmentValues {
    @Entry var skinSceneMetricsID = ""
}
