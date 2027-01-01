import CryptoKit
import Foundation
import PluginKit

/// Navidrome and other servers that speak the Subsonic API, with the
/// OpenSubsonic additions where a server has them.
public struct OpenSubsonicPlugin: MuciPlugin {
    public let descriptor = PluginDescriptor(
        id: "opensubsonic", name: "OpenSubsonic", version: "1.0.0", permissions: PluginPermissions(connection: true),
        source: SourceDescription(place: .cloud, symbol: "server.rack", summary: "Navidrome 等自建音乐服务器",
                                  addressExample: "https://music.example.com")
    )
    public let authorizer: (any RequestAuthorizing)? = TokenAuthorizer()

    public init() {}

    public func capabilities(using host: any PluginHost) -> PluginCapabilities {
        let client = OpenSubsonicClient(host: host)
        var offered = PluginCapabilities()
        offered.server = client
        offered.catalog = client
        offered.stream = client
        offered.artwork = client
        offered.lyrics = client
        offered.playlists = client
        offered.playlistEditing = client
        offered.favorites = client
        offered.plays = client
        return offered
    }

    /// The password never travels: the server compares a salted hash.
    struct TokenAuthorizer: RequestAuthorizing {
        var salt: @Sendable () -> String = {
            (0..<8).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        }

        func authorize(_ request: inout PluginRequest, with credentials: SourceCredentials) {
            let salt = salt()
            let token = Insecure.MD5.hash(data: Data((credentials.password + salt).utf8))
                .map { String(format: "%02x", $0) }.joined()
            request.add("u", credentials.account)
            request.add("t", token)
            request.add("s", salt)
        }
    }
}

struct OpenSubsonicClient: Sendable {
    private static let listPage = 500
    private static let searchPage = 50
    /// Songs an address has room for.
    private static let songsInAddress = 40

    let host: any PluginHost

    private func request(_ method: String, _ query: KeyValuePairs<String, String?> = [:]) -> PluginRequest {
        var request = PluginRequest(.path("rest/" + method), query: query)
        request.add("v", "1.16.1")
        request.add("c", "Muci")
        request.add("f", "json")
        return request
    }

    private func call(_ method: String, _ query: KeyValuePairs<String, String?> = [:],
                      songs: (name: String, ids: [String]) = ("", [])) async throws -> Subsonic.Body {
        var request = request(method, query)
        for id in songs.ids { request.add(songs.name, id) }
        request.sendsForm = songs.ids.count > Self.songsInAddress
        let response = try await host.send(request)
        guard let body = try Subsonic.body(of: response.body) else {
            // Servers leave out methods they do not have; a wrong address answers `ping` this way too.
            if method != "ping", [404, 410, 501].contains(response.status) {
                throw SourceError.notSupported("\(method): HTTP \(response.status)")
            }
            throw SourceError.setup("not a Subsonic server (HTTP \(response.status))")
        }
        guard body.status == "ok" else {
            let text = body.error?.message ?? ""
            switch body.error?.code {
            case 40, 41, 42, 43, 44: throw SourceError.signIn(text)
            case 50: throw SourceError.notPermitted(text)
            case 70: throw SourceError.notFound(text)
            default: throw SourceError.failed(text)
            }
        }
        return body
    }
}

extension OpenSubsonicClient: ServerProbing {
    func probe() async throws -> ServerReport {
        let ping = try await call("ping")
        // The protocol has no way to change a song's own data.
        var supports: [PluginOperation: Bool] = [.editMetadata: false]
        var startsLater = false
        if ping.openSubsonic == true {
            do {
                let extensions = try await call("getOpenSubsonicExtensions").openSubsonicExtensions?.items
                if let extensions {
                    supports[.lyrics] = extensions.contains { $0.name == "songLyrics" }
                    startsLater = extensions.contains { $0.name == "transcodeOffset" }
                }
            } catch SourceError.notSupported, SourceError.failed {
                // Lyrics stay unconfirmed until one is asked for.
            }
        }
        return ServerReport(name: ping.type ?? "Subsonic", version: ping.serverVersion ?? ping.version ?? "", supports: supports,
                            // The protocol has no list of them; servers convert to any bit rate asked for.
                            qualities: [.original] + [320, 128].map {
                                StreamQuality(id: String($0), kilobitsPerSecond: $0, format: "Opus", startsLater: startsLater)
                            })
    }
}

