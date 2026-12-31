//
//  LibraryRowInput.swift
//  myPlayer2
//
//  Shared row input helpers for library lists.
//

import AppKit

public enum LibraryRowInput {
    public static var selectionModifiersHeld: Bool {
        !(NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).intersection([.command, .shift]).isEmpty
    }

    public static var isCommandPressed: Bool {
        (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.command)
    }

    public static var isShiftPressed: Bool {
        if let currentEvent = NSApp.currentEvent {
            return currentEvent.modifierFlags.contains(.shift)
        }
        return NSEvent.modifierFlags.contains(.shift)
    }
}
