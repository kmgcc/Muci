//
//  PlayerSurroundings.swift
//  kmgccc_player
//
//  What the player asks of the App around it.
//

import Foundation
import MuciModels

/// Set once at launch, before a library opens.
public struct PlayerSurroundings {
    /// The player answers to these before a playback session exists.
    var commandHandler: () -> (@MainActor (AppPlaybackCommand) -> Void)?
    /// Notes for crash reports: a command given while a source plays, and a
    /// change of source.
    var recordCommand: (CrashPlaybackCommand, PlaybackSource) -> Void
    var recordSourceChange: (PlaybackSource) -> Void
    /// A song has left; memory kept for it can go.
    var trimMemory: () -> Void
    /// The chosen skin draws a level meter in the window.
    var windowSkinShowsLevelMeter: () -> Bool
    /// The chosen skin draws the whole Now Playing page.
    var windowSkinHasScene: () -> Bool

    public init(
        commandHandler: @escaping () -> (@MainActor (AppPlaybackCommand) -> Void)?,
        recordCommand: @escaping (CrashPlaybackCommand, PlaybackSource) -> Void,
        recordSourceChange: @escaping (PlaybackSource) -> Void,
        trimMemory: @escaping () -> Void,
        windowSkinShowsLevelMeter: @escaping () -> Bool,
        windowSkinHasScene: @escaping () -> Bool
    ) {
        self.commandHandler = commandHandler
        self.recordCommand = recordCommand
        self.recordSourceChange = recordSourceChange
        self.trimMemory = trimMemory
        self.windowSkinShowsLevelMeter = windowSkinShowsLevelMeter
        self.windowSkinHasScene = windowSkinHasScene
    }

    public static var current: PlayerSurroundings {
        get {
            guard let installed else { preconditionFailure("The player was used before its surroundings were set") }
            return installed
        }
        set { installed = newValue }
    }
    private static var installed: PlayerSurroundings?
}
