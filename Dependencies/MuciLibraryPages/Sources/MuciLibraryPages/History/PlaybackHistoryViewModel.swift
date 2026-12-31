//
//  PlaybackHistoryViewModel.swift
//  myPlayer2
//
//  Shared state for the playback-history page and its AppKit toolbar.
//

import Foundation
import MuciInterface
import MuciModels
import MuciPlayer
import Observation

public enum PlaybackHistorySearchRange: String, CaseIterable, Identifiable, Sendable {
    case all
    case today
    case thisWeek
    case last15Days
    case thisMonth
    case thisYear

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "全部记录"
        case .today: return "今天"
        case .thisWeek: return "本周"
        case .last15Days: return "15天内"
        case .thisMonth: return "本月"
        case .thisYear: return "今年内"
        }
    }

    func lowerBound(from date: Date = Date(), calendar: Calendar = .current) -> Date? {
        let startOfToday = calendar.startOfDay(for: date)
        switch self {
        case .all:
            return nil
        case .today:
            return startOfToday
        case .thisWeek:
            return calendar.dateInterval(of: .weekOfYear, for: date)?.start
                ?? startOfToday
        case .last15Days:
            return calendar.date(byAdding: .day, value: -14, to: startOfToday)
        case .thisMonth:
            return calendar.dateInterval(of: .month, for: date)?.start
                ?? startOfToday
        case .thisYear:
            return calendar.dateInterval(of: .year, for: date)?.start
                ?? startOfToday
        }
    }
}

@Observable
@MainActor
public final class PlaybackHistoryViewModel {
    public internal(set) var items: [PlaybackHistoryItem] = []
    var olderItemsLoaded = false
    public internal(set) var olderItemCount = 0
    public internal(set) var isLoading = true
    public internal(set) var toolbarSectionTitle: String?

    public var searchText = ""
    public var searchRange: PlaybackHistorySearchRange = .all
    private var multiselectState = ListMultiselectState()
    public var isMultiselectMode: Bool { multiselectState.isActive }
    public internal(set) var selectedEventIDs: Set<UUID> = []

    /// Shift-range anchor. Event ID, never a track ID — mirrors
    /// `selectedEventIDs` semantics. Cleared when multiselect exits or when
    /// the anchored event is no longer in the loaded set.
    private(set) var selectionAnchorEventID: UUID?

    /// This is an event ID, never a track ID. Two sessions for the same song
    /// must remain independently selectable and independently highlightable.
    private(set) var activeEventID: UUID?
    private(set) var filterDate: Date?

    var hasActiveSearch: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var visibleItems: [PlaybackHistoryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBound = filterDate == nil ? searchRange.lowerBound() : nil

        return items.filter { item in
            if let filterDate,
               !Calendar.current.isDate(item.playedAt, inSameDayAs: filterDate) {
                return false
            }

            if let lowerBound, item.playedAt < lowerBound {
                return false
            }

            guard !query.isEmpty else { return true }
            return item.title.localizedCaseInsensitiveContains(query)
                || item.artist.localizedCaseInsensitiveContains(query)
                || item.album.localizedCaseInsensitiveContains(query)
        }
    }

    public var hasVisibleItems: Bool { !visibleItems.isEmpty }
    public var hasSelectedEvents: Bool { !selectedEventIDs.isEmpty }

    private static let displayLimit = 10_000

    func load(using store: PlaybackHistoryStore, filterDate: Date?) {
        // The library keeps every play; the page shows the newest ones.
        let limit = Self.displayLimit
        isLoading = true
        self.filterDate = filterDate.map { Calendar.current.startOfDay(for: $0) }

        if let filterDate = self.filterDate {
            items = store.fetchItems(on: filterDate)
            olderItemCount = 0
        } else if olderItemsLoaded || hasActiveSearch || searchRange != .all {
            if let lowerBound = searchRange.lowerBound() {
                items = store.fetchItems(from: lowerBound, limit: limit)
            } else {
                items = store.fetchItems(limit: limit)
            }
            olderItemCount = 0
        } else {
            let calendar = Calendar.current
            let currentWeekStart = calendar.dateInterval(of: .weekOfYear, for: Date())?.start
                ?? calendar.startOfDay(for: Date())
            let previousWeekStart = calendar.date(
                byAdding: .weekOfYear,
                value: -1,
                to: currentWeekStart
            ) ?? currentWeekStart
            items = store.fetchItems(from: previousWeekStart)
            olderItemCount = store.countItems(before: previousWeekStart)
            if items.isEmpty, olderItemCount > 0 {
                items = store.fetchItems(limit: limit)
                olderItemCount = 0
            }
        }

        let itemIDs = Set(items.map(\.id))
        selectedEventIDs.formIntersection(itemIDs)
        if let activeEventID, !itemIDs.contains(activeEventID) {
            self.activeEventID = nil
        }
        if let selectionAnchorEventID, !itemIDs.contains(selectionAnchorEventID) {
            self.selectionAnchorEventID = nil
        }
        isLoading = false
    }

    func setOlderItemsLoaded(_ isLoaded: Bool) {
        olderItemsLoaded = isLoaded
    }

