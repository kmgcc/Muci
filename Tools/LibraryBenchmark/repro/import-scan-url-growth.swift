// Reproduces the 2026-12-06 import-scan memory runaway (baseline finding 0).
//   swiftc -O -parse-as-library -o /tmp/scanrepro import-scan-url-growth.swift
//   /tmp/scanrepro <source dir> 2000 contains   # ~1.5 GB: quadratic standardizedFileURL, no pool
//   /tmp/scanrepro <source dir> 2000 pool       # ~30 MB: same loop inside autoreleasepool
//   /tmp/scanrepro <source dir> 2000 set        # ~7 MB, 0.08 s: normalize once + Set
// Keep the count small: memory grows ~780 bytes per comparison (n^2/2).

import Foundation
import Darwin

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return Double(info.phys_footprint) / 1_048_576
}

@main struct Repro {
    static func main() async {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let limit = Int(CommandLine.arguments[2])!
        let mode = CommandLine.arguments[3]   // "contains" | "cues" | "both"
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey,
                                      .isPackageKey, .isHiddenKey, .fileResourceIdentifierKey]
        let t0 = footprintMB()
        let result = await Task.detached(priority: .userInitiated) { () -> (Int, Double, Double) in
            var files: [URL] = []
            var stack = [root]
            while let dir = stack.popLast(), files.count < limit {
                let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
                for item in items {
                    let v = try? item.resourceValues(forKeys: Set(keys))
                    if v?.isDirectory == true { stack.append(item) }
                    else if item.pathExtension == "mp3" { files.append(item) }
                }
            }
            files = Array(files.prefix(limit))
            let afterEnum = footprintMB()
            var logical: [URL] = []
            if mode == "set" {
                var seen = Set<String>()
                for file in files where seen.insert(file.standardizedFileURL.path).inserted { logical.append(file) }
                return (logical.count, afterEnum, footprintMB())
            }
            for file in files {
                if mode != "contains" {
                    let parent = file.deletingLastPathComponent()
                    let listing = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
                    _ = listing.filter { $0.pathExtension.lowercased() == "cue" }
                }
                if mode == "pool" {
                    autoreleasepool {
                        if !logical.contains(where: { $0.standardizedFileURL == file.standardizedFileURL }) {
                            logical.append(file)
                        }
                    }
                } else if mode == "set" {
                    // what a fix would do: standardize each path once, Set lookup
                    _ = file
                } else if mode != "cues" {
                    if !logical.contains(where: { $0.standardizedFileURL == file.standardizedFileURL }) {
                        logical.append(file)
                    }
                } else {
                    logical.append(file)
                }
            }
            return (logical.count, afterEnum, footprintMB())
        }.value
        print(String(format: "mode=%@ files=%d footprint start %.0f, after enumeration %.0f, after loop %.0f MB",
                     mode, result.0, t0, result.1, result.2))
    }
}
