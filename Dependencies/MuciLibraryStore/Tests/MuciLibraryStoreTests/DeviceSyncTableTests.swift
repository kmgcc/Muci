import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Each table of a library is either shared with other devices or has a
/// reason not to be. A new one has to be put in its place here.
@Suite struct DeviceSyncTableTests {
    private let shared: Set<String> = ["metadata_value", "resource_link", "resource", "resource_data"]
    /// Planned for the next steps of Muci Sync.
    private let later: Set<String> = [
        "motion_artwork", "motion_link", "motion_alignment", "audio_analysis", "track_stats", "playback_event", "collection_order",
        "collection_custom_position", "album_track_number", "recording_version", "recording_separation", "server_removed_item",
        "track_external_id", "entity_external_id",
    ]
    /// Follows from what is shared, or from the server itself.
    private let derived: Set<String> = [
        "track", "artist", "album", "track_artist", "media_asset", "resource_variant", "artwork_color", "enrichment_record",
        "playlist", "playlist_entry", "server_playlist", "server_deleted_playlist", "server_play", "server_like",
    ]
    private let onlyHere: Set<String> = [
        "library", "library_setting", "source", "source_excluded_path", "server", "server_route", "server_download", "server_download_playlist",
        "media_location", "media_companion", "track_segment_state", "playlist_source_binding", "playlist_entry_source", "binding_exclusion",
        "playlist_exclusion", "ignore_rule", "conversion_record", "pending_file_operation", "background_job", "background_job_item",
        "change_tombstone", "migration_state", "migration_source_item", "device_sync", "device_sync_record", "device_sync_change",
    ]

    @Test func everyTableHasItsPlace() throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L")
        let tables = Set(try store.pool.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'") })
        let groups = [shared, later, derived, onlyHere]
        #expect(groups.reduce(into: Set()) { $0.formUnion($1) } == tables)
        #expect(groups.map(\.count).reduce(0, +) == tables.count)
    }

    @Test func nothingIsNotedWithoutAService() async throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L", mode: "referenced")
        try await store.saveServer(ServerRecord(id: "NAS", pluginID: "p", displayName: "Home", account: "me", routes: [URL(string: "http://nas.local")!]))
        _ = try await store.putServerSongs([ServerSong(id: "1", title: "One", milliseconds: 1000)], server: "NAS")
        let notes = { try store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM device_sync_change") } }
        #expect(try notes() == 0)
        try await store.saveDeviceSync(DeviceSync(id: "S", kind: "k", serverID: "NAS", url: URL(string: "http://nas.local:1")!, deviceID: "D", epoch: "E"))
        // Replacing a row counts as well, however often.
        for title in ["A", "B", "B"] {
            _ = try await store.putServerSongs([ServerSong(id: "1", title: title, milliseconds: 1000)], server: "NAS")
        }
        #expect(try notes() == 1)
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT stamp FROM device_sync_change WHERE entity_type = 'track'") } ?? 0 >= 2)
        try await store.removeServer("NAS")
        #expect(try store.deviceSyncs().isEmpty && notes() == 0)
    }
}