extension OpenSubsonicClient: CatalogProviding {
    private func search(_ query: String?, songs: Int = 0, albums: Int = 0, artists: Int = 0,
                        from offset: Int) async throws -> Subsonic.SearchResult? {
        // An empty query lists everything.
        try await call("search3", [
            "query": query ?? "",
            "songCount": String(songs), "songOffset": String(songs > 0 ? offset : 0),
            "albumCount": String(albums), "albumOffset": String(albums > 0 ? offset : 0),
            "artistCount": String(artists), "artistOffset": String(artists > 0 ? offset : 0),
        ]).searchResult3
    }

    private func size(_ query: String?) -> Int { query == nil ? Self.listPage : Self.searchPage }

    /// Servers may cap a page below what was asked for, so only an empty one is the end.
    private func page<Item: Sendable>(_ items: [Item], from offset: Int) -> SourcePage<Item> {
        SourcePage(items, next: items.isEmpty ? nil : offset + items.count)
    }

    func tracks(matching query: String?, from offset: Int) async throws -> SourcePage<SourceTrack> {
        page(try await search(query, songs: size(query), from: offset)?.song?.items.map(\.asTrack) ?? [], from: offset)
    }

    func albums(matching query: String?, from offset: Int) async throws -> SourcePage<SourceAlbum> {
        page(try await search(query, albums: size(query), from: offset)?.album?.items.map(\.album) ?? [], from: offset)
    }

    func artists(matching query: String?, from offset: Int) async throws -> SourcePage<SourceArtist> {
        page(try await search(query, artists: size(query), from: offset)?.artist?.items.map(\.artist) ?? [], from: offset)
    }
}

extension OpenSubsonicClient: StreamProviding, ArtworkProviding {
    func stream(of trackID: String, quality: StreamQuality, from second: Int) async throws -> SourceStream {
        guard let limit = quality.kilobitsPerSecond else { return SourceStream(request("stream", ["id": trackID, "format": "raw"])) }
        // Servers without this format send the one they are set to.
        return SourceStream(request("stream", ["id": trackID, "format": "opus", "maxBitRate": String(limit),
                                               "timeOffset": second > 0 ? String(second) : nil]))
    }

    func artwork(_ artworkID: String, size: Int) async throws -> PluginRequest {
        request("getCoverArt", ["id": artworkID, "size": String(size)])
    }
}

extension OpenSubsonicClient: LyricsProviding {
    func lyrics(for song: LyricsQuery) async throws -> SourceLyrics? {
        guard let id = song.trackID else { return nil }
        // Servers that know `enhanced` send the words, and translations as lyrics of their own.
        let all = (try await call("getLyricsBySongId", ["id": id, "enhanced": "true"]).lyricsList?.structuredLyrics?.items ?? [])
            .filter { ["", "main"].contains($0.kind ?? "") }
        let timed = all.filter { $0.synced == true }
        guard let best = timed.first(where: { $0.cueLine?.items.isEmpty == false }) ?? timed.first ?? all.first,
              let lines = best.line?.items, !lines.isEmpty else { return nil }
        // A positive offset shows the lines earlier.
        let shift = Int64(best.offset ?? 0)
        guard best.synced == true else { return SourceLyrics(lines: lines.map { .init(start: nil, text: $0.value ?? "") }) }
        let sung = Dictionary(grouping: best.cueLine?.items ?? [], by: \.index)
        let roles = Dictionary((best.agents?.items ?? []).map { ($0.id, $0.role) }, uniquingKeysWith: { first, _ in first })
        return SourceLyrics(lines: lines.enumerated().flatMap { index, line in
            var found: [SourceLyrics.Line] = [], background: [SourceLyrics.Word] = []
            for part in sung[index] ?? [] {
                let words = Self.words(of: part, shift: shift), role = part.agentId.flatMap { roles[$0] ?? nil }
                guard let first = words.first else { continue }
                if role == "bg" {
                    background += words
                } else {
                    var one = SourceLyrics.Line(start: part.start.map { Self.time($0, shift) } ?? first.start, text: part.value ?? line.value ?? "")
                    one.end = part.end.map { Self.time($0, shift) }
                    one.words = words
                    one.isOtherSinger = role == "voice"
                    found.append(one)
                }
            }
            guard !found.isEmpty else { return [SourceLyrics.Line(start: Self.time(line.start ?? 0, shift), text: line.value ?? "")] }
            found[0].background = background
            return found
        })
    }

