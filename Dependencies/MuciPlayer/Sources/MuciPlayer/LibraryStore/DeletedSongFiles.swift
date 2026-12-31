//
//  DeletedSongFiles.swift
//  kmgccc_player
//
//  What deleting a song does with its file.
//

import Foundation

/// What happens to the file of a song taken out of the library.
public enum DeletedSongFiles: CaseIterable {
    /// The library's own copy goes with the song.
    case deleted
    /// The file stays where it is.
    case kept
    /// The file moves to the Trash.
    case recycled

    /// The confirmation's last sentence.
    public var consequence: String {
        switch self {
        case .deleted: NSLocalizedString("delete.files_deleted", comment: "")
        case .kept: NSLocalizedString("delete.files_kept", comment: "")
        case .recycled: NSLocalizedString("delete.files_recycled", comment: "")
        }
    }
}
