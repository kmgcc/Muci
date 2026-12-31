 //
//  AppKitMainToolbarController.swift
//  myPlayer2
//
//  NSToolbar for the AppKit main split template window.
//  Owns toolbar items and bridges actions to AppSession / hosted controllers.
//

import AppKit
import Combine
import MuciFoundation
import MuciInterface
import MuciLibraryPages
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciTheme
import Observation
import SwiftUI

@MainActor
final class AppKitMainToolbarController: NSObject,
    NSToolbarDelegate,
    NSToolbarItemValidation,
    AppKitMainToolbarSearchBridgeDelegate,
    AppKitMainToolbarSortMenuControllerDelegate,
    NSPopoverDelegate
{
    enum Identifier {
        // Toolbar configuration is scoped to each major content mode so a
        // home-only group cannot reappear beside the library actions.
        static let homeToolbar = NSToolbar.Identifier("AppKitMainToolbar.home")
        static let libraryToolbar = NSToolbar.Identifier("AppKitMainToolbar.library")
        static let historyToolbar = NSToolbar.Identifier("AppKitMainToolbar.history")
        static let otherToolbar = NSToolbar.Identifier("AppKitMainToolbar.other")
        static let fullscreenToolbar = NSToolbar.Identifier("AppKitMainToolbar.fullscreen")
        static let sidebarToggle = NSToolbarItem.Identifier("AppKitMainToolbar.sidebarToggle")
        static let homeNavPill = NSToolbarItem.Identifier("AppKitMainToolbar.homeNavPill")
        static let homeBack = NSToolbarItem.Identifier("AppKitMainToolbar.homeBack")
        static let homeForward = NSToolbarItem.Identifier("AppKitMainToolbar.homeForward")
        static let sort = NSToolbarItem.Identifier("AppKitMainToolbar.sort")
        static let pillGroup = NSToolbarItem.Identifier("AppKitMainToolbar.pillGroup")
        static let search = NSToolbarItem.Identifier("AppKitMainToolbar.search")
        static let lyricsToggle = NSToolbarItem.Identifier("AppKitMainToolbar.lyricsToggle")

        static let multiselect = NSToolbarItem.Identifier("AppKitMainToolbar.multiselect")
        static let play = NSToolbarItem.Identifier("AppKitMainToolbar.play")
        static let revealNowPlaying = NSToolbarItem.Identifier("AppKitMainToolbar.revealNowPlaying")
        static let `import` = NSToolbarItem.Identifier("AppKitMainToolbar.import")
        static let homePillGroup = NSToolbarItem.Identifier("AppKitMainToolbar.homePillGroup")
        static let historySectionTitle = NSToolbarItem.Identifier("AppKitMainToolbar.historySectionTitle")
    }

    private weak var splitViewController: AppKitMainSplitViewController?
    private weak var appSession: AppSessionHost?
    private weak var window: NSWindow?
    private var isAttachedToWindow = false
    private var isDetachingFromWindow = false
    private var attachmentGeneration = 0
    private var sessionObservationGeneration = 0
    private var observedStoreSession: ObservedStoreSession?

    private struct ObservedStoreSession: Equatable {
        let generation: UInt64
        let id: ObjectIdentifier
    }

    private weak var multiselectItem: NSToolbarItem?
    private var multiselectItems: [NSToolbarItem] = []
    private weak var playItem: NSToolbarItem?
    private weak var revealNowPlayingItem: NSToolbarItem?
    private var revealNowPlayingItems: [NSToolbarItem] = []
    private weak var importItem: NSToolbarItem?
    private weak var pillGroupItem: NSToolbarItemGroup?
    private weak var homePillGroupItem: NSToolbarItemGroup?
    private weak var historyDeleteItem: NSToolbarItem?
    private var historyDeleteItems: [NSToolbarItem] = []
    private weak var sidebarToggleItem: NSToolbarItem?
    private weak var lyricsToggleItem: NSToolbarItem?
    private weak var homeNavPillItem: NSToolbarItemGroup?
    private weak var homeBackItem: NSToolbarItem?
    private weak var homeForwardItem: NSToolbarItem?

    private var fullscreenModeCancellable: AnyCancellable?
    private var storeSessionCancellable: AnyCancellable?
    private var selectionModifierMonitor: ListSelectionModifierMonitor?
    private var featureTipPopover: NSPopover?
    private let itemFactory = AppKitMainToolbarItemFactory()
    private let searchBridge = AppKitMainToolbarSearchBridge()
    private let sortMenuController = AppKitMainToolbarSortMenuController()

    private var currentSession: StoreLibrarySession? {
        appSession?.storeSession
    }

    private var currentBrowse: LibraryBrowseModel? {
        currentSession?.browse
    }

    /// The track list page on screen, if any.
    private var currentTrackPage: StoreTrackListPage? {
        currentBrowse?.activeTrackPage
    }

    /// The selection mode of the list on screen: a track list, or All
    /// Playlists, All Albums or All Artists.
    private var currentListMultiselect: TrackListMultiselect? {
        guard let browse = currentBrowse else { return nil }
        if let page = browse.activeTrackPage, page.selection == browse.selection { return page.multiselect }
        if let page = browse.activeCollectionPage, page.selection == browse.selection { return page.multiselect }
        return nil
    }

    private var currentPlaybackCoordinator: PlaybackCoordinator? {
        appSession?.playbackCoordinator
    }

    private var currentPlayerVM: PlayerViewModel? {
        appSession?.playerVM
    }

    private var currentHistoryVM: PlaybackHistoryViewModel? {
        appSession?.playbackHistoryViewModel
    }

    private var isPlaybackHistoryMode: Bool {
        appSession?.uiState.contentMode == .playbackHistory
    }

    private var toolbarIdentifierForCurrentState: NSToolbar.Identifier {
        if FullscreenWindowManager.shared.isWindowedFullscreenActive {
            return Identifier.fullscreenToolbar
        }
        if isPlaybackHistoryMode {
            return Identifier.historyToolbar
        }
        guard appSession?.uiState.contentMode == .library else {
            return Identifier.otherToolbar
        }
        return isHomeLandingSelection ? Identifier.homeToolbar : Identifier.libraryToolbar
    }

    private var isHomeLandingSelection: Bool {
        currentBrowse?.selection == .home
    }

    private var toolbar: NSToolbar?

    init(splitViewController: AppKitMainSplitViewController, appSession: AppSessionHost) {
        self.splitViewController = splitViewController
        self.appSession = appSession
        super.init()
        // Helpers are strongly owned here and only point back through weak delegates.
        // They do not own window/toolbar lifecycle or start Observation loops.
        searchBridge.delegate = self
        sortMenuController.delegate = self
    }

    func attachToWindow(_ window: NSWindow) {
        attachToWindow(window, rebuildLayout: true)
    }

    func makeFreshToolbarForWindowAttach() -> NSToolbar {
        closeFeatureTipPopover()
        if let oldToolbar = toolbar {
            clearToolbarItemTargets(oldToolbar)
            oldToolbar.delegate = nil
            if window?.toolbar === oldToolbar {
                window?.toolbar = nil
            }
        }
        let freshToolbar = makeToolbar()
        toolbar = freshToolbar
        resetToolbarItemReferences()
        return freshToolbar
    }

    func attachToFreshToolbarWindow(_ window: NSWindow) {
        attachToWindow(window, rebuildLayout: false)
    }

    private func attachToWindow(_ window: NSWindow, rebuildLayout: Bool) {
        if self.window !== window {
            closeFeatureTipPopover()
            resetToolbarItemReferences()
        }
        self.window = window
        isDetachingFromWindow = false
        isAttachedToWindow = true
        attachmentGeneration += 1
        sessionObservationGeneration += 1
        storeSessionCancellable?.cancel()
        storeSessionCancellable = nil
        observedStoreSession = nil
        selectionModifierMonitor?.stop()
        selectionModifierMonitor = ListSelectionModifierMonitor(window: window) { [weak self] held in
            self?.updateSelectionModifiers(held: held)
        }
        // Start one-shot observation loops after the toolbar is installed in a live window.
        observeStoreSession()
        restartSessionDependentObservers()
        observeContentMode()
        observeLyricsVisibility()
        observeEmbeddedFullscreenMode()
        if rebuildLayout {
            applyToolbarLayoutForCurrentState()
        } else {
            reattachVisibleToolbarItemReferences()
            validateCurrentToolbarVisibleItems()
            syncVisibleToolbarItemPresentation()
        }
    }

    func detachFromWindow(_ window: NSWindow) {
        guard self.window === window else { return }
        isDetachingFromWindow = true
        isAttachedToWindow = false
        attachmentGeneration += 1
        sessionObservationGeneration += 1
        storeSessionCancellable?.cancel()
        storeSessionCancellable = nil
        observedStoreSession = nil
        selectionModifierMonitor?.stop()
        selectionModifierMonitor = nil
        closeFeatureTipPopover()
        fullscreenModeCancellable?.cancel()
        fullscreenModeCancellable = nil
        if let toolbar {
            clearToolbarItemTargets(toolbar)
            toolbar.delegate = nil
            if window.toolbar === toolbar {
                window.toolbar = nil
            }
        }
        resetToolbarItemReferences()
        toolbar = nil
        self.window = nil
        isDetachingFromWindow = false
    }

    func toggleMultiselectFromCommand() {
        let commandItem = multiselectItem ?? NSToolbarItem(itemIdentifier: Identifier.multiselect)
        handleToggleMultiselect(commandItem)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let appSession else { return true }

        let isLibraryMode = (appSession.uiState.contentMode == .library)
        let isHistoryMode = (appSession.uiState.contentMode == .playbackHistory)
        let browse = currentBrowse
        let hasLibrary = (browse != nil)
        let hasPlayback = (appSession.playbackCoordinator != nil)
        let isHomeSelection = isHomeLandingSelection
        let selection = browse?.selection

        switch item.itemIdentifier {
        case Identifier.sort:
            return isLibraryMode && hasLibrary && !isHomeSelection && selection != .folders
        case Identifier.search:
            return (isLibraryMode || isHistoryMode) && hasLibrary
        case Identifier.multiselect:
            if isHistoryMode { return currentHistoryVM?.hasVisibleItems == true }
            return isLibraryMode && canSelectInCurrentTrackPage
        case Identifier.play:
            if isHistoryMode { return hasPlayback && currentHistoryVM?.canPlayVisibleItems == true }
            guard isLibraryMode, hasLibrary, hasPlayback else { return false }
            if let page = currentTrackPage, selection?.trackScope != nil {
                return (page.summary.value?.count ?? 0) > 0
            }
            return selection != .folders
        case Identifier.revealNowPlaying:
            if isHistoryMode {
                return currentHistoryVM?.isMultiselectMode == true
                    && currentHistoryVM?.hasSelectedEvents == true
            }
            return isLibraryMode && hasLibrary && currentPlayerVM?.currentTrack != nil
        case Identifier.import:
            return (isLibraryMode || isHistoryMode) && hasLibrary
        case Identifier.pillGroup:
            if isHistoryMode {
                return hasLibrary
            }
            return isLibraryMode && hasLibrary && !isHomeSelection
        case Identifier.homePillGroup:
            return isLibraryMode && hasLibrary && isHomeSelection
        case Identifier.sidebarToggle, Identifier.lyricsToggle:
            return true
        case Identifier.homeNavPill:
            return canNavigateBack || canNavigateForward
        case Identifier.homeBack:
            return canNavigateBack
        case Identifier.homeForward:
            return canNavigateForward
        default:
            return true
        }
    }

    /// History and Now Playing always lead back to the library.
    private var canNavigateBack: Bool {
        guard let appSession else { return false }
        guard appSession.uiState.contentMode == .library else { return true }
        return currentBrowse?.backStack.isEmpty == false
    }

    private var canNavigateForward: Bool {
        appSession?.uiState.contentMode == .library && currentBrowse?.forwardStack.isEmpty == false
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if FullscreenWindowManager.shared.isWindowedFullscreenActive {
            return []
        }

        var identifiers: [NSToolbarItem.Identifier] = [
            Identifier.sidebarToggle,
            .sidebarTrackingSeparator,
            Identifier.homeNavPill,
            Identifier.homeBack,
            Identifier.homeForward,
        ]

        let isHistoryMode = isPlaybackHistoryMode
        let isLibraryMode = appSession?.uiState.contentMode == .library

        if isHistoryMode {
            identifiers += [
                Identifier.pillGroup,
                Identifier.multiselect,
                Identifier.play,
                Identifier.revealNowPlaying,
                Identifier.import,
                Identifier.historySectionTitle,
                Identifier.search,
            ]
        } else if isLibraryMode {
            if isHomeLandingSelection {
                identifiers += [
                    Identifier.homePillGroup,
                    Identifier.play,
                    Identifier.revealNowPlaying,
                    Identifier.import,
                    Identifier.search,
                ]
            } else {
                identifiers += [
                    Identifier.sort,
                    Identifier.pillGroup,
                    Identifier.multiselect,
                    Identifier.play,
                    Identifier.revealNowPlaying,
                    Identifier.import,
                    Identifier.search,
                ]
            }
        }
        identifiers += [
            .space,
            .flexibleSpace,
            Identifier.lyricsToggle,
            .inspectorTrackingSeparator,
        ]
        return identifiers
    }

    func toolbarImmovableItemIdentifiers(_ toolbar: NSToolbar) -> Set<NSToolbarItem.Identifier> {
        [
            .sidebarTrackingSeparator,
            .inspectorTrackingSeparator,
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        desiredToolbarIdentifiersForCurrentState()
    }

    private func baseLibraryToolbarIdentifiers() -> [NSToolbarItem.Identifier] {
        [
            Identifier.sidebarToggle,
            .sidebarTrackingSeparator,
            Identifier.homeNavPill,
            Identifier.sort,
            Identifier.pillGroup,
            .flexibleSpace,
            Identifier.search,
            Identifier.lyricsToggle,
            .inspectorTrackingSeparator,
        ]
    }

    private func playbackHistoryToolbarIdentifiers() -> [NSToolbarItem.Identifier] {
        [
            Identifier.sidebarToggle,
            .sidebarTrackingSeparator,
            Identifier.homeNavPill,
            Identifier.pillGroup,
            Identifier.historySectionTitle,
            .flexibleSpace,
            Identifier.search,
            Identifier.lyricsToggle,
            .inspectorTrackingSeparator,
        ]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let isHistoryMode = isPlaybackHistoryMode
        let context = AppKitMainToolbarItemFactory.Context(
            isSidebarVisible: appSession?.uiState.sidebarVisible == true,
            isLyricsVisible: appSession?.uiState.lyricsVisible == true,
            isPlaybackHistoryMode: isHistoryMode,
            isHomeLandingSelection: isHomeLandingSelection,
            isMultiselectMode: isHistoryMode
                ? currentHistoryVM?.isMultiselectMode == true
                : currentListMultiselect?.isActive == true,
            generation: attachmentGeneration,
            splitView: splitViewController?.splitView,
            historyViewModel: currentHistoryVM
        )
        let actions = AppKitMainToolbarItemFactory.Actions(
            target: self,
            sidebarToggle: #selector(handleSidebarToggle(_:)),
            homeNavigation: #selector(handleHomeNavPillAction(_:)),
            pillGroup: #selector(handlePillGroupAction(_:)),
            homePillGroup: #selector(handleHomePillGroupAction(_:)),
            pillItem: #selector(handlePillItemAction(_:)),
            lyricsToggle: #selector(handleLyricsToggle(_:))
        )
        guard let item = itemFactory.makeItem(
            identifier: itemIdentifier,
            context: context,
            actions: actions,
            sortMenu: sortMenuController.menu,
            searchBridge: searchBridge
        ) else {
            return nil
        }

        attachToolbarItemReference(item)
        syncVisibleToolbarItemPresentation()
        return item
    }

    // MARK: - Search and Sort Bridges

    func toolbarSortMenuContext(
        _ controller: AppKitMainToolbarSortMenuController
    ) -> (browse: LibraryBrowseModel, generation: Int)? {
        guard isCurrentToolbarAttached, let browse = currentBrowse else { return nil }
        return (browse, attachmentGeneration)
    }

    func toolbarSortMenuControllerDidChangeOrder(_ controller: AppKitMainToolbarSortMenuController, generation: Int) {
        guard isCurrentAttachment(generation) else { return }
        validateCurrentToolbarVisibleItems()
    }

    func toolbarSearchBridge(
        _ bridge: AppKitMainToolbarSearchBridge,
        didChangeText text: String,
        generation: Int
    ) {
        guard isCurrentAttachment(generation) else { return }
        if isPlaybackHistoryMode {
            currentHistoryVM?.searchText = text
            syncMultiselectItemPresentation()
            validateCurrentToolbarVisibleItems()
            return
        }
        if let browse = currentBrowse {
            if browse.selection == .folders {
                browse.folderSearchText = text
            } else {
                browse.searchText = text
            }
        }
        syncMultiselectItemPresentation()
        validateCurrentToolbarVisibleItems()
    }

    func toolbarSearchBridgeDidBeginEditing(
        _ bridge: AppKitMainToolbarSearchBridge,
        generation: Int
    ) {
        guard isCurrentAttachment(generation) else { return }
        validateCurrentToolbarVisibleItems()
    }

    func toolbarSearchBridge(
        _ bridge: AppKitMainToolbarSearchBridge,
        didSelectHistoryRange range: PlaybackHistorySearchRange,
        generation: Int
    ) {
        guard isCurrentAttachment(generation), let historyVM = currentHistoryVM else { return }
        historyVM.searchRange = range
        syncHistorySearchRangePresentation()
        validateCurrentToolbarVisibleItems()
    }

    @objc
    private func handleSidebarToggle(_ sender: NSToolbarItem) {
        guard isCurrentToolbarAttached else { return }
        guard let splitViewController else { return }
        splitViewController.setSidebarVisible(!splitViewController.isSidebarVisible)
        syncSidebarToggleItemPresentation()
    }

    @objc
    private func handleLyricsToggle(_ sender: NSToolbarItem) {
        guard isCurrentToolbarAttached else { return }
        guard let splitViewController else { return }
        splitViewController.toggleLyricsVisibility()
        syncLyricsToggleItemPresentation()
    }

    @objc
    private func handleToggleMultiselect(_ sender: NSToolbarItem) {
        if isPlaybackHistoryMode {
            guard let historyVM = currentHistoryVM, historyVM.hasVisibleItems else { return }
            historyVM.toggleMultiselectMode()
        } else {
            guard let multiselect = currentListMultiselect else { return }
            multiselect.toggle(isAllowed: canSelectInCurrentTrackPage)
            if multiselect.isActive {
                let generation = attachmentGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrentAttachment(generation) else { return }
                    self.showShiftRangeSelectionTipIfNeeded()
                }
            } else {
                closeFeatureTipPopover()
            }
        }
        syncMultiselectItemPresentation()
        syncHistoryDeleteItemPresentation()
        validateCurrentToolbarVisibleItems()
    }

    /// The page on screen is a track list with songs, or a collection
    /// list with rows.
    private var canSelectInCurrentTrackPage: Bool {
        guard let browse = currentBrowse else { return false }
        if let page = browse.activeTrackPage, page.selection == browse.selection { return page.ids?.isEmpty == false }
        if let page = browse.activeCollectionPage, page.selection == browse.selection { return page.itemCount > 0 }
        return false
    }

    private func updateSelectionModifiers(held: Bool) {
        guard isAttachedToWindow else { return }
        currentHistoryVM?.updateSelectionModifiers(held: isPlaybackHistoryMode && held)
        if appSession?.uiState.contentMode == .library {
            currentListMultiselect?.updateModifiers(held: held, isAllowed: canSelectInCurrentTrackPage)
        } else {
            currentListMultiselect?.updateModifiers(held: false, isAllowed: false)
        }
        syncMultiselectItemPresentation()
        syncHistoryDeleteItemPresentation()
    }

    private func showShiftRangeSelectionTipIfNeeded() {
        AppPromptCoordinator.shared.requestTip(.shiftRangeSelection) { [weak self] in
            self?.presentShiftRangeSelectionTipNow() ?? false
        }
    }

    private func presentShiftRangeSelectionTipNow() -> Bool {
        guard featureTipPopover?.isShown != true else { return false }
        guard let anchor = multiselectTipAnchor() else { return false }

        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.animates = true
        popover.contentSize = NSSize(width: 320, height: 160)
        popover.contentViewController = NSHostingController(
            rootView: ShiftRangeSelectionTipView { [weak self] in
                FeatureTipStore.shared.markDismissed(.shiftRangeSelection)
                self?.featureTipPopover?.performClose(nil)
                self?.featureTipPopover = nil
                AppPromptCoordinator.shared.finishTip(.shiftRangeSelection)
            }
        )
        popover.delegate = self

        featureTipPopover = popover
        popover.show(relativeTo: anchor.rect, of: anchor.view, preferredEdge: .minY)
        return true
    }

    private func closeFeatureTipPopover() {
        featureTipPopover?.close()
        featureTipPopover = nil
        AppPromptCoordinator.shared.finishTip(.shiftRangeSelection)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover,
              popover === featureTipPopover
        else { return }
        featureTipPopover = nil
        AppPromptCoordinator.shared.finishTip(.shiftRangeSelection)
    }

    private func multiselectAnchorRect(in view: NSView) -> NSRect {
        if let segmentedControl = view as? NSSegmentedControl {
            let segmentCount = max(segmentedControl.segmentCount, 1)
            return NSRect(
                x: segmentedControl.bounds.minX,
                y: segmentedControl.bounds.minY,
                width: segmentedControl.bounds.width / CGFloat(segmentCount),
                height: segmentedControl.bounds.height
            )
        }

        let segmentWidth = max(view.bounds.width / 4, 28)
        return NSRect(
            x: view.bounds.minX,
            y: view.bounds.minY,
            width: segmentWidth,
            height: view.bounds.height
        )
    }

    private func multiselectTipAnchor() -> (view: NSView, rect: NSRect)? {
        if let itemView = multiselectItem?.view {
            return (itemView, itemView.bounds)
        }

        if let groupView = pillGroupItem?.view {
            return (groupView, multiselectAnchorRect(in: groupView))
        }

        guard pillGroupItem != nil else { return nil }

        guard let rootView = window?.contentView?.superview ?? window?.contentView else { return nil }
        if let segmentedControl = firstSubview(
            in: rootView,
            matching: { view in
                guard let control = view as? NSSegmentedControl else { return false }
                return control.segmentCount == 4
            }
        ) as? NSSegmentedControl {
            return (segmentedControl, multiselectAnchorRect(in: segmentedControl))
        }

        if let toolbarView = firstSubview(
            in: rootView,
            matching: { view in
                let className = String(describing: type(of: view))
                return className.localizedCaseInsensitiveContains("toolbar")
                    && view.bounds.width > 80
                    && view.bounds.height > 20
            }
        ) {
            let width = min(toolbarView.bounds.width, 360)
            let rect = NSRect(
                x: toolbarView.bounds.midX - width / 2,
                y: toolbarView.bounds.minY,
                width: width,
                height: toolbarView.bounds.height
            )
            return (toolbarView, rect)
        }

        guard let contentView = window?.contentView else { return nil }
        let width = min(contentView.bounds.width - 32, 320)
        let rect = NSRect(
            x: contentView.bounds.minX + 16,
            y: contentView.bounds.maxY - 1,
            width: max(width, 80),
            height: 1
        )
        return (contentView, rect)
    }

    private func firstSubview(
        in view: NSView,
        matching predicate: (NSView) -> Bool
    ) -> NSView? {
        if predicate(view) { return view }
        for subview in view.subviews {
            if let match = firstSubview(in: subview, matching: predicate) {
                return match
            }
        }
        return nil
    }

    @objc
    private func handlePlayFromToolbar(_ sender: NSToolbarItem) {
        if isPlaybackHistoryMode {
            guard let historyVM = currentHistoryVM, let coordinator = currentPlaybackCoordinator else { return }
            historyVM.playRandom(using: coordinator)
            syncRevealNowPlayingItemPresentation()
            validateCurrentToolbarVisibleItems()
            return
        }
        guard let session = currentSession, let browse = currentBrowse,
              let playback = session.playback else { return }
        let selection = browse.selection
        let page = currentTrackPage
        Task { @MainActor in
            do {
                if let page, page.selection == selection, page.multiselect.isActive, !page.multiselect.selectedIDs.isEmpty {
                    // The selection plays in list order.
                    try await page.playSelection()
                } else if selection.trackScope != nil, let page, page.selection == selection {
                    try await page.playAll()
                } else {
                    // Home and the collection pages shuffle the whole library.
                    try await StoreTrackListPage.shuffle(
                        .all, source: .librarySelection(selection.queueIdentity), session: session,
                        playback: .session(session))
                }
            } catch {
                Log.error("[Toolbar] play failed: \(error)", category: .audio)
            }
            _ = playback
        }
    }

    @objc
    private func handleDeleteHistoryFromToolbar(_ sender: NSToolbarItem) {
        guard isPlaybackHistoryMode,
              let historyVM = currentHistoryVM,
              historyVM.hasSelectedEvents,
              let historyStore = appSession?.playbackHistoryStore
        else { return }

        Task { [weak self] in
            await historyVM.deleteSelected(using: historyStore)
            self?.syncMultiselectItemPresentation()
            self?.syncHistoryDeleteItemPresentation()
            self?.validateCurrentToolbarVisibleItems()
        }
    }

    @objc
    private func handleRevealNowPlaying(_ sender: NSToolbarItem) {
        guard let browse = currentBrowse, let playerVM = currentPlayerVM,
              let track = playerVM.currentTrack else { return }
        browse.reveal(track.id.uuidString, in: Self.revealTarget(for: playerVM.activeLibraryQueueSource))
        appSession?.uiState.showLibrary()
        syncSearchPlaceholder()
        validateCurrentToolbarVisibleItems()
    }

    /// The page the playing queue came from when it is a track list,
    /// else All Songs.
    static func revealTarget(for source: LibraryQueueSource?) -> BrowseSelection {
        source?.list ?? .allSongs
    }

    @objc
    private func handleImportToPlaylist(_ sender: NSToolbarItem) {
        guard let importer = appSession?.storeSession?.importer else { return }
        Task { await importer.importFromPicker() }
    }

    @objc
    private func handlePillItemAction(_ sender: NSToolbarItem) {
        switch sender.itemIdentifier {
        case Identifier.multiselect:
            handleToggleMultiselect(sender)
        case Identifier.play:
            handlePlayFromToolbar(sender)
        case Identifier.revealNowPlaying:
            if isPlaybackHistoryMode {
                handleDeleteHistoryFromToolbar(sender)
            } else {
                handleRevealNowPlaying(sender)
            }
        case Identifier.import:
            handleImportToPlaylist(sender)
        default:
            break
        }
    }

    @objc
    private func handleHomeNavPillAction(_ sender: Any) {
        let selectedIndex: Int
        if let group = sender as? NSToolbarItemGroup {
            selectedIndex = group.selectedIndex
        } else if let segmentedControl = sender as? NSSegmentedControl {
            selectedIndex = segmentedControl.selectedSegment
        } else if let item = sender as? NSToolbarItem {
            switch item.itemIdentifier {
            case Identifier.homeBack:
                selectedIndex = 0
            case Identifier.homeForward:
                selectedIndex = 1
            default:
                selectedIndex = -1
            }
        } else {
            selectedIndex = homeNavPillItem?.selectedIndex ?? -1
        }
        guard let appSession else { return }

        if isPlaybackHistoryMode {
            switch selectedIndex {
            case 0:
                if appSession.uiState.playbackHistoryDate != nil {
                    appSession.uiState.showPlaybackHistory()
                } else {
                    appSession.uiState.showLibrary()
                }
            default:
                break
            }
            syncHomeNavPillPresentation()
            validateCurrentToolbarVisibleItems()
            return
        }

        if appSession.uiState.contentMode == .nowPlaying {
            if selectedIndex == 0 { appSession.uiState.showLibrary() }
            return
        }

        switch selectedIndex {
        case 0:
            currentBrowse?.goBack()
        case 1:
            currentBrowse?.goForward()
        default:
            break
        }
        syncHomeNavPillPresentation()
        validateCurrentToolbarVisibleItems()
    }

    private func syncHomeNavPillPresentation() {
        let canGoBack = canNavigateBack
        let canGoForward = canNavigateForward
        homeBackItem?.isEnabled = canGoBack
        homeForwardItem?.isEnabled = canGoForward
        AppKitMainToolbarPresentation.syncHomeNavigation(
            group: homeNavPillItem,
            canGoBack: canGoBack,
            canGoForward: canGoForward
        )
    }

    @objc
    private func handlePillGroupAction(_ sender: Any) {
        let selectedIndex: Int
        if let group = sender as? NSToolbarItemGroup {
            selectedIndex = group.selectedIndex
        } else if let segmentedControl = sender as? NSSegmentedControl {
            selectedIndex = segmentedControl.selectedSegment
        } else {
            selectedIndex = pillGroupItem?.selectedIndex ?? -1
        }

        switch selectedIndex {
        case 0:
            handleToggleMultiselect(multiselectItem ?? NSToolbarItem(itemIdentifier: Identifier.multiselect))
        case 1:
            handlePlayFromToolbar(playItem ?? NSToolbarItem(itemIdentifier: Identifier.play))
        case 2:
            if isPlaybackHistoryMode {
                handleDeleteHistoryFromToolbar(
                    historyDeleteItem ?? NSToolbarItem(itemIdentifier: Identifier.revealNowPlaying)
                )
            } else {
                handleRevealNowPlaying(
                    revealNowPlayingItem ?? NSToolbarItem(itemIdentifier: Identifier.revealNowPlaying)
                )
            }
        case 3:
            handleImportToPlaylist(importItem ?? NSToolbarItem(itemIdentifier: Identifier.import))
        default:
            break
        }
    }

    @objc
    private func handleHomePillGroupAction(_ sender: Any) {
        let selectedIndex: Int
        if let group = sender as? NSToolbarItemGroup {
            selectedIndex = group.selectedIndex
        } else if let segmentedControl = sender as? NSSegmentedControl {
            selectedIndex = segmentedControl.selectedSegment
        } else {
            selectedIndex = homePillGroupItem?.selectedIndex ?? -1
        }

        switch selectedIndex {
        case 0:
            handlePlayFromToolbar(playItem ?? NSToolbarItem(itemIdentifier: Identifier.play))
        case 1:
            handleRevealNowPlaying(
                revealNowPlayingItem ?? NSToolbarItem(itemIdentifier: Identifier.revealNowPlaying)
            )
        case 2:
            handleImportToPlaylist(importItem ?? NSToolbarItem(itemIdentifier: Identifier.import))
        default:
            break
        }
    }

    private func syncMultiselectItemPresentation() {
        let isHistory = isPlaybackHistoryMode
        let isOn = isHistory
            ? currentHistoryVM?.isMultiselectMode == true
            : currentListMultiselect?.isActive == true
        let isEnabled = isHistory
            ? currentHistoryVM?.hasVisibleItems == true
            : appSession?.uiState.contentMode == .library && canSelectInCurrentTrackPage
        for item in multiselectItems {
            AppKitMainToolbarPresentation.syncMultiselect(item: item, isOn: isOn, isEnabled: isEnabled)
        }
        syncMultiselectSegmentImage()
    }

    /// The expanded group draws its own segmented control and does not always
    /// pick up a subitem's new image, so the segment is updated as well.
    private func syncMultiselectSegmentImage() {
        guard pillGroupItem != nil else { return }
        guard let image = multiselectItem?.image,
              let rootView = window?.contentView?.superview ?? window?.contentView,
              let control = firstSubview(in: rootView, matching: { view in
                  (view as? NSSegmentedControl)?.segmentCount == 4
              }) as? NSSegmentedControl
        else { return }
        if control.image(forSegment: 0) !== image {
            control.setImage(image, forSegment: 0)
        }
    }

    private func syncHistoryDeleteItemPresentation() {
        let isEnabled = isPlaybackHistoryMode
            && currentHistoryVM?.isMultiselectMode == true
            && currentHistoryVM?.hasSelectedEvents == true
        for item in historyDeleteItems {
            AppKitMainToolbarPresentation.syncHistoryDelete(item: item, isEnabled: isEnabled)
        }
    }

    private func syncRevealNowPlayingItemPresentation() {
        let isEnabled = currentPlayerVM?.currentTrack != nil
        for item in revealNowPlayingItems {
            AppKitMainToolbarPresentation.syncRevealNowPlaying(item: item, isEnabled: isEnabled)
        }
    }

    private func syncSearchFieldFromModel() {
        if isPlaybackHistoryMode {
            searchBridge.sync(
                text: currentHistoryVM?.searchText ?? "",
                placeholder: searchPlaceholder,
                historyRange: currentHistoryVM?.searchRange
            )
            return
        }
        searchBridge.sync(
            text: (currentBrowse?.selection == .folders ? currentBrowse?.folderSearchText : currentBrowse?.searchText) ?? "",
            placeholder: searchPlaceholder,
            historyRange: nil
        )
    }

    private func syncSearchPlaceholder() {
        searchBridge.syncPlaceholder(searchPlaceholder)
    }

    private var searchPlaceholder: String {
        if isPlaybackHistoryMode {
            return "在最近播放记录中搜索"
        }
        switch currentBrowse?.selection {
        case .home, .allSongs:
            return "在所有歌曲中搜索"
        case .folders:
            if let title = currentBrowse?.folderSearchScope?.title,
               !title.isEmpty {
                return "在\(title)中搜索"
            }
            return "在音乐来源中搜索"
        case .allPlaylists:
            return "在所有播放列表中搜索"
        case .playlist:
            return "在播放列表中搜索"
        case .album:
            return "在专辑中搜索"
        case .artist:
            return "在歌手中搜索"
        case .allAlbums:
            return "在所有专辑中搜索"
        case .allArtists:
            return "在所有歌手中搜索"
        case nil:
            return "在播放列表中搜索"
        }
    }

    private func syncHistorySearchRangePresentation() {
        guard let range = currentHistoryVM?.searchRange else { return }
        searchBridge.syncHistoryRangePresentation(range)
    }

    private func resignSearchFocusIfNeeded() {
        searchBridge.resignFocusIfNeeded(fallbackWindow: window)
    }

    private func syncSidebarToggleItemPresentation() {
        AppKitMainToolbarPresentation.syncSidebarToggle(
            item: sidebarToggleItem,
            isSidebarVisible: appSession?.uiState.sidebarVisible == true
        )
    }

    private func syncLyricsToggleItemPresentation() {
        let uiState = appSession?.uiState
        AppKitMainToolbarPresentation.syncLyricsToggle(
            item: lyricsToggleItem,
            isLyricsVisible: uiState.map {
                $0.usesSkinScene ? $0.skinSceneLyricsVisible : $0.lyricsVisible
            } ?? false
        )
    }

    private func observeStoreSession() {
        guard isCurrentToolbarAttached, let appSession else { return }
        let generation = attachmentGeneration
        observedStoreSession = appSession.storeSession.map {
            ObservedStoreSession(generation: $0.generation, id: ObjectIdentifier($0))
        }
        storeSessionCancellable?.cancel()
        storeSessionCancellable = appSession.$storeSession
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isCurrentAttachment(generation) else { return }
                let next = self.appSession?.storeSession.map {
                    ObservedStoreSession(generation: $0.generation, id: ObjectIdentifier($0))
                }
                guard next != self.observedStoreSession else { return }
                self.observedStoreSession = next
                self.restartSessionDependentObservers()
                self.applyToolbarLayoutForCurrentState()
                self.syncVisibleToolbarItemPresentation()
                self.validateCurrentToolbarVisibleItems()
            }
    }

    private func restartSessionDependentObservers() {
        sessionObservationGeneration += 1
        observeSearchText()
        observeMultiselectState()
        observeLibrarySearchResetTrigger()
        observeHomeNavigationState()
        observeToolbarState()
        observeNowPlayingRevealState()
    }

    private func observeSearchText() {
        guard isCurrentToolbarAttached else { return }
        let generation = attachmentGeneration
        let sessionGeneration = sessionObservationGeneration
        let historyVM = isPlaybackHistoryMode ? currentHistoryVM : nil
        let browse = currentBrowse
        withObservationTracking {
            if let historyVM {
                _ = historyVM.searchText
            } else if let browse {
                _ = browse.selection
                _ = browse.searchText
                _ = browse.folderSearchText
                _ = browse.folderSearchScope
            }
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentSessionObservation(generation, sessionGeneration) else { return }
                self.syncSearchFieldFromModel()
                self.syncSearchPlaceholder()
                self.validateCurrentToolbarVisibleItems()
                self.observeSearchText()
            }
        }
    }

    private func observeMultiselectState() {
        guard isCurrentToolbarAttached else { return }
        let historyVM = isPlaybackHistoryMode ? currentHistoryVM : nil
        let browse = isPlaybackHistoryMode ? nil : currentBrowse
        let uiState = appSession?.uiState
        let generation = attachmentGeneration
        let sessionGeneration = sessionObservationGeneration
        withObservationTracking {
            // History and library pages each have their own selection.
            _ = uiState?.contentMode
            _ = historyVM?.isMultiselectMode
            _ = historyVM?.selectedEventIDs.count
            _ = browse?.selection
            let page = browse?.activeTrackPage
            _ = page?.multiselect.isActive
            _ = page?.multiselect.selectedIDs.count
            _ = page?.ids?.isEmpty
            let collection = browse?.activeCollectionPage
            _ = collection?.multiselect.isActive
            _ = collection?.itemCount
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentSessionObservation(generation, sessionGeneration) else { return }
                self.syncMultiselectItemPresentation()
                self.syncHistoryDeleteItemPresentation()
                self.validateCurrentToolbarVisibleItems()
                self.observeMultiselectState()
            }
        }
    }

    private func observeContentMode() {
        guard isCurrentToolbarAttached else { return }
        guard let uiState = appSession?.uiState else { return }
        let generation = attachmentGeneration
        withObservationTracking {
            _ = uiState.contentMode
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentAttachment(generation) else { return }
                self.applyToolbarLayoutForCurrentState()
                self.syncSidebarToggleItemPresentation()
                self.syncSearchPlaceholder()
                self.validateCurrentToolbarVisibleItems()
                self.observeContentMode()
            }
        }
    }

    private func observeLyricsVisibility() {
        guard isCurrentToolbarAttached else { return }
        guard let uiState = appSession?.uiState else { return }
        let generation = attachmentGeneration
        withObservationTracking {
            _ = uiState.lyricsVisible
            _ = uiState.skinSceneLyricsVisible
            _ = uiState.usesSkinScene
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentAttachment(generation) else { return }
                self.syncLyricsToggleItemPresentation()
                self.validateCurrentToolbarVisibleItems()
                self.observeLyricsVisibility()
            }
        }
    }

    private func observeEmbeddedFullscreenMode() {
        guard isCurrentToolbarAttached else { return }
        let generation = attachmentGeneration
        fullscreenModeCancellable = FullscreenWindowManager.shared.$presentationMode
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isCurrentAttachment(generation) else { return }
                self.applyToolbarLayoutForCurrentState()
            }
    }

    private var isCurrentToolbarAttached: Bool {
        guard isAttachedToWindow, !isDetachingFromWindow else { return false }
        guard let window, let toolbar else { return false }
        return window.toolbar === toolbar
    }

    private func isCurrentAttachment(_ generation: Int) -> Bool {
        generation == attachmentGeneration && isCurrentToolbarAttached
    }

    private func isCurrentSessionObservation(_ attachmentGen: Int, _ sessionGen: Int) -> Bool {
        sessionGen == sessionObservationGeneration && isCurrentAttachment(attachmentGen)
    }

    private func validateCurrentToolbarVisibleItems() {
        guard isCurrentToolbarAttached, let toolbar else { return }
        toolbar.validateVisibleItems()
    }

    private func applyToolbarLayoutForCurrentState() {
        guard isCurrentToolbarAttached, let window, let currentToolbar = toolbar else { return }
        // Item order is user-owned once customization is enabled. The mode-specific
        // toolbar identifier is the only reason to replace the current toolbar.
        guard currentToolbar.identifier != toolbarIdentifierForCurrentState else {
            reattachVisibleToolbarItemReferences()
            validateCurrentToolbarVisibleItems()
            syncVisibleToolbarItemPresentation()
            return
        }

        let searchSelection = searchBridge.editingSelection(in: window)
        closeFeatureTipPopover()
        clearToolbarItemTargets(currentToolbar)
        currentToolbar.delegate = nil
        resetToolbarItemReferences()

        let freshToolbar = makeToolbar()
        toolbar = freshToolbar
        window.toolbar = freshToolbar

        reattachVisibleToolbarItemReferences()
        validateCurrentToolbarVisibleItems()
        syncVisibleToolbarItemPresentation()
        if let searchSelection { searchBridge.restoreEditingSelection(searchSelection, in: window) }
    }

    private func resetToolbarItemReferences() {
        searchBridge.resetReferences()
        multiselectItem = nil
        multiselectItems.removeAll(keepingCapacity: true)
        playItem = nil
        revealNowPlayingItem = nil
        revealNowPlayingItems.removeAll(keepingCapacity: true)
        importItem = nil
        pillGroupItem = nil
        homePillGroupItem = nil
        historyDeleteItem = nil
        historyDeleteItems.removeAll(keepingCapacity: true)
        sidebarToggleItem = nil
        lyricsToggleItem = nil
        homeNavPillItem = nil
        homeBackItem = nil
        homeForwardItem = nil
    }

    private func reattachVisibleToolbarItemReferences() {
        guard isCurrentToolbarAttached, let toolbar else {
            resetToolbarItemReferences()
            return
        }
        resetToolbarItemReferences()

        for item in toolbar.items {
            attachToolbarItemReference(item)
        }
    }

    private func attachToolbarItemReference(_ item: NSToolbarItem) {
        switch item.itemIdentifier {
        case Identifier.sidebarToggle:
            item.target = self
            item.action = #selector(handleSidebarToggle(_:))
            item.autovalidates = false
            item.isEnabled = true
            sidebarToggleItem = item

        case Identifier.lyricsToggle:
            item.target = self
            item.action = #selector(handleLyricsToggle(_:))
            item.autovalidates = false
            item.isEnabled = true
            lyricsToggleItem = item

        case Identifier.search:
            searchBridge.attach(to: item, generation: attachmentGeneration)

        case Identifier.pillGroup:
            guard let group = item as? NSToolbarItemGroup else { return }
            group.target = self
            group.action = #selector(handlePillGroupAction(_:))
            group.autovalidates = false
            group.isEnabled = true
            pillGroupItem = group
            if group.subitems.indices.contains(0) {
                multiselectItem = group.subitems[0]
                multiselectItems.append(group.subitems[0])
            }
            if group.subitems.indices.contains(1) {
                playItem = group.subitems[1]
            }
            if group.subitems.indices.contains(2) {
                if isPlaybackHistoryMode {
                    historyDeleteItem = group.subitems[2]
                    historyDeleteItems.append(group.subitems[2])
                } else {
                    revealNowPlayingItem = group.subitems[2]
                    revealNowPlayingItems.append(group.subitems[2])
                }
            }
            if group.subitems.indices.contains(3) {
                importItem = group.subitems[3]
            }

        case Identifier.homePillGroup:
            guard let group = item as? NSToolbarItemGroup else { return }
            group.target = self
            group.action = #selector(handleHomePillGroupAction(_:))
            group.autovalidates = false
            group.isEnabled = true
            homePillGroupItem = group
            if group.subitems.indices.contains(0) {
                playItem = group.subitems[0]
            }
            if group.subitems.indices.contains(1) {
                revealNowPlayingItem = group.subitems[1]
                revealNowPlayingItems.append(group.subitems[1])
            }
            if group.subitems.indices.contains(2) {
                importItem = group.subitems[2]
            }

        case Identifier.homeNavPill:
            guard let group = item as? NSToolbarItemGroup else { return }
            group.target = self
            group.action = #selector(handleHomeNavPillAction(_:))
            group.autovalidates = false
            group.isEnabled = true
            homeNavPillItem = group

        case Identifier.multiselect, Identifier.play, Identifier.revealNowPlaying, Identifier.import:
            item.target = self
            item.action = #selector(handlePillItemAction(_:))
            item.autovalidates = false
            switch item.itemIdentifier {
            case Identifier.multiselect:
                if multiselectItem == nil { multiselectItem = item }
                multiselectItems.append(item)
            case Identifier.play:
                if playItem == nil { playItem = item }
            case Identifier.revealNowPlaying:
                if isPlaybackHistoryMode {
                    historyDeleteItem = item
                    historyDeleteItems.append(item)
                } else {
                    revealNowPlayingItem = item
                    revealNowPlayingItems.append(item)
                }
            case Identifier.import:
                if importItem == nil { importItem = item }
            default:
                break
            }

        case Identifier.homeBack:
            item.target = self
            item.action = #selector(handleHomeNavPillAction(_:))
            item.autovalidates = false
            homeBackItem = item

        case Identifier.homeForward:
            item.target = self
            item.action = #selector(handleHomeNavPillAction(_:))
            item.autovalidates = false
            homeForwardItem = item

        default:
            return
        }
    }

    private func clearToolbarItemTargets(_ toolbar: NSToolbar) {
        for item in toolbar.items {
            clearToolbarItemTarget(item)
            if let group = item as? NSToolbarItemGroup {
                group.subitems.forEach { clearToolbarItemTarget($0) }
            }
        }
        sortMenuController.detachMenuItemActions()
    }

    private func clearToolbarItemTarget(_ item: NSToolbarItem) {
        searchBridge.detachControls(in: item)
        item.target = nil
        item.action = nil
    }

    private func syncVisibleToolbarItemPresentation() {
        syncSearchFieldFromModel()
        syncSidebarToggleItemPresentation()
        syncMultiselectItemPresentation()
        syncHistoryDeleteItemPresentation()
        syncRevealNowPlayingItemPresentation()
        syncLyricsToggleItemPresentation()
        syncHomeNavPillPresentation()
    }

    private func desiredToolbarIdentifiersForCurrentState() -> [NSToolbarItem.Identifier] {
        if FullscreenWindowManager.shared.isWindowedFullscreenActive {
            return []
        }

        if appSession?.uiState.contentMode == .playbackHistory {
            return playbackHistoryToolbarIdentifiers()
        }

        guard appSession?.uiState.contentMode == .library else {
            return [
                Identifier.sidebarToggle,
                .sidebarTrackingSeparator,
                Identifier.homeNavPill,
                .flexibleSpace,
                .inspectorTrackingSeparator,
                .flexibleSpace,
                Identifier.lyricsToggle
            ]
        }

        var ids = baseLibraryToolbarIdentifiers()
        if isHomeLandingSelection {
            ids.removeAll { $0 == Identifier.sort || $0 == Identifier.pillGroup }
            if let flexibleIndex = ids.firstIndex(of: .flexibleSpace) {
                ids.insert(Identifier.homePillGroup, at: flexibleIndex)
            } else {
                ids.append(Identifier.homePillGroup)
            }
        }
        return ids
    }

    private func observeLibrarySearchResetTrigger() {
        guard isCurrentToolbarAttached, let browse = currentBrowse else { return }
        let generation = attachmentGeneration
        let sessionGeneration = sessionObservationGeneration
        withObservationTracking {
            _ = browse.searchResetToken
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentSessionObservation(generation, sessionGeneration) else { return }
                if self.isPlaybackHistoryMode {
                    self.currentHistoryVM?.searchText = ""
                }
                self.resignSearchFocusIfNeeded()
                self.syncSearchFieldFromModel()
                self.syncSearchPlaceholder()
                self.observeLibrarySearchResetTrigger()
            }
        }
    }

    private func observeHomeNavigationState() {
        guard isCurrentToolbarAttached, let browse = currentBrowse else { return }
        let generation = attachmentGeneration
        let sessionGeneration = sessionObservationGeneration
        withObservationTracking {
            _ = browse.backStack.count
            _ = browse.forwardStack.count
            _ = browse.selection
            _ = browse.folderSearchScope
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentSessionObservation(generation, sessionGeneration) else { return }
                self.applyToolbarLayoutForCurrentState()
                self.syncSearchPlaceholder()
                self.syncHomeNavPillPresentation()
                self.validateCurrentToolbarVisibleItems()
                self.observeHomeNavigationState()
            }
        }
    }

    private func observeToolbarState() {
        guard isCurrentToolbarAttached else { return }
        let sessionGeneration = sessionObservationGeneration
        if isPlaybackHistoryMode, let historyVM = currentHistoryVM {
            let generation = attachmentGeneration
            withObservationTracking {
                _ = historyVM.items.count
                _ = historyVM.visibleItems.count
                _ = historyVM.olderItemCount
                _ = historyVM.searchRange
                _ = historyVM.isMultiselectMode
                _ = historyVM.selectedEventIDs.count
            } onChange: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrentSessionObservation(generation, sessionGeneration) else { return }
                    self.syncMultiselectItemPresentation()
                    self.syncHistoryDeleteItemPresentation()
                    self.syncHistorySearchRangePresentation()
                    self.validateCurrentToolbarVisibleItems()
                    self.observeToolbarState()
                }
            }
            return
        }
        guard let browse = currentBrowse else { return }
        let generation = attachmentGeneration
        withObservationTracking {
            _ = browse.selection
            _ = browse.activeTrackPage?.summary.value
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentSessionObservation(generation, sessionGeneration) else { return }
                self.validateCurrentToolbarVisibleItems()
                self.observeToolbarState()
            }
        }
    }

    private func observeNowPlayingRevealState() {
        guard isCurrentToolbarAttached else { return }
        guard let playerVM = currentPlayerVM else { return }
        let generation = attachmentGeneration
        let sessionGeneration = sessionObservationGeneration
        withObservationTracking {
            _ = playerVM.currentTrack?.id
            _ = playerVM.activeLibraryQueueSource
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentSessionObservation(generation, sessionGeneration) else { return }
                self.syncRevealNowPlayingItemPresentation()
                self.validateCurrentToolbarVisibleItems()
                self.observeNowPlayingRevealState()
            }
        }
    }

    private func makeToolbar() -> NSToolbar {
        let toolbar = NSToolbar(identifier: toolbarIdentifierForCurrentState)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.sizeMode = .default
        toolbar.allowsUserCustomization = !FullscreenWindowManager.shared.isWindowedFullscreenActive
        toolbar.autosavesConfiguration = true
        return toolbar
    }
}

private struct ShiftRangeSelectionTipView: View {
    let onClose: () -> Void

    var body: some View {
        AppPopupFrame(
            title: "多选与拖拽", onClose: onClose, showsFooter: false,
            rendersSurface: false, style: .appTip
        ) {
            Text("按住 Command 即可直接选择多首歌曲，按住 Shift 即可选择连续区间的歌曲。拖动歌曲条目到左侧栏中即可加入播放列表，拖动到底部 mini player 即可加入播放队列。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } footer: {
            EmptyView()
        }
        .frame(width: 320, alignment: .leading)
        .environmentObject(ThemeStore.shared)
    }
}