    private static func time(_ value: Double, _ shift: Int64) -> Int64 { max(0, Int64(value) - shift) }

    /// What stands between two words, mostly a space, belongs to the first.
    private static func words(of line: Subsonic.LyricsList.CueLine, shift: Int64) -> [SourceLyrics.Word] {
        let cues = line.cue?.items ?? [], text = Array((line.value ?? "").utf8)
        let starts = cues.compactMap(\.byteStart)
        let isPlaced = starts.count == cues.count && starts == starts.sorted() && starts.allSatisfy { text.indices.contains($0) }
        return cues.indices.map { index in
            let cue = cues[index]
            let isLast = index == cues.count - 1
            let own = isPlaced ? String(decoding: text[(index == 0 ? 0 : starts[index])..<(isLast ? text.count : starts[index + 1])], as: UTF8.self) : cue.value ?? ""
            return .init(start: time(cue.start, shift), end: cue.end.map { time($0, shift) }, text: own)
        }
    }
}

extension OpenSubsonicClient: PlaylistReading {
    func playlists() async throws -> [SourcePlaylist] {
        try await call("getPlaylists").playlists?.playlist?.items.map { $0.playlist(for: host.account) } ?? []
    }

    func tracks(inPlaylist id: String) async throws -> [SourceTrack] {
        try await call("getPlaylist", ["id": id]).playlist?.entry?.items.map(\.asTrack) ?? []
    }
}

extension OpenSubsonicClient: PlaylistEditing {
    func createPlaylist(_ title: String, tracks: [String]) async throws -> SourcePlaylist {
        guard let made = try await call("createPlaylist", ["name": title], songs: ("songId", tracks)).playlist else {
            throw SourceError.failed("createPlaylist: no playlist in the answer")
        }
        return made.playlist(for: host.account)
    }

    /// `createPlaylist` with an ID replaces what the playlist holds.
    func replaceTracks(_ tracks: [String], inPlaylist id: String) async throws {
        guard tracks.isEmpty else {
            _ = try await call("createPlaylist", ["playlistId": id], songs: ("songId", tracks))
            return
        }
        // Without a song, servers take it for a request to change nothing.
        let count = try await self.tracks(inPlaylist: id).count
        guard count > 0 else { return }
        _ = try await call("updatePlaylist", ["playlistId": id], songs: ("songIndexToRemove", (0..<count).map(String.init)))
    }

    func addTracks(_ tracks: [String], toPlaylist id: String) async throws {
        _ = try await call("updatePlaylist", ["playlistId": id], songs: ("songIdToAdd", tracks))
    }

    func describePlaylist(_ id: String, title: String, comment: String) async throws {
        _ = try await call("updatePlaylist", ["playlistId": id, "name": title, "comment": comment])
    }

    func deletePlaylist(_ id: String) async throws {
        _ = try await call("deletePlaylist", ["id": id])
    }
}

extension OpenSubsonicClient: FavoriteHandling, PlayReporting {
    func favorites(from offset: Int) async throws -> SourcePage<SourceTrack> {
        // The server sends all of them at once.
        guard offset == 0 else { return SourcePage([]) }
        return SourcePage(try await call("getStarred2").starred2?.song?.items.map(\.asTrack) ?? [])
    }

    func setFavorite(_ trackID: String, _ on: Bool) async throws {
        _ = try await call(on ? "star" : "unstar", ["id": trackID])
    }

    func reportPlay(of trackID: String, at date: Date) async throws {
        let time = String(Int64(date.timeIntervalSince1970 * 1000))
        _ = try await call("scrobble", ["id": trackID, "time": time, "submission": "true"])
    }

    func hasPlay(of trackID: String, at date: Date) async throws -> Bool? {
        guard let song = try await call("getSong", ["id": trackID]).song else { return nil }
        guard let played = song.played.flatMap({ $0.isEmpty ? nil : $0 }) else { return (song.playCount ?? 0) > 0 ? nil : false }
        guard let last = Subsonic.date(played) else { return nil }
        // Servers may keep whole seconds only.
        return last.timeIntervalSince(date) > -1.5
    }
}