    public func toggleMultiselectMode() {
        if !multiselectState.toggleManually() { clearMultiselectState() }
    }

    public func updateSelectionModifiers(held: Bool) {
        multiselectState.updateModifiers(
            held: held,
            hasSelection: !selectedEventIDs.isEmpty,
            isAllowed: hasVisibleItems
        )
        if !isMultiselectMode { selectionAnchorEventID = nil }
    }

    func clearMultiselectState() {
        multiselectState.clear()
        selectedEventIDs.removeAll()
        selectionAnchorEventID = nil
    }

    func toggleSelection(for eventID: UUID, extendingRange: Bool) {
        guard isMultiselectMode else { return }

        if extendingRange,
           let range = ListMultiselectState.range(
               from: selectionAnchorEventID, to: eventID, in: visibleItems.map(\.id)
           ) {
            if LibraryRowInput.isCommandPressed {
                selectedEventIDs.formUnion(range)
            } else {
                selectedEventIDs = range
            }
            return
        }

        if selectedEventIDs.contains(eventID) {
            selectedEventIDs.remove(eventID)
        } else {
            selectedEventIDs.insert(eventID)
        }
        selectionAnchorEventID = eventID
        multiselectState.reconcileSelection(hasSelection: !selectedEventIDs.isEmpty)
        if !isMultiselectMode { selectionAnchorEventID = nil }
    }

    func setActiveEvent(_ eventID: UUID) {
        activeEventID = eventID
    }

    func clearActiveEvent() {
        activeEventID = nil
    }

    @discardableResult
    func delete(eventIDs: some Collection<UUID>, using store: PlaybackHistoryStore) async -> Bool {
        let ids = Set(eventIDs)
        guard !ids.isEmpty else { return true }

        let didDelete = await store.delete(itemIDs: ids)
        guard didDelete else { return false }

        items.removeAll { ids.contains($0.id) }
        selectedEventIDs.subtract(ids)
        if let activeEventID, ids.contains(activeEventID) {
            self.activeEventID = nil
        }
        if let selectionAnchorEventID, ids.contains(selectionAnchorEventID) {
            self.selectionAnchorEventID = nil
        }
        if selectedEventIDs.isEmpty {
            clearMultiselectState()
        }
        return true
    }

    @discardableResult
    func delete(eventID: UUID, using store: PlaybackHistoryStore) async -> Bool {
        let didDelete = await store.delete(itemID: eventID)
        guard didDelete else { return false }
        selectedEventIDs.remove(eventID)
        if activeEventID == eventID {
            activeEventID = nil
        }
        if selectionAnchorEventID == eventID {
            selectionAnchorEventID = nil
        }
        items.removeAll { $0.id == eventID }
        return true
    }

    @discardableResult
    public func deleteSelected(using store: PlaybackHistoryStore) async -> Bool {
        let ids = selectedEventIDs
        guard !ids.isEmpty else { return true }
        let didDelete = await store.delete(itemIDs: ids)
        guard didDelete else { return false }
        items.removeAll { ids.contains($0.id) }
        if let activeEventID, ids.contains(activeEventID) {
            self.activeEventID = nil
        }
        selectionAnchorEventID = nil
        selectedEventIDs.removeAll()
        multiselectState.clear()
        return true
    }

    func notePlaybackTrackChanged(to trackID: UUID?) {
        guard let activeEventID,
              let activeItem = items.first(where: { $0.id == activeEventID })
        else { return }
        if trackID != activeItem.trackID {
            self.activeEventID = nil
        }
    }

    /// Tracks of the loaded items still in the library, read fresh on each
    /// load; the previous ones stay shown until the new ones arrive.
    private(set) var tracksByID: [UUID: Track] = [:]
    /// Songs looked up so far. A record that just arrived is not yet among
    /// them: it shows as a normal row, not as missing, until its song is read.
    private(set) var checkedTrackIDs: Set<UUID> = []

    public init() {}

    func resolveTracks(_ resolve: ([UUID]) async -> [Track]) async {
        let ids = Array(Set(items.map(\.trackID)))
        let found = await resolve(ids)
        tracksByID = Dictionary(found.map { ($0.id, $0) }) { first, _ in first }
        checkedTrackIDs = Set(ids)
    }

    /// A shown record's song can still play.
    public var canPlayVisibleItems: Bool {
        visibleItems.contains { tracksByID[$0.trackID].map { $0.availability != .missing } ?? false }
    }

    /// The toolbar's play item: the shown records' songs, each once,
    /// shuffled from a preference-weighted pick.
    public func playRandom(using playbackCoordinator: PlaybackCoordinator) {
        var seen = Set<UUID>()
        let queue = visibleItems.compactMap { item -> Track? in
            guard let track = tracksByID[item.trackID], track.availability != .missing,
                  seen.insert(track.id).inserted else { return nil }
            return track
        }
        guard let startTrack = playbackCoordinator.playRandomTracks(
            queue, libraryQueueSource: .librarySelection("playback-history")
        ) else { return }
        activeEventID = visibleItems.first(where: { $0.trackID == startTrack.id })?.id
    }
}
