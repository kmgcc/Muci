import Foundation

/// Runs authorized disk operations away from MainActor. The caller retains
/// destination access and the Library operation until the continuation returns.
/// Cancellation never resumes a continuation before its disk work has finished.
nonisolated final class AutomationFileWorker: Sendable {
    struct Move: Sendable {
        let from: URL
        let destination: URL
    }

    private let queue: DispatchQueue

    init(queue: DispatchQueue = DispatchQueue(label: "player.automation.files", qos: .userInitiated)) {
        self.queue = queue
    }

    /// One song's files, under one name that none of them has yet.
    func export(audio: URL?, named stem: String, files: [URL], texts: [(ext: String, text: String)], to directory: URL) async throws -> [URL] {
        try await perform {
            let exts = [audio?.pathExtension].compactMap { $0 } + files.map(\.pathExtension) + texts.map(\.ext)
            func url(_ name: String, _ ext: String) -> URL { directory.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)") }
            // Naming and copying share the serial queue, so two exports
            // cannot choose the same name.
            var name = stem, suffix = 2
            while exts.contains(where: { FileManager.default.fileExists(atPath: url(name, $0).path) }) {
                name = "\(stem) (\(suffix))"
                suffix += 1
            }
            var written: [URL] = []
            func place(_ ext: String, _ write: (URL) throws -> Void) throws {
                // Two motion clips of one song may share an extension.
                var target = url(name, ext), index = 2
                while written.contains(target) { target = url("\(name)-\(index)", ext); index += 1 }
                try write(target)
                written.append(target)
            }
            for file in [audio].compactMap({ $0 }) + files { try place(file.pathExtension) { try FileManager.default.copyItem(at: file, to: $0) } }
            for (ext, text) in texts { try place(ext) { try Data(text.utf8).write(to: $0) } }
            return written
        }
    }

    func move(_ plans: [Move]) async throws {
        try await perform {
            var applied: [Move] = []
            do {
                for plan in plans {
                    let parent = plan.destination.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: plan.from, to: plan.destination)
                    applied.append(plan)
                }
            } catch {
                for plan in applied.reversed() {
                    try? FileManager.default.moveItem(at: plan.destination, to: plan.from)
                }
                throw AutomationFileOperationError.operationFailed(error.localizedDescription)
            }
        }
    }

    private func perform<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
