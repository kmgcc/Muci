//
//  TrackListMultiselect.swift
//  kmgccc_player
//
//  A track list's selection mode: the toolbar button or held Command / Shift turns it
//  on, clicks pick rows, Shift picks a range. The list owns the IDs.
//

import Foundation
import Observation

@MainActor
@Observable
final class TrackListMultiselect {
    private(set) var selectedIDs: Set<UUID> = []
    private(set) var isActive = false
    /// A row drag is under way: held keys leave the mode as it is.
    var isDragActive = false

    @ObservationIgnored private var state = ListMultiselectState()
    @ObservationIgnored private var anchor: UUID?

    /// The toolbar button. Returns whether the mode is on afterwards.
    @discardableResult
    func toggle(isAllowed: Bool) -> Bool {
        guard isAllowed, state.toggleManually() else {
            clear()
            return false
        }
        sync()
        return true
    }

    func updateModifiers(held: Bool, isAllowed: Bool) {
        guard !isDragActive else { return }
        state.updateModifiers(held: held, hasSelection: !selectedIDs.isEmpty, isAllowed: isAllowed)
        sync()
    }

    /// The row menu's "Select multiple".
    func begin(at id: UUID) {
        state.beginPersistentSelection()
        selectedIDs.insert(id)
        anchor = id
        sync()
    }

    /// A click on a row while the mode is on; Shift extends from the last
    /// click, Command with Shift adds the range.
    func tap(_ id: UUID, extendingRange: Bool, orderedIDs: [UUID]) {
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

    func clear() {
        state.clear()
        selectedIDs = []
        anchor = nil
        sync()
    }

    /// Drops IDs no longer present in the list and exits temporary
    /// selection mode when nothing remains selected.
    func prune(to validIDs: Set<UUID>) {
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
    func selected(in orderedIDs: [UUID]) -> [UUID] {
        orderedIDs.filter { selectedIDs.contains($0) }
    }

    private func sync() {
        if isActive != state.isActive { isActive = state.isActive }
        if !isActive { anchor = nil }
    }
}
