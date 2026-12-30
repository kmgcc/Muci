import Foundation
import MusicSources

// muci-source <plugin ID> <command> [arguments], with the connection in the
// environment as MUCI_SERVER, MUCI_USERNAME and MUCI_PASSWORD.
let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2, let plugin = BuiltInPlugins.plugin(arguments[0]) else {
    print("plugins:", BuiltInPlugins.all.map(\.descriptor.id).joined(separator: ", "))
    print("usage: muci-source <plugin> test | tracks | search <text> | lyrics <id> | playlists | playlist <id> | playlist-make <name> <song>... | playlist-set <id> <song>... | playlist-add <id> <song>... | playlist-name <id> <name> [comment] | playlist-delete <id> | like <id> | unlike <id> | played <id> | fetch <id> <file> | decode <id> <codec library>")
    exit(2)
}
let environment = ProcessInfo.processInfo.environment
guard let route = SourceConnection.route(typed: environment["MUCI_SERVER"] ?? "") else {
    print("MUCI_SERVER is not an address")
    exit(2)
}
let transport = SourceTransport(
    SourceConnection(id: .init("development"), pluginID: arguments[0], account: environment["MUCI_USERNAME"] ?? "", routes: [route]),
    plugin: plugin, password: { ProcessInfo.processInfo.environment["MUCI_PASSWORD"] ?? "" })
let source = try PluginInstance(plugin, host: transport)
let id = arguments.count > 2 ? arguments[2] : ""

func show(_ tracks: [SourceTrack]) {
    for track in tracks {
        print(track.id, track.title, track.artists.map(\.name).joined(separator: ", "), track.file.type ?? "?",
              track.milliseconds ?? 0, "favorite=\(track.isFavorite)", "plays=\(track.playCount)", separator: "\t")
    }
}

switch arguments[1] {
case "test":
    if let report = try await source.connect() { print(report.name, report.version) }
    for operation in PluginOperation.allCases {
        let status = source.status(of: operation)
        print(operation.rawValue, status.availability, status.reasons.map { "\($0.layer): \($0.evidence)" }.joined(separator: "; "), separator: "\t")
    }
case "tracks":
    var next: Int? = 0
    while let offset = next {
        let page = try await source.run(.browse, with: \.catalog, timeout: .seconds(60)) { try await $0.tracks(matching: nil, from: offset) }
        show(page.items)
        next = page.next
    }
case "search": show(try await source.run(.search, with: \.catalog) { try await $0.tracks(matching: id, from: 0) }.items)
case "lyrics":
    let song = LyricsQuery(trackID: id, title: "", artist: "")
    let lyrics = try await source.run(.lyrics, on: .track(id), with: \.lyrics) { try await $0.lyrics(for: song) }
    if let lyrics { print(lyrics) } else { print("no lyrics for this song") }
case "playlists":
    for list in try await source.run(.readPlaylists, with: \.playlists, { try await $0.playlists() }) {
        print(list.id, list.title, list.trackCount ?? 0, "editable=\(list.isEditable.map(String.init) ?? "?")", separator: "\t")
    }
case "playlist": show(try await source.run(.readPlaylists, on: .playlist(id), with: \.playlists) { try await $0.tracks(inPlaylist: id) })
case "playlist-make", "playlist-set", "playlist-add":
    let songs = Array(arguments.dropFirst(3))
    try await source.run(.editPlaylist, on: .playlist(id), with: \.playlistEditing) { lists in
        switch arguments[1] {
        case "playlist-make": print(try await lists.createPlaylist(id, tracks: songs).id)
        case "playlist-set": try await lists.replaceTracks(songs, inPlaylist: id)
        default: try await lists.addTracks(songs, toPlaylist: id)
        }
    }
case "playlist-name": try await source.run(.editPlaylist, on: .playlist(id), with: \.playlistEditing) {
    try await $0.describePlaylist(id, title: arguments[3], comment: arguments.count > 4 ? arguments[4] : "")
}
case "playlist-delete": try await source.run(.editPlaylist, on: .playlist(id), with: \.playlistEditing) { try await $0.deletePlaylist(id) }
case "like", "unlike":
    let on = arguments[1] == "like"
    try await source.run(.setFavorite, on: .track(id), with: \.favorites) { try await $0.setFavorite(id, on) }
case "played": try await source.run(.reportPlay, on: .track(id), with: \.plays) { try await $0.reportPlay(of: id, at: Date()) }
case "fetch", "decode":
    let isFetch = arguments[1] == "fetch"
    let local = isFetch ? URL(fileURLWithPath: arguments[3])
        : FileManager.default.temporaryDirectory.appendingPathComponent("muci-source-\(UUID().uuidString)")
    let file = try RemoteAudioFile(localURL: local, allows: { transport.allows($0) }) {
        let stream = try await source.run(.stream, on: .track(id), with: \.stream) { try await $0.stream(of: id, quality: .original) }
        return try await transport.urlRequest(for: stream.request)
    }
    defer { file.close() }
    if !isFetch {
        try await Task.detached { try decode(file, library: arguments[3]) }.value
        try FileManager.default.removeItem(at: local)
        break
    }
    print("length", try file.length())
    while !file.isComplete { try await Task.sleep(for: .milliseconds(20)) }
    print("complete", file.receivedBytes)
default: print("unknown command"); exit(2)
}
