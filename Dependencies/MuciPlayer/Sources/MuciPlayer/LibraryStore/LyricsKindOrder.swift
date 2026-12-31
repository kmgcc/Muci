//
//  LyricsKindOrder.swift
//  kmgccc_player
//
//  Which lyrics are worth more.
//

import MuciLibraryStore

public nonisolated enum LyricsKindOrder {
    /// v1's order of lyrics: timed words, then timed lines, then the rest.
    public static func quality(_ kind: LyricsKind?) -> Int {
        switch kind {
        case .wordSynced: 2
        case .lineSynced: 1
        case .plain, nil: 0
        }
    }
}
