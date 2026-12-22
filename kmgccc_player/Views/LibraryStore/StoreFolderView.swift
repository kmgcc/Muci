//
//  StoreFolderView.swift
//  kmgccc_player
//
//  The folders page of a v2 library: v1's source tree and detail pane
//  over `StoreFolderPage`. Songs play, drag to playlists, albums and
//  artists, and pick in selection mode. Sources rescan, leave folders out
//  and feed playlists.
//

import AppKit
import MotionKit
import MuciLibraryStore
import SwiftUI

struct StoreFolderView: View {
    let session: StoreLibrarySession
    let browse: LibraryBrowseModel

    @State private var page: StoreFolderPage?

    var body: some View {
        Group {
            if let page {
                StoreFolderContent(session: session, page: page, browse: browse)
            } else {
                Color.clear
            }
        }
        .task(id: session.generation) {
            page?.stop()
            let page = StoreFolderPage(session: session, browse: browse, playback: .session(session))
            self.page = page
            page.search(browse.folderSearchText)
            page.start()
        }
        .onChange(of: browse.folderSearchText) { _, text in page?.search(text) }
        .onDisappear {
            page?.stop()
            page = nil
        }
    }
}

private struct StoreFolderContent: View {
    let session: StoreLibrarySession
    let page: StoreFolderPage
    let browse: LibraryBrowseModel

    @Environment(PlaybackCoordinator.self) private var playbackCoordinator: PlaybackCoordinator?
    @Environment(\.libraryTrackActions) private var trackActions
    @Environment(UIStateViewModel.self) private var uiState
    /// The song list's selection mode, for the toolbar button.
    @State private var selectable = StoreCollectionPage(selection: .folders)
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    /// Explicit expand/collapse choices keyed by "sourceID|path"; folders
    /// without one follow v1: top-level folders open.
    @State private var folderExpansionOverrides: [String: Bool] = [:]
    @State private var layout = HomeWindowLayoutState.shared
    @State private var bindingQuestion: PlaylistBindingQuestion?

    private static let stackedLayoutBreakpoint: CGFloat = 780
    private static let sourceActionControlSize: CGFloat = 36

    private var miniPlayerBottomInset: CGFloat {
        let height = layout.miniPlayerFrameInWindow.height
        return height > 1 ? height + 36 : 120
    }

