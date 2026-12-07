import Foundation
import Testing
@testable import LibraryStoreProto

/// design §12.4 on real files. `SYNC_TEST_ROOT` points the test at another
/// volume (an exFAT image: no `fsgetpath`, so moving out of the source
/// reads as missing).
@Suite struct SyncClassifierTests {
    @Test func classifiesRealFileOperations() throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SYNC_TEST_ROOT"] ?? fm.temporaryDirectory.path)
            .appendingPathComponent("sync-\(UUID().uuidString)")
        let source = base.appendingPathComponent("src")
        for dir in ["src/a", "src/b", "outside"] { try fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: base) }
        func write(_ relative: String, _ bytes: Int, _ seed: UInt8, atomic: Bool = false) throws {
            try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0) &+ seed }).write(to: source.appendingPathComponent(relative), options: atomic ? .atomic : [])
        }
        for i in 1...8 { try write("a/\(i).flac", 100_000 + i, UInt8(i)) }
        func list(_ dir: String) -> [FileObservation] {
            ((try? fm.contentsOfDirectory(atPath: source.appendingPathComponent(dir).path)) ?? [])
                .filter { !$0.hasPrefix(".") }.compactMap { FileObservation.observe(root: source, relativePath: "\(dir)/\($0)") }
        }
        let probe: (FileObservation) -> (format: String, durationMs: Int64)? = { ((($0.relativePath as NSString).pathExtension), $0.size / 100) }
        var known: [KnownLocation] = list("a").map { KnownLocation(id: ($0.relativePath as NSString).lastPathComponent, observation: $0, format: "flac", durationMs: $0.size / 100) }
        known.sort { $0.id < $1.id }
        let byFileID = Dictionary(known.map { ("\($0.observation.volumeUUID):\($0.observation.fileID)", $0) }, uniquingKeysWith: { a, _ in a })

        try fm.moveItem(at: source.appendingPathComponent("a/1.flac"), to: source.appendingPathComponent("a/1 renamed.flac"))
        try fm.moveItem(at: source.appendingPathComponent("a/2.flac"), to: source.appendingPathComponent("b/2.flac"))
        let handle = try FileHandle(forUpdating: source.appendingPathComponent("a/3.flac")); try handle.seekToEnd(); try handle.write(contentsOf: Data([1, 2])); try handle.close()
        try write("a/4.flac", 100_004, 99, atomic: true)          // tag editor: same audio, new file
        try write("a/5.flac", 400_000, 7, atomic: true)           // another song saved over it
        try fm.removeItem(at: source.appendingPathComponent("a/6.flac"))
        try write("a/7 new.flac", 50_000, 3)
        try fm.copyItem(at: source.appendingPathComponent("a/1 renamed.flac"), to: source.appendingPathComponent("b/copy.flac"))
        try fm.moveItem(at: source.appendingPathComponent("a/8.flac"), to: base.appendingPathComponent("outside/8.flac"))

        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let sourceReal = String(cString: realpath(source.path, &buffer))
        var merged: [String: SyncChange] = [:]
        var fresh: [String] = []
        for dir in ["a", "b"] {
            let changes = SyncClassifier.classify(
                directory: dir, listing: list(dir), known: known.filter { $0.observation.relativePath.hasPrefix(dir + "/") },
                knownByFileID: { byFileID["\($0):\($1)"] },
                locate: { SyncClassifier.fsPath(volumeRoot: source, fileID: $0.observation.fileID) },
                isInSource: { $0.hasPrefix(sourceReal + "/") }, probe: probe)
            for change in changes {
                switch change {
                case .unchanged(let id), .contentChanged(let id, _), .rewritten(let id, _), .replaced(let id, _), .movedOutOfSource(let id, _):
                    merged[id] = change
                case .moved(let id, let to):
                    // Both directories report a cross-directory move; keep the in-source path form.
                    merged[id] = .moved(id, to: FileObservation(relativePath: (to.relativePath as NSString).lastPathComponent, volumeUUID: "", fileID: 0, size: 0, mtimeNs: 0))
                case .missing(let id):
                    if merged[id] == nil { merged[id] = change }
                case .newFile(let observation):
                    fresh.append(observation.relativePath)
                }
            }
        }
        func moved(_ name: String) -> SyncChange { .moved("", to: FileObservation(relativePath: name, volumeUUID: "", fileID: 0, size: 0, mtimeNs: 0)) }
        func movedTo(_ id: String) -> String? { if case .moved(_, let to)? = merged[id] { return to.relativePath }; return nil }
        #expect(movedTo("1.flac") == "1 renamed.flac")
        #expect(movedTo("2.flac") == "2.flac")
        if case .contentChanged? = merged["3.flac"] {} else { Issue.record("3: \(String(describing: merged["3.flac"]))") }
        if case .rewritten? = merged["4.flac"] {} else { Issue.record("4: \(String(describing: merged["4.flac"]))") }
        if case .replaced? = merged["5.flac"] {} else { Issue.record("5: \(String(describing: merged["5.flac"]))") }
        #expect(merged["6.flac"] == .missing("6.flac"))
        let canLocate = SyncClassifier.fsPath(volumeRoot: source, fileID: known[0].observation.fileID) != nil
            || SyncClassifier.fsPath(volumeRoot: source, fileID: FileObservation.observe(root: source, relativePath: "a/3.flac")!.fileID) != nil
        if canLocate {
            if case .movedOutOfSource? = merged["8.flac"] {} else { Issue.record("8: \(String(describing: merged["8.flac"]))") }
        } else {
            #expect(merged["8.flac"] == .missing("8.flac"))
        }
        #expect(Set(fresh) == ["a/7 new.flac", "b/copy.flac"])
        print("volume \(known[0].observation.volumeUUID.prefix(8)) fsgetpath \(canLocate):", merged.sorted { $0.key < $1.key }.map { "\($0.key)→\($0.value)" })
    }
}
