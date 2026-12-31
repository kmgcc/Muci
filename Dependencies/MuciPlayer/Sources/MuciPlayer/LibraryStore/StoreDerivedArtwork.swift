//
//  StoreDerivedArtwork.swift
//  kmgccc_player
//
//  What is derived from covers while the app is idle (design §6.2): list
//  thumbnails, accent colours, and the covers of playlists without one.
//

import AppKit
import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciTheme

/// An image's colours as `artwork_color` keeps them.
nonisolated struct StoredArtworkColors: Codable, Equatable, Sendable {
    static let version = 1

    var version = Self.version
    /// sRGB, 0 to 1. nil: the image gives none.
    var accent: [Double]?

    init(accent color: NSColor?) {
        guard let color = color?.usingColorSpace(.sRGB) else { return }
        accent = [color.redComponent, color.greenComponent, color.blueComponent].map { (Double($0) * 10_000).rounded() / 10_000 }
    }

    var color: NSColor? {
        guard let accent, accent.count == 3 else { return nil }
        return NSColor(srgbRed: accent[0], green: accent[1], blue: accent[2], alpha: 1)
    }

    static func decode(_ json: String) -> StoredArtworkColors? {
        (try? JSONDecoder().decode(StoredArtworkColors.self, from: Data(json.utf8))).flatMap { $0.version == version ? $0 : nil }
    }
}

@MainActor
public final class StoreDerivedArtwork {
    public private(set) var thumbnails: StoreWorkSource!
    public private(set) var colors: StoreWorkSource!
    public private(set) var covers: StoreWorkSource!
    private let session: StoreLibrarySession
    /// Images and playlists that gave nothing in this session.
    private var skipped: [String: Set<String>] = [:]

    init(session: StoreLibrarySession, libraryID: UUID, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler) {
        self.session = session
        func source(_ name: String, _ domain: BackgroundWorkDomain, unitSize: Int, follows: @escaping @MainActor (LibraryChangeBatch) -> Bool,
                    load: @escaping @Sendable (LibraryStore, Int) throws -> Backlog<String>,
                    work: @escaping @MainActor (StoreDerivedArtwork, [String], BackgroundWorkContext) async throws -> Set<String>) -> StoreWorkSource {
            StoreWorkSource(.init(
                name: name, domain: domain, resources: [.compute, .disk],
                load: { [weak self] in try await self?.backlog(name, load) ?? Backlog() },
                follows: follows, unitSize: unitSize,
                work: { [weak self] items, _, context in
                    guard let self else { return .cancelled }
                    do {
                        let done = try await work(self, items, context)
                        self.skipped[name, default: []].formUnion(Set(items).subtracting(done))
                        return .completed
                    } catch {
                        if Task.isCancelled || context.isCancelled || error is CancellationError || error is StoreLibrarySessionError { return .cancelled }
                        Log.error("[StoreWork] \(name): \(error)", category: .library)
                        self.skipped[name, default: []].formUnion(items)
                        return .completed
                    }
                }), libraryID: libraryID, owner: owner, scheduler: scheduler)
        }
        let variant = session.thumbnails?.variant ?? ""
        thumbnails = source("thumbnails", .pageThumbnails, unitSize: 12, follows: { !$0.resources.isEmpty },
                            load: { try $0.thumbnailBacklog(variant: variant, limit: $1) }, work: { try await $0.makeThumbnails($1, $2) })
        colors = source("artwork-colors", .artworkColors, unitSize: 24, follows: { !$0.resources.isEmpty },
                        load: { try $0.artworkColorBacklog(version: StoredArtworkColors.version, limit: $1) }, work: { try await $0.readColors($1, $2) })
        covers = source("playlist-covers", .missingArtwork, unitSize: 1,
                        follows: { !$0.playlists.isEmpty || !$0.playlistEntries.isEmpty || !$0.resources.isEmpty },
                        load: { store, _ in
                            let ids = try store.playlistsWithoutCover()
                            return Backlog(items: ids, remaining: ids.count)
                        }, work: { try await $0.drawCovers($1, $2) })
    }

    var sources: [StoreWorkSource] { [thumbnails, colors, covers] }

    private func backlog(_ name: String, _ load: @escaping @Sendable (LibraryStore, Int) throws -> Backlog<String>) async throws -> Backlog<String> {
        let skipped = self.skipped[name] ?? []
        var backlog = try await session.read { try load($0, 96 + skipped.count) }
        let left = backlog.items.filter { !skipped.contains($0) }
        backlog.remaining = max(0, backlog.remaining - (backlog.items.count - left.count))
        backlog.items = left
        return backlog
    }

    private func makeThumbnails(_ hashes: [String], _ context: BackgroundWorkContext) async throws -> Set<String> {
        guard let thumbnails = session.thumbnails else { throw CancellationError() }
        var made: Set<String> = []
        for start in stride(from: 0, to: hashes.count, by: 4) {
            try await context.checkpoint()
            made.formUnion(await thumbnails.images(for: Array(hashes[start..<min(start + 4, hashes.count)])).keys)
        }
        await thumbnails.flush()
        return made
    }

    private func readColors(_ hashes: [String], _ context: BackgroundWorkContext) async throws -> Set<String> {
        guard let thumbnails = session.thumbnails else { throw CancellationError() }
        try await context.checkpoint()
        let images = await thumbnails.images(for: hashes).compactMapValues { $0.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        let colors = try await Task.detached(priority: context.taskPriority) { () throws -> [String: String] in
            var colors: [String: String] = [:]
            for (hash, image) in images {
                try await context.checkpoint()
                let accent = ArtworkAssetStore.rowAccentColor(fromThumbnail: NSImage(cgImage: image, size: .zero))
                colors[hash] = String(decoding: try JSONEncoder().encode(StoredArtworkColors(accent: accent)), as: UTF8.self)
            }
            return colors
        }.value
        try await session.read { try $0.recordArtworkColors(colors) }
        return Set(colors.keys)
    }

    private func drawCovers(_ ids: [String], _ context: BackgroundWorkContext) async throws -> Set<String> {
        var drawn: Set<String> = []
        for id in ids {
            try await context.checkpoint()
            if try await Self.drawCover(of: id, in: session, variation: nil, priority: context.taskPriority) { drawn.insert(id) }
        }
        return drawn
    }

    /// Draws a playlist's cover from its songs' colours. `variation`: the
    /// listener asked for another one.
    @discardableResult
    public static func drawCover(of id: String, in session: StoreLibrarySession, variation: Int?, priority: TaskPriority = .userInitiated) async throws -> Bool {
        guard let playlist = UUID(uuidString: id) else { return false }
        let covers = try await session.read { store in
            try store.playlistTrackArtwork(id).compactMap { item in
                UUID(uuidString: item.trackID).map { PlaylistArtworkSnapshot(id: $0, artworkData: nil, artworkFileURL: item.file.url) }
            }
        }
        guard let image = await PlaylistArtworkGenerator.shared.generateArtwork(
            playlistID: playlist, snapshots: covers, variationSeed: variation, priority: priority) else { return false }
        guard let data = await Task.detached(priority: priority, operation: { image.pngData() }).value else { return false }
        try Task.checkCancellation()
        let signature = MusicEnrichmentStore.digest(covers.map(\.id.uuidString).sorted().joined(separator: ","))
        let hash = try await session.read { try $0.storeArtwork(data: data, ext: "png") }
        return try await session.write {
            try await $0.setGeneratedPlaylistArtwork(id, hash: hash, signature: signature, replacing: variation != nil)
        } != nil
    }
}
