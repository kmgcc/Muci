//
//  AppKitMainToolbarSortMenuController.swift
//  myPlayer2
//
//  Lazy sort-menu construction for the main toolbar, over the browse model.
//

import AppKit
import MuciLibraryStore

@MainActor
protocol AppKitMainToolbarSortMenuControllerDelegate: AnyObject {
    func toolbarSortMenuContext(
        _ controller: AppKitMainToolbarSortMenuController
    ) -> (browse: LibraryBrowseModel, generation: Int)?

    func toolbarSortMenuControllerDidChangeOrder(_ controller: AppKitMainToolbarSortMenuController, generation: Int)
}

@MainActor
final class AppKitMainToolbarSortMenuController: NSObject, NSMenuDelegate {
    private final class ActionPayload: NSObject {
        let rawValue: String
        let generation: Int

        init(rawValue: String, generation: Int) {
            self.rawValue = rawValue
            self.generation = generation
        }
    }

    // The main toolbar controller owns this helper for its full lifetime.
    // The delegate is weak, while the helper exclusively owns the menu/delegate pair.
    weak var delegate: AppKitMainToolbarSortMenuControllerDelegate?

    let menu: NSMenu

    override init() {
        let menu = NSMenu(title: "Sort")
        self.menu = menu
        super.init()
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuildMenu()
    }

    func detachMenuItemActions() {
        menu.items.forEach { item in
            if item.target === self {
                item.target = nil
                item.action = nil
            }
        }
        menu.removeAllItems()
    }

    /// The sort the shown page uses: one of the three collection lists, or
    /// the page's track list.
    private enum Current {
        case albums(CollectionOrder<AlbumSort>)
        case artists(CollectionOrder<ArtistSort>)
        case playlists(CollectionOrder<PlaylistSort>)
        case tracks(TrackOrder?, allowsCustom: Bool)

        init?(_ browse: LibraryBrowseModel) {
            switch browse.selection {
            case .allAlbums: self = .albums(browse.collectionOrders.albums)
            case .allArtists: self = .artists(browse.collectionOrders.artists)
            case .allPlaylists: self = .playlists(browse.collectionOrders.playlists)
            case .allSongs: self = .tracks(browse.trackOrder, allowsCustom: false)
            case .playlist, .album, .artist: self = .tracks(browse.trackOrder, allowsCustom: true)
            case .home, .folders: return nil
            }
        }

        var keys: [(title: String, rawValue: String, isSelected: Bool)] {
            switch self {
            case .albums(let order): AlbumSort.allCases.map { ($0.title, $0.rawValue, $0 == order.sort) }
            case .artists(let order): ArtistSort.allCases.map { ($0.title, $0.rawValue, $0 == order.sort) }
            case .playlists(let order): PlaylistSort.allCases.map { ($0.title, $0.rawValue, $0 == order.sort) }
            case .tracks(let order, let allowsCustom):
                TrackSort.allCases.filter { $0 != .custom || allowsCustom }.map { ($0.title, $0.rawValue, $0 == order?.sort) }
            }
        }

        var ascending: Bool? {
            switch self {
            case .albums(let order): order.ascending
            case .artists(let order): order.ascending
            case .playlists(let order): order.ascending
            case .tracks(let order, _): order?.ascending
            }
        }

        /// A custom collection order has no direction.
        var isCustomCollection: Bool {
            switch self {
            case .albums(let order): order.sort == .custom
            case .artists(let order): order.sort == .custom
            case .playlists(let order): order.sort == .custom
            case .tracks: false
            }
        }
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        guard let context = delegate?.toolbarSortMenuContext(self),
              let current = Current(context.browse) else { return }
        let generation = context.generation

        let keyHeader = NSMenuItem(
            title: NSLocalizedString("sort.by", comment: "Sort by"),
            action: nil,
            keyEquivalent: ""
        )
        keyHeader.isEnabled = false
        menu.addItem(keyHeader)

        for key in current.keys {
            let item = NSMenuItem(title: key.title, action: #selector(handleSortKey(_:)), keyEquivalent: "")
            item.representedObject = ActionPayload(rawValue: key.rawValue, generation: generation)
            item.state = key.isSelected ? .on : .off
            item.target = self
            menu.addItem(item)
        }

        menu.addItem(.separator())

        for ascending in [true, false] {
            let item = NSMenuItem(
                title: NSLocalizedString(ascending ? "sort.ascending" : "sort.descending", comment: ""),
                action: #selector(handleSortOrder(_:)),
                keyEquivalent: ""
            )
            item.representedObject = ActionPayload(rawValue: ascending ? "ascending" : "descending", generation: generation)
            item.state = current.ascending == ascending ? .on : .off
            item.isEnabled = !current.isCustomCollection
            item.target = self
            menu.addItem(item)
        }
    }

