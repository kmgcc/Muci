import Foundation
import MuciLibraryStore

// muci-library migrate <v1 library> <target .muci-migrating directory>
func runMigrate(_ arguments: [String]) -> Never {
    guard arguments.count == 3 else {
        print("usage: muci-library migrate <v1 library> <target directory>")
        exit(2)
    }
    let batch = ProcessInfo.processInfo.environment["MIGRATE_BATCH"].flatMap { Int($0) } ?? 200
    // MIGRATE_GLOBAL: global store directory (default: <target>/../Global).
    // MIGRATE_OVERRIDES: v1 externalPlayback.matchOverrides.v1 exported as JSON.
    let environment = ProcessInfo.processInfo.environment
    // Ctrl-C cancels at the next batch boundary; running again resumes.
    let control = MigrationControl()
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    interrupt.setEventHandler { print("cancelling at the next batch…"); control.cancel() }
    interrupt.resume()
    let migrator = LegacyMigrator(legacyRoot: URL(fileURLWithPath: arguments[1]), targetRoot: URL(fileURLWithPath: arguments[2]),
                                  globalRoot: environment["MIGRATE_GLOBAL"].map { URL(fileURLWithPath: $0) },
                                  externalOverrides: environment["MIGRATE_OVERRIDES"].map { URL(fileURLWithPath: $0) }, batchSize: batch,
                                  control: control)
    do {
        let report = try migrator.run()
        print(String(format: "done in %.2f s, peak footprint %.1f MB", report.totalSeconds, report.peakFootprintMB))
        if report.reprocessedTracks > 0 { print("re-processed \(report.reprocessedTracks) changed tracks") }
        if let reason = report.restartedBecause { print("restarted: \(reason)") }
        for (stage, seconds) in report.stageSeconds.sorted(by: { $0.value > $1.value }) { print(String(format: "  %-18@ %.2f s", stage as NSString, seconds)) }
        print("counts:", report.counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        print("files:", report.files)
        print("checks:"); for (name, result) in report.checks.sorted(by: { $0.key < $1.key }) { print("  \(name): \(result)") }
        print("anomalies:"); for (kind, entry) in report.anomalies.sorted(by: { $0.key < $1.key }) { print("  \(kind) ×\(entry.count): \(entry.examples.prefix(2).joined(separator: " | "))") }
        print("provenance:"); for (table, counts) in report.provenance.sorted(by: { $0.key < $1.key }) { print("  \(table): \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))") }
        print("dropped:", report.dropped.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        print("unmigrated user files (\(report.unmigratedUserFiles.count)):"); for file in report.unmigratedUserFiles { print("  \(file)") }
        print("unknown reasons:"); for (reason, n) in report.unknownReasons.sorted(by: { $0.value > $1.value }) { print("  \(n)  \(reason)") }
        // MIGRATE_COMMIT_REGISTRY: enable through the §14.6 commit point.
        if report.failures.isEmpty, let registry = environment["MIGRATE_COMMIT_REGISTRY"] {
            let migrating = URL(fileURLWithPath: arguments[2])
            let final = migrating.deletingPathExtension()
            let start = Date()
            try MigrationCommit.commit(registryURL: URL(fileURLWithPath: registry), legacyID: report.legacyRoot, migrating: migrating, final: final)
            let store = try LibraryStore(rootURL: final)
            print(String(format: "committed to %@ in %.0f ms; reopen identity %@; resume check %@", final.lastPathComponent, Date().timeIntervalSince(start) * 1000,
                         "\(try store.checkOpenIdentity(registry: LibraryRegistryV2.load(URL(fileURLWithPath: registry))))",
                         "\(try LegacyMigrator.resumeDecision(legacyRoot: URL(fileURLWithPath: arguments[1]), target: final))"))
        }
        exit(report.failures.isEmpty ? 0 : 1)
    } catch {
        print("migration failed: \(error)")
        exit(1)
    }
}

// muci-library assess <v1 library> <target parent directory>
func runAssess(_ arguments: [String]) -> Never {
    guard arguments.count == 3 else {
        print("usage: muci-library assess <v1 library> <target parent directory>")
        exit(2)
    }
    let start = Date()
    let result = MigrationAssessment.assess(legacyRoot: URL(fileURLWithPath: arguments[1]), targetParent: URL(fileURLWithPath: arguments[2]))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: (try? encoder.encode(result)) ?? Data(), as: UTF8.self))
    print(String(format: "canStart=%@ in %.0f ms", result.canStart ? "yes" : "no", Date().timeIntervalSince(start) * 1000))
    exit(result.canStart ? 0 : 1)
}
