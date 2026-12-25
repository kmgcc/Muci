import Foundation
import MusicSources

// muci-source <plugin folder | bundled ID> <command> [arguments], with the
// plugin's settings in the environment as MUCI_<KEY>.
let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2 else {
    print("usage: muci-source <plugin> test | tracks | search <text> | lyrics <id> | playlists | playlist <id> | like <id> | unlike <id> | played <id> | fetch <id> <file> | decode <id> <codec library>")
    exit(2)
}

let package = try PluginPackage.bundled().first { $0.manifest.id == arguments[0] }
    ?? PluginPackage(directory: URL(fileURLWithPath: arguments[0]))
let source = try PluginMusicSource(package, services: PluginServices(
    setting: { ProcessInfo.processInfo.environment["MUCI_" + $0.uppercased()] ?? "" },
    log: { print("[\($0)] \($1)") }))
let id = arguments.count > 2 ? arguments[2] : ""

func show(_ tracks: [SourceTrack]?) {
    for track in tracks ?? [] {
        print(track.id, track.name, (track.artists ?? []).map(\.name).joined(separator: ", "), track.type ?? "?",
              track.duration ?? 0, "liked=\(track.liked ?? false)", "plays=\(track.plays ?? 0)", separator: "\t")
    }
}

switch arguments[1] {
case "test": print(try await source.testConnection(), source.capabilities.map(\.rawValue).sorted())
case "tracks":
    var offset = 0
    while true {
        let page = try await source.library(.tracks, offset: offset)
        show(page.tracks)
        offset += page.tracks?.count ?? 0
        if page.more != true || page.tracks?.isEmpty != false { break }
    }
case "search": show(try await source.search(id, kind: .tracks, offset: 0).tracks)
case "lyrics": print(try await source.lyrics(id))
case "playlists": for list in try await source.playlists() { print(list.id, list.name, list.trackCount ?? 0) }
case "playlist": show(try await source.playlist(id).tracks)
case "like": try await source.like(id, true)
case "unlike": try await source.like(id, false)
case "played": try await source.played(id, at: Date())
case "fetch", "decode":
    let isFetch = arguments[1] == "fetch"
    let local = isFetch ? URL(fileURLWithPath: arguments[3])
        : FileManager.default.temporaryDirectory.appendingPathComponent("muci-source-\(UUID().uuidString)")
    let file = try RemoteAudioFile(localURL: local, allows: { source.allows($0) }) {
        let stream = try await source.stream(id, quality: .original)
        var request = URLRequest(url: URL(string: stream.url)!)
        for (name, value) in stream.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }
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
