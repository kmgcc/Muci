import Foundation
import Testing
@testable import MusicSources
@testable import PluginKit

/// Offers lyrics and nothing else: no library, no server, no sign-in.
private struct LyricsOnlyPlugin: MuciPlugin {
    var descriptor = PluginDescriptor(id: "test.lyrics", name: "Lyrics", version: "1")
    var answer: @Sendable (LyricsQuery) async throws -> SourceLyrics?

    struct Lyrics: LyricsProviding {
        var answer: @Sendable (LyricsQuery) async throws -> SourceLyrics?
        func lyrics(for song: LyricsQuery) async throws -> SourceLyrics? { try await answer(song) }
    }
    func capabilities(using host: any PluginHost) -> PluginCapabilities {
        var offered = PluginCapabilities()
        offered.lyrics = Lyrics(answer: answer)
        return offered
    }
}

private struct NoHost: PluginHost {
    let account = ""
    func send(_ request: PluginRequest) async throws -> PluginResponse { throw SourceError.setup("no connection") }
}

@Suite struct PluginKitTests {
    private let song = LyricsQuery(title: "Song", artist: "Singer")

    private func instance(_ answer: @escaping @Sendable (LyricsQuery) async throws -> SourceLyrics?) throws -> PluginInstance {
        try PluginInstance(LyricsOnlyPlugin(answer: answer), host: NoHost())
    }

    private func lyrics(from plugin: PluginInstance, timeout: Duration = .seconds(30)) async throws -> SourceLyrics? {
        let song = song
        return try await plugin.run(.lyrics, with: \.lyrics, timeout: timeout) { try await $0.lyrics(for: song) }
    }