    @objc
    private func handleSortKey(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ActionPayload,
              let context = delegate?.toolbarSortMenuContext(self), context.generation == payload.generation,
              let current = Current(context.browse) else { return }
        let browse = context.browse
        switch current {
        case .albums(let order):
            guard let sort = AlbumSort(rawValue: payload.rawValue) else { return }
            browse.setAlbumOrder(CollectionOrder(sort: sort, ascending: order.ascending))
        case .artists(let order):
            guard let sort = ArtistSort(rawValue: payload.rawValue) else { return }
            browse.setArtistOrder(CollectionOrder(sort: sort, ascending: order.ascending))
        case .playlists(let order):
            guard let sort = PlaylistSort(rawValue: payload.rawValue) else { return }
            browse.setPlaylistOrder(CollectionOrder(sort: sort, ascending: order.ascending))
        case .tracks(let order, _):
            guard let sort = TrackSort(rawValue: payload.rawValue) else { return }
            browse.setTrackOrder(TrackOrder(sort: sort, ascending: order?.ascending ?? false))
        }
        delegate?.toolbarSortMenuControllerDidChangeOrder(self, generation: payload.generation)
    }

    @objc
    private func handleSortOrder(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ActionPayload,
              let context = delegate?.toolbarSortMenuContext(self), context.generation == payload.generation,
              let current = Current(context.browse) else { return }
        let ascending = payload.rawValue == "ascending"
        let browse = context.browse
        switch current {
        case .albums(let order): browse.setAlbumOrder(CollectionOrder(sort: order.sort, ascending: ascending))
        case .artists(let order): browse.setArtistOrder(CollectionOrder(sort: order.sort, ascending: ascending))
        case .playlists(let order): browse.setPlaylistOrder(CollectionOrder(sort: order.sort, ascending: ascending))
        case .tracks(let order, _):
            guard let order else { return }
            browse.setTrackOrder(TrackOrder(sort: order.sort, ascending: ascending))
        }
        delegate?.toolbarSortMenuControllerDidChangeOrder(self, generation: payload.generation)
    }
}

// MARK: - Titles (v1 wording)

extension TrackSort {
    var title: String {
        switch self {
        case .importedAt: NSLocalizedString("sort.imported_time", comment: "")
        case .addedAt: NSLocalizedString("sort.added_time", comment: "")
        case .title: NSLocalizedString("sort.title", comment: "")
        case .artist: NSLocalizedString("sort.artist", comment: "")
        case .duration: NSLocalizedString("sort.duration", comment: "")
        case .playCount: NSLocalizedString("sort.play_count", comment: "")
        case .preference: NSLocalizedString("sort.preference", comment: "")
        case .custom: NSLocalizedString("sort.custom", comment: "")
        }
    }
}

extension AlbumSort {
    var title: String {
        switch self {
        case .title: "标题"
        case .artist: "艺人"
        case .trackCount: "歌曲数"
        case .playCountTotal: "播放次数"
        case .preferenceTotal: "偏好"
        case .totalDuration: "总时长"
        case .updatedAt: "最近更新"
        case .custom: NSLocalizedString("sort.custom", comment: "")
        }
    }
}

extension ArtistSort {
    var title: String {
        switch self {
        case .name: "名称"
        case .trackCount: "歌曲数"
        case .albumCount: "专辑数"
        case .playCountTotal: "播放次数"
        case .preferenceTotal: "偏好"
        case .totalDuration: "总时长"
        case .updatedAt: "最近更新"
        case .custom: NSLocalizedString("sort.custom", comment: "")
        }
    }
}

extension PlaylistSort {
    var title: String {
        switch self {
        case .name: "名称"
        case .createdAt: "创建时间"
        case .trackCount: "歌曲数"
        case .playCountTotal: "播放次数"
        case .preferenceTotal: "偏好"
        case .totalDuration: "总时长"
        case .custom: NSLocalizedString("sort.custom", comment: "")
        }
    }
}
