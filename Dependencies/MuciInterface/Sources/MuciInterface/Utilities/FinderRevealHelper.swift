//
//  FinderRevealHelper.swift
//  kmgccc_player
//

import AppKit

/// Shared "reveal in Finder" validation for settings, the folder view and the
/// duplicate review (spec 18.1: validate the resolved path before opening).
public nonisolated enum FinderRevealHelper {
    /// Resolves `path` (optionally through its bookmark data first), checks
    /// existence, and asks Finder to select it. Returns `false` when the
    /// target no longer resolves so callers can show gentle feedback instead
    /// of opening a stale location.
    @discardableResult
    public static func reveal(path: String, bookmarkData: Data? = nil) -> Bool {
        guard let url = resolvedURL(path: path, bookmarkData: bookmarkData) else { return false }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return true
    }

    static func fileExists(atPath path: String) -> Bool {
        resolvedURL(path: path, bookmarkData: nil) != nil
    }

    private static func resolvedURL(path: String, bookmarkData: Data?) -> URL? {
        var candidate = path
        if let bookmarkData, !bookmarkData.isEmpty {
            var bookmarkDataIsStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &bookmarkDataIsStale
            ) {
                candidate = resolved.path
            }
        }
        let standardized = URL(fileURLWithPath: candidate).standardizedFileURL.path
        guard !standardized.isEmpty, FileManager.default.fileExists(atPath: standardized) else {
            return nil
        }
        return URL(fileURLWithPath: standardized)
    }
}