    var body: some View {
        GeometryReader { proxy in
            Group {
                if proxy.size.width < Self.stackedLayoutBreakpoint {
                    stackedContent
                } else {
                    HSplitView {
                        sourceTree
                            .frame(minWidth: 220, idealWidth: 260, maxWidth: 330)
                        detailPane
                            .frame(minWidth: 430, idealWidth: 620)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            selectable.itemCount = page.visibleTracks.count
            browse.setActiveCollectionPage(selectable)
        }
        .onDisappear {
            selectable.multiselect.clear()
            browse.clearActiveCollectionPage(selectable)
        }
        .onChange(of: page.visibleTracks.count) { _, count in
            selectable.itemCount = count
            if count == 0 { selectable.multiselect.clear() }
        }
        .onChange(of: page.selection) { selectable.multiselect.clear() }
        .onChange(of: page.sourceID) { selectable.multiselect.clear() }
        .background(MultiselectExitKeyMonitor(
            isEnabled: selectable.multiselect.isActive && !selectable.multiselect.isDragActive,
            onEscape: { selectable.multiselect.clear() },
            onReturn: { selectable.multiselect.clear() }
        ))
    }

    // MARK: Source tree

    private var sourceTree: some View {
        List {
            Section("资料库来源") {
                sourceRows
            }
            if hasStandaloneTracks {
                Section("单独添加") {
                    standaloneRow
                }
            }
            if page.selectedSource != nil {
                folderTreeRows
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: miniPlayerBottomInset)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var sourceRows: some View {
        if page.directorySources.isEmpty {
            Text("还没有音乐来源")
                .foregroundStyle(.secondary)
                .padding(.vertical, 12)
        } else {
            ForEach(page.directorySources) { source in
                sourceSelectionRow(source)
            }
        }
    }

    private var hasStandaloneTracks: Bool { page.standalone.value?.isEmpty == false }

    /// A search shows every folder it found, whatever is folded.
    @ViewBuilder
    private var folderTreeRows: some View {
        let entries = page.tree.value ?? []
        let childCounts = Self.directChildCounts(entries)
        ForEach(page.isSearching ? page.foundFolders : entries.filter(ancestorsExpanded)) { entry in
            folderRow(
                title: entry.path.isEmpty ? "根目录" : entry.path,
                systemImage: "folder",
                detail: "\(entry.trackCount) 首",
                selection: .folder(entry.path),
                depth: entry.depth,
                isExcluded: entry.isExcluded,
                isBranch: (childCounts[entry.path] ?? 0) > 0,
                isExpanded: isFolderExpanded(entry),
                onToggleChevron: { toggleFolderExpanded(entry) }
            )
        }
    }

    private var standaloneRow: some View {
        folderRow(
            title: "单独添加的歌曲",
            systemImage: "music.note.list",
            detail: "\(page.standaloneTracks.count) 首",
            selection: .standalone
        )
    }

    private func sourceSelectionRow(_ source: SourceRow) -> some View {
        Button {
            page.select(source: source.id)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "folder")
                    .foregroundStyle(Self.statusColor(source))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(source.lastKnownPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                page.sourceID == source.id ? themeStore.selectionFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .tag(source.id)
        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
        .listRowBackground(Color.clear)
    }

    private var stackedContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("资料库来源")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                    if page.directorySources.isEmpty {
                        Text("还没有音乐来源")
                            .foregroundStyle(.secondary)
                            .padding(12)
                    } else {
                        ForEach(page.directorySources) { source in
                            sourceSelectionRow(source)
                                .padding(.horizontal, 4)
                        }
                    }
                    if hasStandaloneTracks {
                        standaloneRow
                            .padding(.horizontal, 4)
                            .padding(.top, 4)
                    }
                    if page.selectedSource != nil {
                        folderTreeRows
                            .padding(.top, 6)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)

                Divider()

                detailContent
                    .padding(22)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: miniPlayerBottomInset)
                .allowsHitTesting(false)
        }
    }

    private func folderRow(
        title: String,
        systemImage: String,
        detail: String? = nil,
        selection: StoreFolderPage.Selection,
        depth: Int = 0,
        isExcluded: Bool = false,
        isBranch: Bool = false,
        isExpanded: Bool = true,
        onToggleChevron: (() -> Void)? = nil
    ) -> some View {
        Button {
            page.select(selection)
        } label: {
            HStack(spacing: 8) {
                if isBranch {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 14)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .onTapGesture { onToggleChevron?() }
                }
                Image(systemName: systemImage)
                    .frame(width: 22)
                Text(title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if isExcluded {
                    Text("已排除")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            .contentShape(Rectangle())
            .padding(.leading, CGFloat(depth) * 12)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(minHeight: 48)
            .background(
                page.selection == selection ? themeStore.selectionFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
        .listRowBackground(Color.clear)
        .contextMenuWithVisibleIcons {
            if case .folder(let path) = selection, !path.isEmpty, let source = page.selectedSource {
                let excluded = source.excludedPaths
                    .filter { path == $0 || path.hasPrefix($0 + "/") }
                    .min { $0.count < $1.count }
                Button(excluded == nil ? "排除此文件夹" : "取消排除文件夹") {
                    Task { await session.importer?.setExcluded(excluded == nil, folder: excluded ?? path, of: source) }
                }
            }
        }
    }

    // MARK: Folder expansion

    private static func directChildCounts(_ entries: [FolderEntry]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for entry in entries where entry.depth > 0 {
            counts[entry.path.split(separator: "/").dropLast().joined(separator: "/"), default: 0] += 1
        }
        return counts
    }

    private func expansionKey(_ path: String) -> String {
        "\(page.sourceID ?? "")|\(path)"
    }

    private func isFolderExpanded(_ entry: FolderEntry) -> Bool {
        folderExpansionOverrides[expansionKey(entry.path)] ?? (entry.depth == 0)
    }

    private func toggleFolderExpanded(_ entry: FolderEntry) {
        let policy = configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
        withAnimation(policy.animation(for: motionTokens[.microInteraction])) {
            folderExpansionOverrides[expansionKey(entry.path)] = !isFolderExpanded(entry)
        }
    }

    /// Shown only when every ancestor folder is open.
    private func ancestorsExpanded(_ entry: FolderEntry) -> Bool {
        guard entry.depth > 0 else { return true }
        var components = entry.path.split(separator: "/").map(String.init)
        while !components.isEmpty {
            components.removeLast()
            let defaultExpanded = components.count == 1
            if folderExpansionOverrides[expansionKey(components.joined(separator: "/"))] ?? defaultExpanded {
                continue
            }
            return false
        }
        return true
    }

    // MARK: Detail

    @ViewBuilder
    private var detailPane: some View {
        if page.selectedSource != nil || page.selection == .standalone {
            ScrollView {
                detailContent
                    .padding(22)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear
                    .frame(height: miniPlayerBottomInset)
                    .allowsHitTesting(false)
            }
        } else {
            detailContent
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if page.selection == .standalone {
            VStack(alignment: .leading, spacing: 18) {
                standaloneHeader
                trackSection(nil)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let source = page.selectedSource {
            VStack(alignment: .leading, spacing: 18) {
                sourceHeader(source)
                sourceStatusNotice(source)
                playlistRelations(source)
                trackSection(source)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(spacing: 9) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(themeStore.accentColor)
                Text("选择一个来源")
                    .font(.headline)
                Text("从左侧选择文件夹，查看其中的歌曲。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var standaloneHeader: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "music.note.list")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 42, height: 42)
                .background(
                    themeStore.accentColor.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
            VStack(alignment: .leading, spacing: 4) {
                Text("单独添加的歌曲")
                    .font(.title3.weight(.semibold))
                Text("\(page.visibleTracks.count) 首")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sourceHeader(_ source: SourceRow) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                sourceHeaderInfo(source)
                Spacer(minLength: 8)
                sourceHeaderActions(source)
            }
            VStack(alignment: .leading, spacing: 12) {
                sourceHeaderInfo(source)
                HStack {
                    Spacer(minLength: 0)
                    sourceHeaderActions(source)
                }
            }
        }
    }

    private func sourceHeaderInfo(_ source: SourceRow) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 42, height: 42)
                .background(themeStore.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 4) {
                Text(source.displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(source.lastKnownPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sourceHeaderActions(_ source: SourceRow) -> some View {
        HStack(spacing: 8) {
            revealButton(source)
            rescanButton(source)
        }
    }

    private func rescanButton(_ source: SourceRow) -> some View {
        let isScanning = session.sync?.scanning.contains(source.id) == true
        return Button {
            Task { await session.sync?.scan(source.id) }
        } label: {
            if isScanning {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(themeStore.accentColor)
        .frame(width: Self.sourceActionControlSize, height: Self.sourceActionControlSize, alignment: .center)
        .background(themeStore.accentColor.opacity(0.12), in: Circle())
        .contentShape(Circle())
        .help("重新扫描来源")
        .accessibilityLabel("重新扫描来源")
        .disabled(isScanning)
    }

    private func revealButton(_ source: SourceRow) -> some View {
        Button {
            reveal(path: source.lastKnownPath, bookmark: source.rootBookmark)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 18, height: 18, alignment: .center)
                    .offset(x: -0.5, y: 0.5)
                Text("在访达中显示")
            }
            .frame(height: Self.sourceActionControlSize, alignment: .center)
        }
        .buttonStyle(.plain)
        .frame(height: Self.sourceActionControlSize)
        .font(.callout.weight(.medium))
        .foregroundStyle(themeStore.accentColor)
        .padding(.horizontal, 14)
        .background(themeStore.accentColor.opacity(0.12), in: Capsule(style: .continuous))
        .contentShape(Capsule(style: .continuous))
        .help("在访达中显示来源")
    }

    @ViewBuilder
    private func sourceStatusNotice(_ source: SourceRow) -> some View {
        if source.status != "available" {
            HStack(spacing: 9) {
                Image(systemName: Self.statusIcon(source))
                    .foregroundStyle(Self.statusColor(source))
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.statusTitle(source))
                        .font(.callout.weight(.medium))
                    Text(Self.statusDetail(source))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(
                Self.statusColor(source).opacity(0.10),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
    }

    private func playlistRelations(_ source: SourceRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("播放列表关系")
                    .font(.headline)
                Spacer()
                Menu {
                    let bound = Set(source.bindings.map(\.playlistID))
                    let candidates = trackActions.playlists().filter { !bound.contains($0.id) }
                    if candidates.isEmpty {
                        Text("没有可绑定的播放列表")
                    } else {
                        ForEach(candidates) { playlist in
                            Button(playlist.name) {
                                Task { bindingQuestion = await .follow(source, playlist: playlist.id, named: playlist.name, in: session) }
                            }
                        }
                    }
                } label: {
                    Label("绑定播放列表", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
            }
            if source.bindings.isEmpty {
                Text("这个来源只会出现在“所有歌曲”中，尚未绑定播放列表。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(source.bindings) { binding in
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(themeStore.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(binding.playlistName)
                            if !binding.relativePath.isEmpty {
                                Text("仅同步 \(binding.relativePath)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("解除关系", role: .destructive) {
                            Task {
                                bindingQuestion = await .unfollow(binding, of: source, in: session)
                                if bindingQuestion == nil { await StoreLibraryWrites(session: session, uiState: uiState).unbind(binding.id) }
                            }
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(.top, 4)
        .playlistBindingQuestion($bindingQuestion) { StoreLibraryWrites(session: session, uiState: uiState) }
    }

    private var selectionTitle: String {
        switch page.selection {
        case .all: "来源歌曲"
        case .folder(let path): path.isEmpty ? "根目录" : path
        case .standalone: "单独添加的歌曲"
        }
    }

    private func trackSection(_ source: SourceRow?) -> some View {
        let tracks = page.visibleTracks
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(selectionTitle)
                    .font(.headline)
                if page.selection != .standalone {
                    Spacer()
                    Text("\(tracks.count) 首")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if tracks.isEmpty {
                Text("这个位置目前没有歌曲")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 20)
            } else {
                LazyVStack(spacing: 5) {
                    ForEach(tracks) { track in
                        trackRow(track, source: source)
                    }
                }
            }
        }
    }

    private func trackRow(_ track: FolderTrackRow, source: SourceRow?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: track.available ? "music.note" : "exclamationmark.triangle")
                .foregroundStyle(track.available ? themeStore.accentColor : .orange)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title.isEmpty ? "未命名歌曲" : track.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(track.artist.isEmpty ? "未知艺人" : track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if !track.path.isEmpty {
                Text(track.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 220, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .frame(minHeight: 44)
        .background(
            isSelected(track)
                ? themeStore.selectionFill
                : themeStore.appForegroundPalette.primaryColor.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture { tap(track) }
        .libraryTrackDrag(
            isEnabled: trackActions.canDragTracks,
            title: track.title,
            onSessionChanged: { selectable.multiselect.isDragActive = $0 },
            onSinkDropCompleted: { selectable.multiselect.clear() }
        ) {
            LibraryTrackDragPayload(
                sessionID: trackActions.dragSessionID,
                sourceSelectionIdentity: page.queueIdentity,
                trackIDs: UUID(uuidString: track.id).map {
                    LibraryTrackDragPayload.draggedIDs(startingAt: $0, selectedIDs: selectable.multiselect.selectedIDs,
                                                       orderedIDs: orderedTrackIDs)
                } ?? []
            )
        }
        .contextMenuWithVisibleIcons { trackMenu(track, source: source) }
    }

    @ViewBuilder
    private func trackMenu(_ track: FolderTrackRow, source: SourceRow?) -> some View {
        Button {
            play(from: track.id)
        } label: {
            Label("播放", systemImage: "play")
        }
        if playbackCoordinator?.canInsertTracksAfterCurrent == true {
            Button {
                playNext(track.id)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
        }
        Divider()
        Button {
            let path = source.map { ($0.lastKnownPath as NSString).appendingPathComponent(track.path) } ?? track.path
            reveal(path: path, bookmark: nil)
        } label: {
            Label("在访达中显示", systemImage: "arrow.up.forward.app")
        }
    }

    // MARK: Actions

    private var orderedTrackIDs: [UUID] {
        page.visibleTracks.compactMap { UUID(uuidString: $0.id) }
    }

    private func isSelected(_ track: FolderTrackRow) -> Bool {
        guard selectable.multiselect.isActive, let id = UUID(uuidString: track.id) else { return false }
        return selectable.multiselect.selectedIDs.contains(id)
    }

    /// v1: a click plays from the song, or picks it in selection mode.
    private func tap(_ track: FolderTrackRow) {
        let multiselect = selectable.multiselect
        if LibraryRowInput.selectionModifiersHeld {
            multiselect.updateModifiers(held: true, isAllowed: !page.visibleTracks.isEmpty)
        }
        if multiselect.isActive, let id = UUID(uuidString: track.id) {
            multiselect.tap(id, extendingRange: LibraryRowInput.isShiftPressed, orderedIDs: orderedTrackIDs)
        } else if track.available {
            play(from: track.id)
        }
    }

    private func play(from id: String) {
        Task {
            do {
                try await page.play(from: id)
            } catch {
                Log.error("[StoreFolder] play failed: \(error)", category: .audio)
            }
        }
    }

    private func playNext(_ id: String) {
        Task {
            do {
                try await page.playNext(id)
            } catch {
                Log.error("[StoreFolder] play next failed: \(error)", category: .audio)
            }
        }
    }

    private func reveal(path: String, bookmark: Data?) {
        guard !path.isEmpty, FinderRevealHelper.reveal(path: path, bookmarkData: bookmark) else {
            Log.warning("[StoreFolder] cannot reveal \(path)", category: .library)
            return
        }
    }

    // MARK: Source status (v1 wording)

    private static func statusTitle(_ source: SourceRow) -> String {
        switch source.status {
        case "stale": "来源需要重新连接"
        case "permissionDenied": "来源权限失效"
        case "offline": "来源暂时离线"
        default: "来源可用"
        }
    }

    private static func statusDetail(_ source: SourceRow) -> String {
        switch source.status {
        case "stale": "需要重新连接"
        case "permissionDenied": "权限失效"
        case "offline": "来源离线"
        default: ""
        }
    }

    private static func statusIcon(_ source: SourceRow) -> String {
        switch source.status {
        case "stale", "permissionDenied": "lock.trianglebadge.exclamationmark"
        case "offline": "externaldrive.badge.xmark"
        default: "checkmark.circle.fill"
        }
    }

    private static func statusColor(_ source: SourceRow) -> Color {
        switch source.status {
        case "stale", "permissionDenied": .orange
        case "offline": .secondary
        default: .green
        }
    }
}
