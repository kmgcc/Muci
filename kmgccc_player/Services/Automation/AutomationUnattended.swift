import Foundation
import OSLog

/// Development scaffold that lets scripts drive the automation surface without
/// a person at the keyboard: App-owned pickers resolve to the path the caller
/// passed, and foreground confirmations are answered yes.
///
/// Active when `KMGCCC_AUTOMATION_UNATTENDED=1` was set and either:
/// - the bundle is the development identity (`kmgccc.player.dev`, “Muci Dev”),
///   so the daily App can never enter this mode; or
/// - the process is an XCTest host (the test scheme runs the App's own binary)
///   which enabled the variable for its unattended confirmation tests.
///
/// Every decision it takes is logged in the `automation` category.
enum AutomationUnattended {
    nonisolated static let developmentBundleIdentifier = "kmgccc.player.dev"

    nonisolated static let isActive: Bool = {
        guard ProcessInfo.processInfo.environment["KMGCCC_AUTOMATION_UNATTENDED"] == "1" else { return false }
        if Bundle.main.bundleIdentifier == developmentBundleIdentifier { return true }
        // The XCTest scheme builds the App itself, so its host carries the
        // regular bundle identifier. AutomationLibraryTests turns the variable
        // on before first use to exercise the confirmed paths unattended.
        // Only a process that already has XCTest loaded can take this branch;
        // the shipped App never does.
        return NSClassFromString("XCTestCase") != nil
    }()

    private nonisolated static let logger = Logger(subsystem: "kmg.myplayer2", category: "automation")

    nonisolated static func note(_ message: String) {
        logger.notice("[Unattended] \(message, privacy: .public)")
    }

    /// Resolves a picker request to the caller's path. Returns nil (treated as
    /// a cancelled picker) when no path was given or it does not fit.
    nonisolated static func resolve(
        requestedPath: String?,
        expectDirectory: Bool,
        createIfMissing: Bool,
        purpose: String
    ) -> URL? {
        guard let requestedPath, !requestedPath.isEmpty else {
            note("\(purpose): no path given, treated as cancelled")
            return nil
        }
        let url = URL(fileURLWithPath: requestedPath).standardizedFileURL
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if !exists, expectDirectory, createIfMissing {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                note("\(purpose): created \(url.path)")
                return url
            } catch {
                note("\(purpose): could not create \(url.path): \(error.localizedDescription)")
                return nil
            }
        }
        guard exists, isDirectory.boolValue == expectDirectory else {
            note("\(purpose): \(url.path) is missing or not a \(expectDirectory ? "folder" : "file"), treated as cancelled")
            return nil
        }
        note("\(purpose): selected \(url.path)")
        return url
    }

    /// Exports have no path parameter; they go to a fresh folder under the
    /// development identity's Application Support.
    nonisolated static func exportDirectory() -> URL? {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(developmentBundleIdentifier, isDirectory: true)
            .appendingPathComponent("Automation/Exports/\(stamp)", isDirectory: true)
        return resolve(requestedPath: base.path, expectDirectory: true, createIfMissing: true, purpose: "export")
    }
}
