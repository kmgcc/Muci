import Foundation
import MuciLibraryStore

// muci-library import <library-dir> <source-dir> [--batch N] [--reads N] [--virtual COUNT]
// Imports a source folder (or COUNT virtual files) into a prototype library
// and reports time, footprint before/peak/after, and batches.

func runImport(_ arguments: [String]) async throws {
    guard arguments.count >= 3 else {
        FileHandle.standardError.write(Data("usage: muci-library import <library-dir> <source-dir> [--batch N] [--reads N] [--virtual COUNT]\n".utf8))
        exit(2)
    }
    func option(_ name: String) -> Int? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return Int(arguments[index + 1])
    }
    let libraryURL = URL(fileURLWithPath: arguments[1])
    let sourceURL = URL(fileURLWithPath: arguments[2])
    let batchSize = option("--batch") ?? 100
    var options = ImportOptions()
    options.maxConcurrentReads = option("--reads") ?? 4
    let virtualCount = option("--virtual")

    let sampler = PeakSampler()
    let before = Footprint.current()
    let store = try LibraryStore.create(at: libraryURL, name: "Prototype")
    let sampling = Task.detached {
        while !Task.isCancelled {
            sampler.sample()
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
    let start = Date()
    let lap = Lap()
    var firstVisible: TimeInterval?
    let summary: ImportSummary
    let source = try await store.addSource(SourceInput(kind: .directory, displayName: sourceURL.lastPathComponent, bookmark: nil, path: sourceURL.path))
    let destination = ImportDestination(isManual: true)
    if let virtualCount {
        summary = try await store.importFiles(
            from: VirtualBatchSequence(count: virtualCount, batchSize: batchSize, sourceID: source),
            to: destination, preparer: ReaderImportPreparer(SyntheticMetadataReader()), options: options, onBatchCommitted: { batch in
            if batch.summary.batches == 1 { print(String(format: "first batch visible at %.2f s", Date().timeIntervalSince(start))) }
            // Seconds per 5,000 files: flat = linear total time.
            if batch.summary.imported % 5_000 == 0 {
                print(String(format: "  %6d files  %.2f s for the last 5,000", batch.summary.imported, Date().timeIntervalSince(lap.value)))
                lap.value = Date()
            }
        })
    } else {
        summary = try await store.importFiles(
            from: DirectoryBatchSequence(roots: [ImportRoot(url: sourceURL, sourceID: source)], batchSize: batchSize),
            to: destination, preparer: ReaderImportPreparer(AVFoundationMetadataReader()), options: options, onBatchCommitted: { batch in
            if batch.summary.batches == 1 { print(String(format: "first batch visible at %.2f s", Date().timeIntervalSince(start))) }
        })
    }
    let elapsed = Date().timeIntervalSince(start)
    sampling.cancel()
    sampler.sample()
    let after = Footprint.current()
    let (peak, samples) = sampler.result
    print(String(format: "scanned %d imported %d duplicates %d failed %d batches %d in %.2f s",
                 summary.scanned, summary.imported, summary.duplicates, summary.failed, summary.batches, elapsed))
    print(String(format: "footprint MB: before %.1f  peak %.1f  after %.1f  peak-before %.1f",
                 Footprint.megabytes(before), Footprint.megabytes(peak), Footprint.megabytes(after),
                 Footprint.megabytes(peak) - Footprint.megabytes(before)))
    // Footprint at each tenth of the run, to show whether the curve is flat.
    let stride = max(1, samples.count / 10)
    let curve = Swift.stride(from: 0, to: samples.count, by: stride).map { String(format: "%.0f", Footprint.megabytes(samples[$0].1)) }
    print("footprint curve MB: " + curve.joined(separator: " "))
    print("tracks in database: \(try store.trackCount()), change_seq \(try store.changeSeq())")
}

final class PeakSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var samples: [(Double, UInt64)] = []
    private let start = Date()
    func sample() {
        let value = Footprint.current()
        lock.lock(); defer { lock.unlock() }
        peak = max(peak, value)
        samples.append((Date().timeIntervalSince(start), value))
    }
    var result: (peak: UInt64, samples: [(Double, UInt64)]) {
        lock.lock(); defer { lock.unlock() }
        return (peak, samples)
    }
}

final class Lap: @unchecked Sendable { var value = Date() }
