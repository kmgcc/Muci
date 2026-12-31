//
//  PlaylistEditSheet.swift
//  myPlayer2
//
//  kmgccc_player - Playlist Edit Sheet
//  Create, rename, or delete playlists.
//

import MuciInterface
import MuciLibraryStore
import MuciPlayer
import PopupKit
import SwiftUI

/// Sheet for creating a new playlist.
public struct PlaylistEditSheet: View {

    @Environment(\.dismiss) private var dismiss

    let writes: StoreLibraryWrites
    /// Servers that can keep the playlist.
    var servers: [PlaylistServer] = []

    // MARK: - Editable State

    @State private var name: String = ""
    /// Empty: the library.
    @State private var serverID = ""

    public init(writes: StoreLibraryWrites, servers: [PlaylistServer] = []) {
        self.writes = writes
        self.servers = servers
    }

    public var body: some View {
        AppPopupFrame(
            title: String(localized: "sidebar.new_playlist"), systemImage: "music.note.list",
            onClose: { dismiss() }
        ) {
            VStack(alignment: .leading, spacing: AppPopupStyle().titleBodySpacing) {
                Text("edit.playlist.name").foregroundStyle(.secondary)
                TextField("edit.playlist.placeholder", text: $name)
                    .textFieldStyle(.roundedBorder)
                if !servers.isEmpty {
                    CapsulePicker(label: "保存在", options: [""] + servers.map(\.id), selection: $serverID,
                                  displayName: { id in servers.first { $0.id == id }?.name ?? "资料库" })
                }
            }
        } footer: {
            AppPopupActionGroup {
                Button("edit.track.cancel") { dismiss() }
                    .buttonStyle(AppDialogGlassButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("context.new_playlist", action: savePlaylist)
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .frame(width: AppPopupStyle().width)
        .dismissTextEditingOnOutsideClick()
    }

    // MARK: - Actions

    private func savePlaylist() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else { return }

        Task {
            _ = await writes.createPlaylist(name: trimmedName, server: serverID.isEmpty ? nil : serverID)
            dismiss()
        }
    }
}
