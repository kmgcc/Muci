//
//  ProcessMemory.swift
//  kmgccc_player
//
//  Hands freed memory back to the system.
//

import Darwin
import Foundation
import SQLite3

public nonisolated enum ProcessMemory {
    private static let queue = DispatchQueue(
        label: "kmgccc.cache.process-memory-trim",
        qos: .utility
    )

    /// Allocator relief walks every malloc zone and can hold the main thread
    /// for tens of milliseconds, long enough to drop lyric and cover frames.
    public static func trimInBackground() async {
        await withCheckedContinuation { continuation in
            queue.async {
                trim()
                continuation.resume()
            }
        }
    }

    public static func trim() {
        sqlite3_release_memory(Int32.max)
        var count: UInt32 = 0
        var zonesPtr: UnsafeMutablePointer<vm_address_t>?
        if malloc_get_all_zones(mach_task_self_, nil, &zonesPtr, &count) == KERN_SUCCESS, let zonesPtr {
            for i in 0..<Int(count) {
                if let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(zonesPtr[i])) {
                    malloc_zone_pressure_relief(zone, 0)
                }
            }
        }
        malloc_zone_pressure_relief(nil, 0)
    }
}
