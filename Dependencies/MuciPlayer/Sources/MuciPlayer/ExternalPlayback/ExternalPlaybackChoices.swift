//
//  ExternalPlaybackChoices.swift
//  kmgccc_player
//
//  What the user corrected or picked for songs played from other apps. It
//  belongs to the App, not to a library: switching libraries keeps it, and
//  clearing caches does not touch it (design §2.3).
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciModels

@MainActor
public final class ExternalPlaybackChoices {
    private enum Keys {
        /// Where older versions kept overrides; an older build still reads it.
        nonisolated static let overrides = "externalPlayback.matchOverrides.v1"
        nonisolated static let imported = "externalPlayback.matchOverrides.v1.imported"
    }

    /// `Global` beside the list of libraries.
    public nonisolated static var defaultRootURL: URL {
        LibraryManager.defaultRegistryURL.deletingLastPathComponent().appendingPathComponent("Global", isDirectory: true)
    }

    /// Nil: choices last as long as the App runs.
    nonisolated let rootURL: URL?
    private let defaults: UserDefaults
    /// Open once `load()` finished.
    private(set) var store: GlobalStore?
    private var overrides: [String: ExternalPlaybackMatchOverride] = [:]
    private var artwork: [String: URL] = [:]
    private var loading: Task<Void, Never>?

    public init(rootURL: URL? = nil, defaults: UserDefaults = .standard) {
        self.rootURL = rootURL
        self.defaults = defaults
    }

    /// Opens the store, once.
    func load() async {
        if loading == nil { loading = Task { await open() } }
        await loading?.value
    }

    private func open() async {
        guard let rootURL else { return }
        let before25 = defaults.bool(forKey: Keys.imported) ? nil : defaults.data(forKey: Keys.overrides)
        do {
            store = try await offMain {
                let store = try GlobalStore(rootURL: rootURL)
                if let before25 { try store.importOverrides(Self.overrides(before25)) }
                _ = try? store.collectGarbage()
                return store
            }
            defaults.set(true, forKey: Keys.imported)
            await reload()
        } catch {
            Log.error("[ExternalPlayback] choices not opened: \(error)", category: .library)
        }
    }

    /// Reads again what something else wrote, such as a migration.
    func reload() async {
        guard let store else { return }
        do {
            let (stored, files) = try await offMain { (try store.overrides(), try store.artworkChoices()) }
            overrides = stored.mapValues(ExternalPlaybackMatchOverride.init)
            artwork = files
        } catch {
            Log.error("[ExternalPlayback] choices not read: \(error)", category: .library)
        }
    }

    private nonisolated static func overrides(_ data: Data) -> [String: ExternalOverride] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode([String: ExternalPlaybackMatchOverride].self, from: data) else {
            Log.error("[ExternalPlayback] overrides of older versions are unreadable", category: .library)
            return [:]
        }
        return stored.mapValues(\.stored)
    }

    // MARK: Overrides

    func override(for key: String) -> ExternalPlaybackMatchOverride? { overrides[key] }

    /// False when it could not be kept; it applies until the App quits.
    func save(_ override: ExternalPlaybackMatchOverride, for item: ExternalItem) -> Bool {
        overrides[item.key] = override.isEmpty ? nil : override
        return write { try $0.saveOverride(override.stored, for: item) }
    }

    /// Takes back every correction and the picture of one song.
    func forget(_ key: String) {
        overrides[key] = nil
        artwork[key] = nil
        _ = write { try $0.forget(key) }
    }

    // MARK: Artwork

    func artwork(for key: String) -> Data? { artwork[key].flatMap { try? Data(contentsOf: $0) } }

    func chooseArtwork(_ data: Data, for item: ExternalItem) -> Bool {
        write { artwork[item.key] = try $0.chooseArtwork(data, ext: TrackEditValues.imageExtension(data), for: item) }
    }

    func clearArtwork(forKey key: String) -> Bool {
        guard let store else {
            if rootURL == nil {
                artwork[key] = nil
                return true
            }
            return false
        }
        let now = LibraryStore.nowMs()
        let done = DispatchSemaphore(value: 0)
        let result = ArtworkClearResult()
        // GlobalStore has no synchronous public clearArtwork/setArtwork helper;
        // block briefly on its non-main-actor database writer (matching StorePlaybackHistory.appendAndWait).
        Task.detached {
            do {
                try await store.upsertItem(ExternalItem(key: key, lastSeenAt: now))
                try await store.setArtwork(key: key, hash: nil, source: .user(at: now))
                result.succeeded = true
            } catch {
                Log.error("[ExternalPlayback] artwork clear not saved: \(error)", category: .library)
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + 2) == .success else {
            Log.error("[ExternalPlayback] artwork clear timed out", category: .library)
            return false
        }
        if result.succeeded { artwork[key] = nil }
        return result.succeeded
    }

    private func write(_ body: (GlobalStore) throws -> Void) -> Bool {
        guard let store else { return rootURL == nil }
        do {
            try body(store)
            return true
        } catch {
            Log.error("[ExternalPlayback] choice not saved: \(error)", category: .library)
            return false
        }
    }
}

extension ExternalPlaybackMatchOverride {
    /// Lyrics typed or imported by the user, as opposed to a provider's.
    nonisolated private static let ownLyrics = "manualOverride"

    nonisolated init(_ stored: ExternalOverride) {
        self.init(title: stored.title, artist: stored.artist, album: stored.album, manuallySelectedLyrics: stored.lyrics,
                  manuallySelectedLyricsSource: stored.lyrics == nil ? nil : stored.lyricsProvider ?? Self.ownLyrics,
                  lyricsTimeOffsetMs: stored.lyricsTimeOffsetMs, updatedAt: Date(timeIntervalSince1970: Double(stored.updatedAt) / 1000))
    }

    nonisolated var stored: ExternalOverride {
        ExternalOverride(title: title, artist: artist, album: album, lyrics: manuallySelectedLyrics,
                         lyricsProvider: manuallySelectedLyricsSource == Self.ownLyrics ? nil : manuallySelectedLyricsSource,
                         lyricsTimeOffsetMs: lyricsTimeOffsetMs, updatedAt: Int64((updatedAt.timeIntervalSince1970 * 1000).rounded()))
    }
}

private nonisolated final class ArtworkClearResult: @unchecked Sendable {
    var succeeded = false
}
