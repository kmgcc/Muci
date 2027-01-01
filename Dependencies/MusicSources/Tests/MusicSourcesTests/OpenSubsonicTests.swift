import Foundation
import Testing
@testable import MusicSources

@Suite struct OpenSubsonicTests {
    private struct Setup {
        let server: TestServer
        let transport: SourceTransport
        let source: PluginInstance
    }

    /// `answers` maps a method to the inside of its `subsonic-response`.
    private func connect(password: String = "secret", _ answers: [String: String] = [:],
                         reply: (@Sendable (String) -> TestServer.Reply?)? = nil) async throws -> Setup {
        let server = try await TestServer { request, _ in
            let method = String(request.path.split(separator: "?")[0].split(separator: "/").last!)
            if let special = reply?(method) { return special }
            guard let inside = answers[method] else { return .text(404, "text/plain", "404 page not found") }
            let status = inside.contains(#""error""#) ? "failed" : "ok"
            return .text(200, "application/json", #"{"subsonic-response":{"status":"\#(status)","version":"1.16.1"\#(inside.isEmpty ? "" : "," + inside)}}"#)
        }
        let plugin = OpenSubsonicPlugin()
        let connection = SourceConnection(id: .new(), pluginID: "opensubsonic", account: "ann & bob+1",
                                          routes: [URL(string: "http://127.0.0.1:\(server.port)/music")!])
        let transport = SourceTransport(connection, plugin: plugin, password: { password })
        return Setup(server: server, transport: transport, source: try PluginInstance(plugin, host: transport))
    }

    private func parameters(_ path: String) -> [String: String] {
        let items = URLComponents(string: path)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
    }

    @Test func signsInWithoutSendingThePassword() async throws {
        let setup = try await connect(["ping": #""type":"navidrome","serverVersion":"0.66.0","openSubsonic":true"#,
                                       "getOpenSubsonicExtensions": #""openSubsonicExtensions":[{"name":"songLyrics","versions":[1]}]"#])
        let report = try await setup.source.connect()
        #expect(report?.name == "navidrome" && report?.version == "0.66.0")
        #expect(setup.source.status(of: .lyrics).isAvailable)
        #expect(setup.source.status(of: .editMetadata).reasons.first?.layer == .server)
        #expect(setup.source.status(of: .browse).availability == .unknown)

        let path = try #require(setup.server.requests.first?.path)
        #expect(path.hasPrefix("/music/rest/ping?") && !path.contains("secret"))
        #expect(path.contains("u=ann%20%26%20bob%2B1"))
        let sent = parameters(path)
        #expect(sent["t"]?.count == 32 && sent["s"]?.isEmpty == false && sent["f"] == "json")
        #expect(setup.server.requests.count == 2)
        #expect(parameters(setup.server.requests[1].path)["s"] != sent["s"], "each request has its own salt")
    }

    @Test func theTokenIsTheSaltedHash() {
        // The example from the API's documentation.
        var request = PluginRequest(.path("rest/ping"))
        OpenSubsonicPlugin.TokenAuthorizer(salt: { "c19b2d" })
            .authorize(&request, with: SourceCredentials(account: "joe", password: "sesame"))
        #expect(request.query.first { $0.name == "t" }?.value == "26719a1196d2a940705a59634eb18eab")
    }

    @Test func readsSongsAndGoesOnUntilAnEmptyPage() async throws {
        let song = #"{"id":"1","title":"歌","artist":"甲","artistId":"a","artists":[{"id":"a","name":"甲"},{"id":"b","name":"乙"}],"album":"专辑","albumId":"x","duration":201,"track":3,"year":0,"genre":"","suffix":"flac","size":900,"samplingRate":96000,"bitDepth":24,"starred":"2026-01-01T00:00:00Z","playCount":7,"isrc":["I1"]}"#
        let setup = try await connect(["search3": #""searchResult3":{"song":[\#(song),{"id":2,"title":"Two","artist":"Solo"}]}"#])
        let page = try await setup.source.run(.browse, with: \.catalog) { try await $0.tracks(matching: nil, from: 500) }
        let first = try #require(page.items.first)
        #expect(first.title == "歌" && first.artists.map(\.name) == ["甲", "乙"] && first.album?.title == "专辑")
        #expect(first.milliseconds == 201_000 && first.trackNumber == 3 && first.year == nil && first.genre == nil)
        #expect(first.file.type == "flac" && first.file.sampleRate == 96000 && first.file.bitDepth == 24)
        #expect(first.isFavorite && first.favoriteSince == Date(timeIntervalSince1970: 1_767_225_600) && first.playCount == 7 && first.isrc == ["I1"])
        #expect(page.items[1].id == "2" && page.items[1].artists == [SourceArtist(name: "Solo")] && !page.items[1].isFavorite)
        #expect(page.next == 502, "a short page may just be the server's limit")
        let sent = parameters(setup.server.requests[0].path)
        #expect(sent["query"] == "" && sent["songOffset"] == "500" && sent["songCount"] == "500" && sent["albumCount"] == "0")

        let empty = try await connect(["search3": #""searchResult3":{}"#])
        let end = try await empty.source.run(.browse, with: \.catalog) { try await $0.tracks(matching: nil, from: 502) }
        #expect(end.items.isEmpty && end.next == nil)
    }

    @Test func lyricsPreferTimesAndApplyTheOffset() async throws {
        let plain = #"{"synced":false,"line":[{"value":"plain"}]}"#
        let timed = #"{"synced":true,"offset":100,"line":[{"start":50,"value":"one"},{"start":2100,"value":"two"}]}"#
        let query = LyricsQuery(trackID: "1", title: "", artist: "")
        func lyrics(_ inside: String) async throws -> SourceLyrics? {
            let setup = try await connect(["getLyricsBySongId": #""lyricsList":{\#(inside)}"#])
            return try await setup.source.run(.lyrics, with: \.lyrics) { try await $0.lyrics(for: query) }
        }
        #expect(try await lyrics(#""structuredLyrics":[\#(plain),\#(timed)]"#)?.lines.map(\.start) == [0, 2000])
        let untimed = try await lyrics(#""structuredLyrics":\#(plain)"#)
        #expect(untimed?.isSynced == false && untimed?.lines.map(\.text) == ["plain"])
        #expect(try await lyrics("") == nil)
    }

    /// As Navidrome 0.66 answers with `enhanced`.
    @Test func lyricsKeepTheirWords() async throws {
        let answer = #"""
        "lyricsList":{"structuredLyrics":[
         {"kind":"translation","lang":"zh","synced":true,"line":[{"start":1000,"value":"译"}]},
         {"kind":"main","lang":"ja","synced":true,"offset":100,
          "agents":[{"id":"v1","role":"main"},{"id":"v2","role":"voice"},{"id":"b","role":"bg"}],
          "line":[{"start":1100,"value":"夢 を see (ah)"},{"start":3100,"value":"plain"},{"start":5100,"value":"you"}],
          "cueLine":[
           {"index":0,"start":1100,"end":3000,"value":"夢 を see","agentId":"v1","cue":[
            {"start":1100,"end":1500,"byteStart":0,"byteEnd":2,"value":"夢"},
            {"start":1500,"end":2000,"byteStart":4,"byteEnd":6,"value":"を"},
            {"start":2000,"end":2600,"byteStart":8,"byteEnd":10,"value":"see"}]},
           {"index":0,"start":1100,"end":3000,"value":"(ah)","agentId":"b","cue":[{"start":2600,"end":3000,"byteStart":0,"byteEnd":3,"value":"(ah)"}]},
           {"index":2,"start":5100,"value":"you","agentId":"v2","cue":[{"start":5100,"byteStart":0,"byteEnd":2,"value":"you"}]}]}]}
        """#
        let setup = try await connect(["getLyricsBySongId": answer])
        let lines = try #require(try await setup.source.run(.lyrics, with: \.lyrics) {
            try await $0.lyrics(for: LyricsQuery(trackID: "1", title: "", artist: ""))
        }).lines
        #expect(lines.map(\.text) == ["夢 を see", "plain", "you"])
        #expect(lines.map(\.start) == [1000, 3000, 5000])
        #expect(lines[0].words == [.init(start: 1000, end: 1400, text: "夢 "), .init(start: 1400, end: 1900, text: "を "), .init(start: 1900, end: 2500, text: "see")])
        #expect(lines[0].background.map(\.text) == ["(ah)"] && lines[0].end == 2900)
        #expect(lines[1].words.isEmpty)
        #expect(lines[2].words == [.init(start: 5000, end: nil, text: "you")] && lines.map(\.isOtherSinger) == [false, false, true])
    }

    @Test func playlistsKeepRepeatsAndSayWhoMayEdit() async throws {
        let setup = try await connect([
            "getPlaylists": #""playlists":{"playlist":[{"id":"a","name":"Mine","owner":"ann & bob+1"},{"id":"b","name":"Theirs","owner":"eve"},{"id":"c","name":"Smart","owner":"ann & bob+1","readonly":true}]}"#,
            "getPlaylist": #""playlist":{"id":"a","name":"Mine","entry":[{"id":"1"},{"id":"2"},{"id":"1"}]}"#,
        ])
        let lists = try await setup.source.run(.readPlaylists, with: \.playlists) { try await $0.playlists() }
        #expect(lists.map(\.isEditable) == [true, false, false])
        #expect(setup.source.status(of: .editPlaylist, on: .playlist("b")).reasons.map(\.layer) == [.permission])
        #expect(setup.source.status(of: .editPlaylist, on: .playlist("a")).isAvailable == false)
        let songs = try await setup.source.run(.readPlaylists, on: .playlist("a"), with: \.playlists) { try await $0.tracks(inPlaylist: "a") }
        #expect(songs.map(\.id) == ["1", "2", "1"])
    }

    @Test func playlistsAreMadeFilledRenamedAndDeleted() async throws {
        let setup = try await connect(["createPlaylist": #""playlist":{"id":"n","name":"New","owner":"ann & bob+1"}"#,
                                       "updatePlaylist": "", "deletePlaylist": "",
                                       "getPlaylist": #""playlist":{"id":"n","entry":[{"id":"1"},{"id":"1"}]}"#])
        func edit<T: Sendable>(_ body: @escaping @Sendable (any PlaylistEditing) async throws -> T) async throws -> T {
            try await setup.source.run(.editPlaylist, on: .playlist("n"), with: \.playlistEditing, body)
        }
        let made = try await edit { try await $0.createPlaylist("New", tracks: ["1", "2", "1"]) }
        #expect(made.id == "n" && made.isEditable == true)
        #expect(songs(setup.server.requests[0].path, "songId") == ["1", "2", "1"])

        try await edit { try await $0.describePlaylist("n", title: "A & B", comment: "") }
        let renamed = parameters(setup.server.requests[1].path)
        #expect(renamed["name"] == "A & B" && renamed["comment"] == "" && renamed["playlistId"] == "n")

        // Too many for an address: the sign-in goes along in the form.
        let many = (0..<300).map { "song-\($0)" }
        try await edit { try await $0.replaceTracks(many, inPlaylist: "n") }
        let long = setup.server.requests[2]
        #expect(!long.path.contains("?") && songs("?" + long.body, "songId") == many && parameters("?" + long.body)["t"]?.count == 32)

        try await edit { try await $0.replaceTracks([], inPlaylist: "n") }
        #expect(songs(setup.server.requests[4].path, "songIndexToRemove") == ["0", "1"])
        try await edit { try await $0.deletePlaylist("n") }
        #expect(parameters(setup.server.requests[5].path)["id"] == "n")
    }

    private func songs(_ path: String, _ name: String) -> [String] {
        (URLComponents(string: path)?.queryItems ?? []).filter { $0.name == name }.compactMap(\.value)
    }

    @Test(arguments: [
        (#""error":{"code":40,"message":"m"}"#, SourceError.signIn("m")),
        (#""error":{"code":50,"message":"m"}"#, SourceError.notPermitted("m")),
        (#""error":{"code":70,"message":"m"}"#, SourceError.notFound("m")),
        (#""error":{"code":0,"message":"m"}"#, SourceError.failed("m")),
    ])
    func errorsKeepTheirMeaning(_ inside: String, _ expected: SourceError) async throws {
        let setup = try await connect(["star": inside])
        await #expect(throws: expected) {
            try await setup.source.run(.setFavorite, on: .track("1"), with: \.favorites) { try await $0.setFavorite("1", true) }
        }
    }

    @Test(arguments: [
        (#""song":{"id":"1","playCount":2,"played":"2026-12-26T10:00:00.4Z"}"#, true as Bool?),
        (#""song":{"id":"1","playCount":2,"played":"2026-12-26T09:00:00Z"}"#, false),
        (#""song":{"id":"1","playCount":0}"#, false),
        (#""song":{"id":"1","playCount":2}"#, nil),
    ])
    func aLostAnswerIsLookedUp(_ inside: String, _ expected: Bool?) async throws {
        let setup = try await connect(["getSong": inside]), time = try Date("2026-12-26T10:00:01Z", strategy: .iso8601)
        #expect(try await setup.source.run(.reportPlay, with: \.plays) { try await $0.hasPlay(of: "1", at: time) } == expected)
    }

    @Test func aMissingMethodIsTheServersLimitAndAWrongAddressIsNot() async throws {
        let setup = try await connect()
        await #expect(throws: SourceError.setup("not a Subsonic server (HTTP 404)")) { try await setup.source.connect() }
        #expect(setup.source.status(of: .browse).reasons.first?.remedies == [.checkAddress])
        await #expect(throws: SourceError.notSupported("getStarred2: HTTP 404")) {
            try await setup.source.run(.readFavorites, with: \.favorites) { try await $0.favorites(from: 0).items.count }
        }
        #expect(setup.source.status(of: .readFavorites).reasons.map(\.layer) == [.server])
    }

    @Test func aServerInTroubleIsNotALimit() async throws {
        let setup = try await connect { _ in .text(503, "text/plain", "busy") }
        await #expect(throws: SourceError.unreachable("HTTP 503")) { try await setup.source.connect() }
        #expect(setup.source.status(of: .browse).availability == .interrupted)
    }

    @Test func aServerWithoutTheChosenQualityGetsTheClosest() {
        let offered: [StreamQuality] = [.original, .init(id: "a", kilobitsPerSecond: 256), .init(id: "b", kilobitsPerSecond: 96)]
        let high = StreamQuality.standard[1], low = StreamQuality.standard[2]
        #expect(high.closest(in: offered).id == "a" && low.closest(in: offered).id == "b")
        #expect(low.closest(in: [offered[0], offered[1]]).id == "a", "still less than the original")
        #expect(low.closest(in: [.original]) == .original && StreamQuality.original.closest(in: []) == .original)
        #expect(high.closest(in: StreamQuality.standard) == high)
    }

    @Test func playbackRequestsFollowTheRouteInUse() async throws {
        let home = URL(string: "http://nas.local:4533")!, away = URL(string: "https://music.example.test")!
        let plugin = OpenSubsonicPlugin()
        let connection = SourceConnection(id: .new(), pluginID: "opensubsonic", account: "ann", routes: [home, away])
        let transport = SourceTransport(connection, plugin: plugin, password: { "secret" })
        let source = try PluginInstance(plugin, host: transport)
        let stream = try await source.run(.stream, with: \.stream) { try await $0.stream(of: "7", quality: .original) }

        let later = try await source.run(.stream, with: \.stream) { try await $0.stream(of: "7", quality: StreamQuality.standard[2], from: 90) }
        #expect(try await transport.urlRequest(for: later.request).url?.query()?.contains("format=opus&maxBitRate=128&timeOffset=90") == true)

        let atHome = try await transport.urlRequest(for: stream.request).url
        #expect(atHome?.host() == "nas.local" && atHome?.path() == "/rest/stream")
        transport.use(away)
        #expect(try await transport.urlRequest(for: stream.request).url?.host() == "music.example.test")
        #expect(transport.connection.id == connection.id)
        transport.use(URL(string: "https://elsewhere.test")!)
        #expect(try await transport.urlRequest(for: stream.request).url?.host() == "music.example.test")

        #expect(transport.allows(home) && !transport.allows(URL(string: "https://elsewhere.test/x")!))
        await #expect(throws: SourceError.hostNotAllowed("elsewhere.test")) {
            try await transport.urlRequest(for: PluginRequest(.url(URL(string: "https://elsewhere.test/x")!)))
        }
    }

    @Test func aForeignRedirectIsNotFollowed() async throws {
        let setup = try await connect { _ in .redirect("http://localhost:1/x") }
        await #expect(throws: SourceError.setup("not a Subsonic server (HTTP 302)")) { try await setup.source.connect() }
        #expect(setup.server.requests.count == 1)
    }

    @Test func typedAddressesAreCompleted() {
        #expect(SourceConnection.route(typed: " nas.local:4533/ ")?.absoluteString == "http://nas.local:4533")
        #expect(SourceConnection.route(typed: "https://a.test/music/")?.absoluteString == "https://a.test/music")
        #expect(SourceConnection.route(typed: "") == nil && SourceConnection.route(typed: "ftp://a.test") == nil)
    }
}