    @Test func aPluginMayOfferLyricsAlone() async throws {
        let plugin = try instance { SourceLyrics(lines: [.init(start: 0, text: $0.title)]) }
        #expect(try await plugin.connect() == nil)
        #expect(plugin.status(of: .lyrics).availability == .unknown)
        let lyrics = try await lyrics(from: plugin)
        #expect(lyrics?.lines.map(\.text) == ["Song"])
        #expect(plugin.status(of: .lyrics).isAvailable)

        let browse = plugin.status(of: .browse)
        #expect(browse.availability == .unavailable && browse.reasons.map(\.layer) == [.plugin])
        await #expect(throws: SourceError.notOffered(.browse)) {
            try await plugin.run(.browse, with: \.catalog) { try await $0.tracks(matching: nil, from: 0).items.count }
        }
    }

    @Test func aSongWithoutLyricsIsNotAMissingAbility() async throws {
        let plugin = try instance { _ in nil }
        let lyrics = try await lyrics(from: plugin)
        #expect(lyrics == nil)
        #expect(plugin.status(of: .lyrics).isAvailable)
    }

    @Test func stoppingEndsWhatIsUnderWay() async throws {
        let plugin = try instance { _ in try await Task.sleep(for: .seconds(60)); return nil }
        let call = Task { try await lyrics(from: plugin) }
        try await Task.sleep(for: .milliseconds(50))
        plugin.stop()
        await #expect(throws: SourceError.stopped) { try await call.value }
        await #expect(throws: SourceError.stopped) { try await lyrics(from: plugin) }
        #expect(plugin.status(of: .lyrics).reasons.first?.remedies == [.enablePlugin])
        plugin.start()
        #expect(plugin.status(of: .lyrics).availability == .unknown)
    }

    @Test func aTimeoutIsNotTakenForMissingSupport() async throws {
        let plugin = try instance { _ in try await Task.sleep(for: .seconds(60)); return nil }
        await #expect(throws: SourceError.timedOut) { try await lyrics(from: plugin, timeout: .milliseconds(50)) }
        let status = plugin.status(of: .lyrics)
        #expect(status.availability == .interrupted)
        #expect(status.reasons.map(\.layer) == [.connection] && status.reasons[0].remedies == [.retry])
    }

    @Test func aCancelledCallSaysNothingAboutTheAbility() async throws {
        let plugin = try instance { _ in try await Task.sleep(for: .seconds(60)); return nil }
        let call = Task { try await lyrics(from: plugin) }
        try await Task.sleep(for: .milliseconds(50))
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(plugin.status(of: .lyrics).availability == .unknown)
    }

    @Test func aPluginForANewerAppIsRefused() {
        var plugin = LyricsOnlyPlugin { _ in nil }
        plugin.descriptor.interface = PluginDescriptor.currentInterface + 1
        #expect(throws: PluginInstance.NewerInterface.self) { try PluginInstance(plugin, host: NoHost()) }
    }

    // MARK: Availability

    private func status(_ ledger: OperationLedger, _ operation: PluginOperation, on target: OperationTarget = .anything,
                        provided: Bool = true) -> OperationStatus {
        ledger.status(of: operation, on: target, provided: provided, running: true)
    }

    @Test func everyLayerIsToldApartAndSeveralMayApply() {
        var ledger = OperationLedger(client: [.lyrics, .editMetadata])
        #expect(status(ledger, .search).reasons.first?.layer == .client)
        #expect(status(ledger, .lyrics).reasons.map(\.layer) == [.unconfirmed])

        ledger.learn(ServerReport(name: "S", version: "1", supports: [.editMetadata: false]))
        let edit = status(ledger, .editMetadata, provided: false)
        #expect(edit.reasons.map(\.layer) == [.server, .plugin])
        #expect(edit.reasons.first?.remedies == [.keepInMuci])

        ledger.failed(.lyrics, with: SourceError.signIn("expired"))
        #expect(status(ledger, .lyrics).reasons.first?.remedies == [.signInAgain])
        #expect(status(ledger, .editMetadata, provided: false).reasons.map(\.layer) == [.server, .plugin, .connection])
        ledger.missingDependencies[.lyrics] = "Muci Sync"
        #expect(status(ledger, .lyrics).reasons.map(\.layer) == [.dependency, .connection])
    }

    @Test func permissionBelongsToTheItem() {
        var ledger = OperationLedger(client: Set(PluginOperation.allCases))
        var mine = SourcePlaylist(id: "mine", title: ""), shared = mine, other = mine
        mine.isEditable = true
        (shared.id, shared.isEditable, other.id) = ("shared", false, "other")
        ledger.learn([mine, shared, other])
        #expect(status(ledger, .editPlaylist, on: .playlist("shared")).reasons.map(\.layer) == [.permission])
        #expect(status(ledger, .editPlaylist, on: .playlist("mine")).availability == .unknown)
        #expect(status(ledger, .editPlaylist, on: .playlist("other")).availability == .unknown)
        #expect(status(ledger, .readPlaylists).reasons.map(\.layer) == [.unconfirmed])

        ledger.failed(.setFavorite, on: .track("1"), with: SourceError.notPermitted("no"))
        #expect(status(ledger, .setFavorite, on: .track("1")).availability == .unavailable)
        #expect(status(ledger, .setFavorite, on: .track("2")).availability == .unknown)
    }

    @Test func connectingAgainForgetsWhatWasKnown() {
        var ledger = OperationLedger(client: Set(PluginOperation.allCases))
        ledger.failed(.lyrics, with: SourceError.notSupported("old server"))
        ledger.failed(.browse, with: SourceError.unreachable("down"))
        #expect(status(ledger, .lyrics).availability == .unavailable)
        ledger.forget()
        #expect(status(ledger, .lyrics).availability == .unknown)
        #expect(status(ledger, .browse).availability == .unknown)
    }

    @Test func oneMissingSongSaysNothing() {
        var ledger = OperationLedger(client: Set(PluginOperation.allCases))
        ledger.succeeded(.stream)
        ledger.failed(.stream, on: .track("9"), with: SourceError.notFound("gone"))
        #expect(status(ledger, .stream).isAvailable)
    }

    // MARK: Identity

    @Test func theSameItemOnTwoServersIsTwoSongs() throws {
        let home = SourceInstanceID.new(), work = SourceInstanceID.new()
        let song = RemoteTrackID(source: home, item: "42")
        #expect(song != RemoteTrackID(source: work, item: "42"))
        #expect(try JSONDecoder().decode(RemoteTrackID.self, from: JSONEncoder().encode(song)) == song)
    }

    @Test func hostRulesMatchWholeNames() {
        let rules = PluginPermissions(hosts: ["*.cdn.test", "Lyrics.test"])
        #expect(rules.allows(host: "a.cdn.test") && rules.allows(host: "lyrics.test"))
        #expect(!rules.allows(host: "cdn.test") && !rules.allows(host: "evilcdn.test") && !rules.allows(host: "a.lyrics.test"))
    }
}
