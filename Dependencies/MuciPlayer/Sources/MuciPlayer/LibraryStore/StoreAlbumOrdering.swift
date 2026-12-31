//
//  StoreAlbumOrdering.swift
//  kmgccc_player
//
//  Puts an album's songs in the catalog's order: after an import, from the
//  album editor, or again from the list of albums that could not be sorted.
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciMetadata

@MainActor
public struct StoreAlbumOrdering {
    let session: StoreLibrarySession
    var resolver = AlbumCatalogOrderResolver()

    public init(session: StoreLibrarySession) {
        self.session = session
    }

    init(session: StoreLibrarySession, resolver: AlbumCatalogOrderResolver) {
        self.session = session
        self.resolver = resolver
    }

    /// After an import: one-song albums, albums of a disc image and albums
    /// the listener sorted keep their order without a word.
    func organizeImported(_ albumID: String) async -> AlbumOrderingOutcome {
        guard let input = try? await session.read({ try $0.albumOrderingInput(albumID) }),
              input.tracks.count >= 2, !input.isDiscImage else { return .empty }
        return await organize(input, force: false, catalogAlbumID: nil)
    }

    /// The listener's request: the catalog's order replaces the album's,
    /// whatever its sort was. `catalogAlbumID` is the album picked by hand.
    public func organize(_ albumID: String, catalogAlbumID: String? = nil) async -> AlbumOrderingOutcome {
        guard let input = try? await session.read({ try $0.albumOrderingInput(albumID) }) else { return .empty }
        return await organize(input, force: true, catalogAlbumID: catalogAlbumID)
    }

    private func organize(_ input: AlbumOrderingInput, force: Bool, catalogAlbumID: String?) async -> AlbumOrderingOutcome {
        var outcome = AlbumOrderingOutcome()
        guard !LibraryNormalization.isUnknownAlbum(input.title) else { return outcome }
        let subject = AlbumOrderingSubject(input)
        func fail(_ reason: AlbumOrderingFailure.Reason, _ detail: String) {
            outcome.failures.append(AlbumOrderingFailure(albumID: subject.key, albumTitle: input.title, artist: subject.artist,
                                                         reason: reason, detail: detail))
        }
        guard subject.members.count >= 2 else {
            fail(.albumNotFound, "专辑内不足两首歌曲，未整理曲序")
            return outcome
        }
        switch await resolver.resolve(subject, force: force, catalogAlbumID: catalogAlbumID) {
        case .ignored:
            break
        case .failed(let failure):
            outcome.failures.append(failure)
        case .ordered(let order, let positions):
            outcome.updatedAlbumIDs.append(subject.key)
            if subject.customOrder == order, subject.sortKey == "custom", subject.catalogNumbers == positions { break }
            do {
                _ = try await session.write {
                    try await $0.setAlbumCatalogOrder(input.albumID, order: order.map(\.uuidString),
                                                      numbers: Dictionary(uniqueKeysWithValues: positions.map { ($0.key.uuidString, $0.value) }))
                }
                if session.browse?.selection == .album(input.albumID) {
                    await session.browse?.ordersChanged()
                }
                outcome.updatedAlbumCount = 1
                outcome.orderedTrackCount = order.count
            } catch {
                Log.error("[AlbumTrackOrdering] album order not written: \(error)", category: .library)
                outcome.updatedAlbumIDs.removeAll()
                fail(.writeFailed, "专辑曲序写入失败")
            }
        }
        return outcome
    }
}
