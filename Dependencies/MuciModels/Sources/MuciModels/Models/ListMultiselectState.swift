import Foundation

/// The list owns selected IDs; this value only owns how selection mode began.
public nonisolated struct ListMultiselectState {
    public private(set) var isActive = false
    private(set) var isManual = false
    private(set) var modifiersHeld = false

    public init(isActive: Bool = false, isManual: Bool = false, modifiersHeld: Bool = false) {
        self.isActive = isActive
        self.isManual = isManual
        self.modifiersHeld = modifiersHeld
    }

    public mutating func updateModifiers(held: Bool, hasSelection: Bool, isAllowed: Bool) {
        modifiersHeld = held
        guard isAllowed else {
            clear()
            return
        }
        if held {
            isActive = true
        } else if !isManual && !hasSelection {
            isActive = false
        }
    }

    /// Clicking during temporary keyboard selection pins the mode. A later
    /// click, or any existing exit action, clears it.
    @discardableResult
    public mutating func toggleManually() -> Bool {
        if isActive && (isManual || !modifiersHeld) {
            clear()
        } else {
            isManual = true
            isActive = true
        }
        return isActive
    }

    public mutating func beginPersistentSelection() {
        isManual = true
        isActive = true
    }

    public mutating func reconcileSelection(hasSelection: Bool) {
        if !hasSelection && !isManual && !modifiersHeld { isActive = false }
    }

    public mutating func clear() {
        isActive = false
        isManual = false
        modifiersHeld = false
    }

    public static func range(from anchor: UUID?, to item: UUID, in orderedIDs: [UUID]) -> Set<UUID>? {
        guard let anchor,
              let start = orderedIDs.firstIndex(of: anchor),
              let end = orderedIDs.firstIndex(of: item) else { return nil }
        return Set(orderedIDs[min(start, end)...max(start, end)])
    }
}
