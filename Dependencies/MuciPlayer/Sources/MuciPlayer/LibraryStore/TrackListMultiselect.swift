//
//  TrackListMultiselect.swift
//  kmgccc_player
//
//  A track list's selection mode: the toolbar button or held Command / Shift turns it
//  on, clicks pick rows, Shift picks a range. The list owns the IDs.
//

import Foundation
import MuciInterface
import MuciModels
import Observation

@MainActor
@Observable
public final class TrackListMultiselect {
    public private(set) var selectedIDs: Set<UUID> = []
    public private(set) var isActive = false
    /// A row drag is under way: held keys leave the mode as it is.
    public var isDragActive = false

    @ObservationIgnored private var state = ListMultiselectState()
    @ObservationIgnored private var anchor: UUID?

    /// The toolbar button. Returns whether the mode is on afterwards.
    @discardableResult
    public func toggle(isAllowed: Bool) -> Bool {
        guard isAllowed, state.toggleManually() else {
            clear()
            return false
        }
        sync()
        return true
    }

    public func updateModifiers(held: Bool, isAllowed: Bool) {
        guard !isDragActive else { return }
        state.updateModifiers(held: held, hasSelection: !selectedIDs.isEmpty, isAllowed: isAllowed)
        sync()
    }

    /// The row menu's "Select multiple".
    public func begin(at id: UUID) {
        state.beginPersistentSelection()
        selectedIDs.insert(id)
        anchor = id
        sync()
    }

    /// A click on a row while the mode is on; Shift extends from the last
    /// click, Command with Shift adds the range.
    public func tap(_ id: UUID, extendingRange: Bool, orderedIDs: [UUID]) {
        guard isActive else { return }
        if extendingRange, let range = ListMultiselectState.range(from: anchor, to: id, in: orderedIDs) {
            if LibraryRowInput.isCommandPressed {
                selectedIDs.formUnion(range)
            } else {
                selectedIDs = range
            }
            return
        }
        if selectedIDs.remove(id) == nil { selectedIDs.insert(id) }
        anchor = id
        state.reconcileSelection(hasSelection: !selectedIDs.isEmpty)
        sync()
    }

    public func clear() {
        state.clear()
        selectedIDs = []
        anchor = nil
        sync()
    }

    /// Drops IDs no longer present in the list and exits temporary
    /// selection mode when nothing remains selected.
    public func prune(to validIDs: Set<UUID>) {
        guard !selectedIDs.isEmpty || anchor != nil else { return }
        if let anchor, !validIDs.contains(anchor) {
            self.anchor = nil
        }
        let pruned = selectedIDs.intersection(validIDs)
        guard pruned != selectedIDs else { return }
        selectedIDs = pruned
        state.reconcileSelection(hasSelection: !selectedIDs.isEmpty)
        sync()
    }

    /// The selection in list order.
    public func selected(in orderedIDs: [UUID]) -> [UUID] {
        orderedIDs.filter { selectedIDs.contains($0) }
    }

    private func sync() {
        if isActive != state.isActive { isActive = state.isActive }
        if !isActive { anchor = nil }
    }
}
