import CryptoKit
import Foundation
import ImageIO
import MuciInterface
import MuciLibraryStore
import MuciMetadata
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol
import UniformTypeIdentifiers

/// Covers of songs, artists, albums and playlists: what they have now, what
/// the providers offer, and the listener's own choice. Audio files keep
/// their tags.
@MainActor
final class AutomationArtworkHandler {
    private nonisolated static let maximumBytes = 16 * 1024 * 1024
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.artworkGet: try await self.get(call)
            case AutomationMethod.artworkSearch: try await self.search(call)
            case AutomationMethod.artworkApplyCandidate: try await self.applyCandidate(call)
            case AutomationMethod.artworkApply: try await self.apply(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    // MARK: Reading

    private func entities(_ call: AutomationCall) async throws -> [AutomationEntity] {
        let ids = try call.parameters.uuidArray("trackIDs"), single = try await call.entity()
        if let single {
            guard ids.isEmpty else { throw AutomationParameterError.invalidValue("trackIDs") }
            return [single]
        }
        guard !ids.isEmpty else { throw AutomationParameterError.missing("exactly one of trackID, trackIDs, artistID, albumKey or playlistID") }
        return try await call.records(ids).map(AutomationEntity.track)
    }

    private func get(_ call: AutomationCall) async throws -> AutomationArtworkGetResult {
        let entities = try await entities(call), isBatch = try !call.parameters.uuidArray("trackIDs").isEmpty
        return try await call.session.read { store in
            let artworks = try entities.map { entity in
                let artwork = entity.artwork, url = try artwork.flatMap { try store.artworkFileURL(hash: $0.hash) }
                return AutomationArtworkInfo(
                    targetType: entity.kind.rawValue, trackID: entity.trackID, artistID: entity.artistID, albumKey: entity.albumKey, playlistID: entity.playlistID,
                    available: artwork != nil, fileName: artwork.flatMap { AutomationLibraryQueries.fileName($0.hash, $0.ext) },
                    byteCount: (try? url?.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, sha256: artwork?.hash, revision: entity.token)
            }
            return AutomationArtworkGetResult(artworks: artworks, revision: isBatch ? try AutomationLibraryQueries.libraryRevision(store) : entities[0].token)
        }
    }

    // MARK: Candidates

    /// Enough to find a candidate's original image again: the copy sent to
    /// the client is small, and the originals are too large to keep.
    private struct Offer {
        var libraryID: UUID
        var target: (kind: LibraryRevision.Kind, id: UUID, albumKey: String?)
        var token: String
        var source: String
        var itemID: String?
        var imageURL: String?
        var expiresAt: Date
    }

    private var offers: [String: Offer] = [:]
    private var offerOrder: [String] = []

    private func searchCovers(for entity: AutomationEntity, limit: Int, in session: StoreLibrarySession) async throws -> [CoverCandidate] {
        switch entity {
        case .track(let track):
            await session.searchCovers(artist: track.artist, album: track.album, title: track.title,
                                       duration: track.durationMs > 0 ? Double(track.durationMs) / 1000 : nil, limit: limit)
        case .artist(let artist): await session.searchArtistCovers(artist.displayName, limit: limit)
        case .album(let album): await session.searchCovers(artist: album.artist, album: album.title, limit: limit)
        case .playlist: throw AutomationParameterError.invalidValue("playlistID")
        }
    }

    private func search(_ call: AutomationCall) async throws -> AutomationArtworkSearchResult {
        let limit = try call.parameters.integer("limit", default: 5)
        guard (1...5).contains(limit) else { throw AutomationParameterError.outOfRange("limit") }
        guard let entity = try await call.entity() else { throw AutomationParameterError.missing("exactly one of trackID, artistID or albumKey") }
        func text(_ value: String) -> String? { value.isEmpty ? nil : value }
        let (title, artist, album): (String?, String?, String?) = switch entity {
        case .track(let track): (track.title, text(track.artist), text(track.album))
        case .artist(let artist): (nil, artist.displayName, nil)
        case .album(let album): (nil, text(album.artist), album.title)
        case .playlist: (nil, nil, nil)
        }
        let found = try await searchCovers(for: entity, limit: limit, in: call.session), library = call.libraryID
        let candidates = try await offMain {
            found.map { Self.candidate($0, for: entity, library, title, artist, album) }.sorted { left, right in
                let quality = (left.matchQuality ?? 0, right.matchQuality ?? 0)
                if quality.0 != quality.1 { return quality.0 > quality.1 }
                return left.resolution != right.resolution ? left.resolution > right.resolution : left.id < right.id
            }
        }
        for candidate in candidates { remember(candidate, for: entity, library) }
        return AutomationArtworkSearchResult(
            targetType: entity.kind.rawValue, trackID: entity.trackID, artistID: entity.artistID, albumKey: entity.albumKey,
            queryTitle: title, queryArtist: artist, queryAlbum: album, candidates: candidates,
            message: candidates.isEmpty ? "No artwork candidates were returned by the configured providers."
                : "Candidates are ordered by matchQuality, then resolution. Each candidateID is bound to this Library and target; use it with artwork.applyCandidate.")
    }

    private func remember(_ candidate: AutomationArtworkCandidate, for entity: AutomationEntity, _ library: UUID) {
        guard let id = candidate.candidateID else { return }
        offers[id] = Offer(libraryID: library, target: (entity.kind, entity.id, entity.albumKey), token: entity.token, source: candidate.source,
                           itemID: candidate.sourceItemID, imageURL: candidate.imageURL, expiresAt: Date().addingTimeInterval(15 * 60))
        offerOrder.removeAll { $0 == id }
        offerOrder.append(id)
        while offerOrder.count > 64 { offers[offerOrder.removeFirst()] = nil }
    }

    private func applyCandidate(_ call: AutomationCall) async throws -> AutomationArtworkMutationResult {
        let id = try call.parameters.string("candidateID", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
        let details = AutomationJSONValue.object(["candidateID": .string(id)])
        offerOrder.removeAll { key in
            guard let offer = offers[key], offer.expiresAt <= Date() else { return false }
            offers[key] = nil
            return true
        }
        guard let offer = offers[id], offer.libraryID == call.libraryID else {
            throw AutomationFailure(.invalidRequest, "The artwork candidate is unknown, expired, or belongs to another Library. Search artwork again to obtain a current candidate ID.",
                                    details: details)
        }
        try call.expect(try call.parameters.string("expectedRevision"), is: offer.token,
                        message: "The supplied revision does not match the revision captured when this artwork candidate was searched.")
        let dryRun = try call.dryRun()
        let target: [String: AutomationJSONValue] = switch offer.target.kind {
        case .artist: ["artistID": .string(offer.target.id.uuidString)]
        case .album: ["albumKey": .string(offer.target.albumKey ?? "")]
        default: ["trackID": .string(offer.target.id.uuidString)]
        }
        let named = AutomationCall(request: call.request, appSession: call.appSession, session: call.session, parameters: AutomationParameters(values: target),
                                   grantedScopes: call.grantedScopes)
        guard let entity = try await named.entity() else { throw AutomationParameterError.missingResource("candidateID") }
        guard entity.token == offer.token else { return result([entity], .init(conflicted: [entity.id]), input: "candidate", dryRun: dryRun) }
        guard !dryRun else { return result([entity], .init(updated: [entity.id]), input: "candidate", dryRun: true) }
        guard let data = try await original(offer, for: entity, in: call.session) else {
            throw AutomationFailure(.internalError, "The original artwork for this candidate is unavailable. Search artwork again and retry.", retryable: true, details: details)
        }
        return result([entity], try await write(data, to: [entity], in: call.session), input: "candidate", dryRun: false)
    }

    /// The provider's full image.
    private func original(_ offer: Offer, for entity: AutomationEntity, in session: StoreLibrarySession) async throws -> Data? {
        let found = try await searchCovers(for: entity, limit: 5, in: session)
        if let item = offer.itemID, !item.isEmpty,
           let match = found.first(where: { $0.sourceItemId == item && Self.sourceName($0.source) == offer.source }) { return match.imageData }
        guard let url = offer.imageURL.flatMap(URL.init(string:)) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request), ((response as? HTTPURLResponse)?.statusCode ?? 500) < 400 else { return nil }
        return try await offMain { Self.image(data) }
    }

    // MARK: Choosing

    private enum Input {
        case clear, generate, base64(String), path(String), picker

        var name: String {
            switch self {
            case .clear: "clear"
            case .generate: "generate"
            case .base64: "imageBase64"
            case .path: "imagePath"
            case .picker: "picker"
            }
        }
    }

    private func input(_ call: AutomationCall) throws -> Input {
        func text(_ key: String) throws -> String? {
            guard let text = try call.parameters.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            guard !text.isEmpty else { throw AutomationParameterError.invalidValue(key) }
            return text
        }
        let path = try text("imagePath"), base64 = try text("imageBase64")
        if try call.parameters.boolean("clear", default: false) {
            guard path == nil, base64 == nil else { throw AutomationParameterError.invalidValue("clear") }
            return .clear
        }
        if try call.parameters.boolean("generate", default: false) {
            guard path == nil, base64 == nil else { throw AutomationParameterError.invalidValue("generate") }
            return .generate
        }
        guard path == nil || base64 == nil else { throw AutomationParameterError.invalidValue("imagePath/imageBase64") }
        return base64.map(Input.base64) ?? path.map(Input.path) ?? .picker
    }

    private nonisolated static func image(_ data: Data?) -> Data? {
        data.flatMap { $0.count <= maximumBytes && ArtworkDataNormalizer.isDecodableImage($0) ? $0 : nil }
    }

    private nonisolated static func decoded(_ base64: String) throws -> Data {
        let body = base64.hasPrefix("data:") ? base64.split(separator: ",", maxSplits: 1).last.map(String.init) ?? "" : base64
        guard let data = image(Data(base64Encoded: body)) else { throw AutomationParameterError.invalidValue("imageBase64") }
        return data
    }

    /// The image the client named, or the one its listener picks.
    private func data(_ input: Input) async throws -> Data? {
        var path: String?
        switch input {
        case .clear, .generate: return nil
        case .base64(let text): return try await offMain { try Self.decoded(text) }
        case .picker: break
        case .path(let text):
            let expanded = AutomationInteraction.expandPath(text)
            if let data = try await offMain({ Self.image(try? Data(contentsOf: URL(fileURLWithPath: expanded))) }) { return data }
            path = expanded
        }
        guard let url = try await AutomationInteraction.requestArtworkURL(requestedPath: path) else { throw AutomationFailure.interactionCancelled }
        let data = try await offMain {
            let isScoped = url.startAccessingSecurityScopedResource()
            defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
            return Self.image(try? Data(contentsOf: url))
        }
        guard let data else { throw AutomationParameterError.invalidValue("imagePath") }
        return data
    }

    private func apply(_ call: AutomationCall) async throws -> AutomationArtworkMutationResult {
        let parameters = call.parameters, entities = try await entities(call), input = try input(call), dryRun = try call.dryRun()
        let isBatch = try !parameters.uuidArray("trackIDs").isEmpty
        var expected: [UUID: String] = [:]
        if isBatch {
            expected = try AutomationLibraryQueries.revisions(parameters.object("expectedRevisions"))
        } else {
            guard try parameters.object("expectedRevisions") == nil else { throw AutomationParameterError.invalidValue("expectedRevisions") }
            expected[entities[0].id] = try parameters.string("expectedRevision")
        }
        var early = AutomationWriteOutcome(), open: [AutomationEntity] = []
        for entity in entities {
            if let token = expected[entity.id], token != entity.token { early.conflicted.append(entity.id) } else { open.append(entity) }
        }
        if case .generate = input {
            guard case .playlist(let playlist)? = entities.first else { throw AutomationParameterError.invalidValue("generate") }
            guard !dryRun, !open.isEmpty else { return result(entities, .init(updated: open.map(\.id), conflicted: early.conflicted), input: input.name, dryRun: dryRun) }
            guard try await StoreDerivedArtwork.drawCover(of: playlist.id, in: call.session, variation: Int.random(in: 0...Int.max)) else {
                throw AutomationFailure(.invalidRequest, "The Playlist has no Track cover to draw from.")
            }
            return result(entities, .init(updated: open.map(\.id)), input: input.name, dryRun: false)
        }
        if case .clear = input {
            early.skipped = open.filter { !Self.canClear($0) }.map(\.id)
            open.removeAll { !Self.canClear($0) }
        }
        if dryRun {
            if case .base64(let text) = input { _ = try await offMain { try Self.decoded(text) } }
            return result(entities, .init(updated: open.map(\.id), skipped: early.skipped, conflicted: early.conflicted), input: input.name, dryRun: true, isBatch: isBatch)
        }
        guard !open.isEmpty else { return result(entities, early, input: input.name, dryRun: false, isBatch: isBatch) }
        let isLarge = isBatch && entities.count >= 10
        if isLarge {
            guard try parameters.boolean("confirm", default: false) else {
                throw AutomationFailure.confirmationRequired("批量应用封面需要 confirm=true，并由播放器在前台确认。", details: .object([
                    "operation": .string(AutomationMethod.artworkApply), "trackCount": .number(Double(entities.count)), "threshold": .number(10),
                    "requiresForegroundConfirmation": .boolean(true),
                ]))
            }
            if !AutomationBatchExecutionContext.aggregateConfirmationApproved {
                var isClearing = false
                if case .clear = input { isClearing = true }
                try await call.confirmed(title: isClearing ? "清除 \(entities.count) 首歌曲的封面？" : "为 \(entities.count) 首歌曲更换封面？",
                                         text: "修改会写入资料库，音频文件和其中的标签保持原样。")
            }
        }
        var outcome = try await write(try await data(input), to: open, in: call.session)
        outcome.skipped += early.skipped
        outcome.conflicted += early.conflicted
        return result(entities, outcome, input: input.name, dryRun: false, confirmed: isLarge, isBatch: isBatch)
    }

    /// A playlist's own choice can be taken back; the cover drawn for it stays.
    private static func canClear(_ entity: AutomationEntity) -> Bool {
        if case .playlist(let playlist) = entity { return playlist.artworkMode == "custom" }
        return entity.artwork != nil
    }

    /// Gives every target the image, or none. A song keeps its cover when the
    /// new one is no larger: a provider's smaller image must not replace it.
    private func write(_ data: Data?, to entities: [AutomationEntity], in session: StoreLibrarySession) async throws -> AutomationWriteOutcome {
        var outcome = AutomationWriteOutcome(), open = entities
        if let data {
            let smaller = try await session.read { store in
                let size = ArtworkDataNormalizer.maxPixelSize(of: data)
                return try Set(entities.filter { entity in
                    guard case .track = entity, let size, let hash = entity.artwork?.hash, let url = try store.artworkFileURL(hash: hash),
                          let current = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
                    return ArtworkDataNormalizer.maxPixelSize(of: current).map { size <= $0 } ?? false
                }.map(\.id))
            }
            outcome.skipped = entities.map(\.id).filter(smaller.contains)
            open.removeAll { smaller.contains($0.id) }
        }
        guard !open.isEmpty else { return outcome }
        let hash = try await session.read { store in try data.map { try store.storeArtwork(data: $0, ext: TrackEditValues.imageExtension($0)) } }
        let tracks = open.compactMap { entity in if case .track(let track) = entity { track } else { nil } }
        if !tracks.isEmpty {
            let written = try await session.applyTrackEdit(TrackEdit(artwork: .some(hash)), to: tracks)
            outcome.updated += written.updated
            outcome.conflicted += written.conflicted
        }
        for entity in open where entity.kind != .track {
            let revision = entity.revision, owner = entity.owner, drops = hash == nil && entity.kind == .playlist
            do {
                try await session.write { store in
                    _ = try await store.expecting([revision]) {
                        if drops { try await store.resetArtwork(owner) } else { try await store.setArtwork(owner, hash: hash, source: .user(at: LibraryStore.nowMs())) }
                    }
                }
                outcome.updated.append(entity.id)
            } catch CommandError.changed {
                outcome.conflicted.append(entity.id)
            }
        }
        return outcome
    }

    private func result(_ entities: [AutomationEntity], _ outcome: AutomationWriteOutcome, input: String, dryRun: Bool, confirmed: Bool = false,
                        isBatch: Bool = false) -> AutomationArtworkMutationResult {
        let target = isBatch ? nil : entities.first, kind = entities.first?.kind ?? .track
        func only(_ wanted: LibraryRevision.Kind, _ ids: [UUID]) -> [UUID] { kind == wanted ? ids : [] }
        let message = if !outcome.conflicted.isEmpty {
            isBatch ? "Some Tracks changed after the query and were left untouched." : "The target changed after it was queried; nothing was written."
        } else if outcome.updated.isEmpty {
            input == "clear" ? "The target has no artwork to clear." : "The present artwork is at least as large; it was kept."
        } else if dryRun {
            "Preview only. App-owned artwork will be replaced or cleared; original audio-file tags will not be changed. Batches of 10 or more require confirm=true and foreground confirmation."
        } else {
            "App-owned artwork updated; original audio-file tags were not changed."
        }
        return AutomationArtworkMutationResult(
            targetType: target?.kind.rawValue, trackID: target?.trackID, artistID: target?.artistID, albumKey: target?.albumKey, playlistID: target?.playlistID,
            applied: !dryRun && !outcome.updated.isEmpty, dryRun: dryRun, confirmed: confirmed, input: input,
            updatedTrackIDs: only(.track, outcome.updated), skippedTrackIDs: only(.track, outcome.skipped), conflictedTrackIDs: only(.track, outcome.conflicted),
            updatedArtistIDs: only(.artist, outcome.updated), skippedArtistIDs: only(.artist, outcome.skipped), conflictedArtistIDs: only(.artist, outcome.conflicted),
            updatedAlbumIDs: only(.album, outcome.updated), skippedAlbumIDs: only(.album, outcome.skipped), conflictedAlbumIDs: only(.album, outcome.conflicted),
            updatedPlaylistIDs: only(.playlist, outcome.updated), skippedPlaylistIDs: only(.playlist, outcome.skipped),
            conflictedPlaylistIDs: only(.playlist, outcome.conflicted), message: message)
    }

    // MARK: What a client sees of a candidate

    private nonisolated static func candidate(_ found: CoverCandidate, for entity: AutomationEntity, _ library: UUID, _ title: String?, _ artist: String?,
                                              _ album: String?) -> AutomationArtworkCandidate {
        func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let identity = [library.uuidString, entity.kind.rawValue, entity.key, sourceName(found.source), found.sourceItemId ?? "", digest(found.imageData)]
        let preview = preview(found.imageData)
        return AutomationArtworkCandidate(
            candidateID: "art-v1-" + digest(Data(identity.joined(separator: "\n").utf8)), source: sourceName(found.source), sourceItemID: found.sourceItemId,
            imageBase64: preview.base64EncodedString(), imageMIMEType: mimeType(preview), byteCount: preview.count,
            originalByteCount: preview == found.imageData ? nil : found.imageData.count, width: found.width, height: found.height, resolution: found.resolution,
            confidence: found.confidence,
            matchQuality: AutomationArtworkQualityEvaluator.score(
                queryTitle: title, queryArtist: artist, queryAlbum: album, candidateTitle: found.matchedTitle, candidateArtist: found.matchedArtist,
                candidateAlbum: found.matchedAlbum, width: found.width, height: found.height),
            matchedTitle: found.matchedTitle, matchedArtist: found.matchedArtist, matchedAlbum: found.matchedAlbum, imageURL: found.imageURL)
    }

    /// A response frame holds 1 MiB, and a provider's image can be larger
    /// than that alone, so candidates carry a small copy.
    private nonisolated static func preview(_ data: Data) -> Data {
        let limit = 100_000
        guard data.count > limit, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return data }
        var pixels = 640, quality = 0.82, best: Data?
        for _ in 0..<5 {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: pixels]
            let output = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { break }
            best = output as Data
            if output.length <= limit { break }
            pixels = max(256, pixels * 3 / 4)
            quality *= 0.78
        }
        return best ?? data
    }

    private nonisolated static func sourceName(_ source: CoverSource) -> String {
        switch source {
        case .sacad: "sacad"
        case .netease: "netease"
        case .qqmusic: "qqmusic"
        case .appleMusic: "appleMusic"
        }
    }

    private nonisolated static func mimeType(_ data: Data) -> String? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String)?.preferredMIMEType }
    }
}
