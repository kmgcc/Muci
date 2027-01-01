//
//  StoreFolderView.swift
//  kmgccc_player
//
//  The music sources page of a library: the source tree and detail pane
//  over `StoreFolderPage`. Songs play, drag to playlists, albums and
//  artists, and pick in selection mode. Sources rescan, leave folders out
//  and feed playlists.
//

import AppKit
import MotionKit
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLibraryPages
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme
import SwiftUI

public struct StoreFolderView: View {
    let session: StoreLibrarySession
    let browse: LibraryBrowseModel

    @State private var page: StoreFolderPage?

    public init(session: StoreLibrarySession, browse: LibraryBrowseModel) {
        self.session = session
        self.browse = browse
    }

    public var body: some View {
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

    @State private var layout = HomeWindowLayoutState.shared
    @State private var bindingQuestion: PlaylistBindingQuestion?
    @State private var pendingRemoval: SourceRow?
    @State private var isAdding = false
    @State private var isClearingPart = false

    /// Below it the two panes no longer fit side by side.
    private static let stackedLayoutBreakpoint: CGFloat = 680
    private static let sourceActionControlSize: CGFloat = 36
    private static let chevronWidth: CGFloat = 22
    private static let indentStep: CGFloat = 16
    private static let deepestIndent = 5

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
                        ScrollView { sourceTree }
                            .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayerSpace }
                            .frame(minWidth: 220, idealWidth: 260, maxWidth: 330)
                            .background { SidebarMaterial().ignoresSafeArea() }
                        detailPane
                            .frame(minWidth: 430, idealWidth: 620)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sourceRemovalConfirmation($pendingRemoval, in: session)
        .addsMusicSource(isPresented: $isAdding, to: session, uiState: uiState)
        .onAppear {
            selectable.itemCount = page.visibleTracks.count
            browse.setActiveCollectionPage(selectable)
        }
        .onDisappear {
            selectable.multiselect.clear()
            browse.clearActiveCollectionPage(selectable)
        }
        .onChange(of: orderedTrackIDs) { _, ids in
            selectable.itemCount = ids.count
            if ids.isEmpty {
                selectable.multiselect.clear()
            } else if selectable.multiselect.isActive {
                selectable.multiselect.prune(to: Set(ids))
            }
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

    /// The sources, with the chosen one's folders right below it. One list
    /// for both layouts.
    private var sourceTree: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            sourceListHeader
            if page.isLoaded, page.isEmpty {
                Text("还没有音乐来源")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            }
            ForEach(page.directorySources) { source in
                sourceRow(source)
                if source.id == page.sourceID {
                    ForEach(page.folderNodes) { node in
                        folderRow(node, of: source)
                    }
                }
            }
            ForEach(page.servers.value ?? []) { item in
                serverRow(item)
                if item.id == page.serverID {
                    serverPartRow(.downloaded, "已下载", "arrow.down.circle", count: item.downloaded, of: item.id)
                    serverPartRow(.gone, "服务器已删除", "trash", count: item.gone, of: item.id)
                    ForEach(StoreFolderPage.ServerList.allCases, id: \.self) { list in
                        serverListRows(list, of: item.id)
                    }
                }
            }
            if page.standalone.value?.isEmpty == false {
                standaloneRow
                    .padding(.top, 6)
            }
        }
        .padding(12)
    }

    private var sourceListHeader: some View {
        HStack(spacing: 2) {
            Text("音乐来源")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            headerButton("完整扫描全部来源", systemImage: "arrow.triangle.2.circlepath") {
                Task { await session.sync?.scanAll() }
            }
            .disabled(page.directorySources.isEmpty || session.sync?.scanning.isEmpty != true)
            headerButton(MusicServers.areOffered ? "添加音乐来源" : "添加音乐", systemImage: "plus", action: addSource)
        }
        .padding(.leading, 10)
        .padding(.bottom, 4)
    }

    private func headerButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func sourceRow(_ source: SourceRow) -> some View {
        treeRow(
            isSelected: page.sourceID == source.id && page.selection == .all,
            minHeight: 46,
            isOpen: page.isOpen(source: source.id),
            onToggle: { page.setSourceOpen($0) },
            action: { page.select(source: source.id) }
        ) {
            Image(systemName: "folder.fill")
                .foregroundStyle(statusColor(source))
                .frame(width: 20)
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
            if isScanning(source) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在扫描")
            }
        }
        .help(source.lastKnownPath)
        .contextMenuWithVisibleIcons { sourceMenu(source) }
    }

    /// A folder is one step further in than the one it is in, up to
    /// `deepestIndent`.
    private func folderRow(_ node: StoreFolderPage.FolderNode, of source: SourceRow) -> some View {
        let path = node.entry.path
        return treeRow(
            isSelected: page.selection == .folder(path),
            indent: CGFloat(min(node.entry.depth + 1, Self.deepestIndent)) * Self.indentStep,
            isOpen: node.isOpen,
            onToggle: { page.setOpen($0, folder: path) },
            action: {
                page.select(.folder(path))
                if node.isOpen == false { animated { page.setOpen(true, folder: path) } }
            }
        ) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(path.isEmpty ? "根目录" : node.entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if node.entry.isExcluded {
                Text("已排除")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            songCount(node.entry.trackCount)
        }
        .help(path)
        .contextMenuWithVisibleIcons { folderMenu(path, of: source) }
    }

    private func addSource() {
        if MusicServers.areOffered {
            isAdding = true
        } else {
            Task { await session.importer?.importFromPicker(origin: .setup) }
        }
    }

    // MARK: Servers

    private func serverState(_ id: String) -> StoreServerService.State { session.servers?.states[id] ?? .init() }

    private func serverDetail(_ item: ServerOverview) -> String { serverState(item.id).detail(of: item) }

    private func serverRow(_ item: ServerOverview) -> some View {
        let state = serverState(item.id)
        return treeRow(isSelected: page.selection == .server(item.id, nil), minHeight: 46, action: { page.select(server: item.id) }) {
            Image(systemName: "server.rack")
                .foregroundStyle(state.problem == nil ? themeStore.accentColor : Color.orange)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.server.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(serverDetail(item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if state.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(serverDetail(item))
            }
        }
        .contextMenuWithVisibleIcons {
            Button {
                session.servers?.refresh(item.id, readsSongs: true)
            } label: {
                Label("更新歌曲列表", systemImage: "arrow.clockwise")
            }
            .disabled(state.isBusy || state.problem == .pluginOff)
        }
    }

    @ViewBuilder
    private func serverListRows(_ list: StoreFolderPage.ServerList, of server: String) -> some View {
        let groups = page.groups(list), isOpen = page.isOpen(list)
        if !groups.isEmpty {
            treeRow(isSelected: false, indent: Self.indentStep, isOpen: page.isSearching ? nil : isOpen,
                    onToggle: { page.setOpen($0, list) },
                    action: { animated { page.setOpen(!isOpen, list) } }) {
                Image(systemName: list == .albums ? "square.stack" : "music.microphone")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(list == .albums ? "专辑" : "艺人")
                Spacer(minLength: 4)
                Text(groups.count.formatted())
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if isOpen {
                ForEach(groups) { group in
                    let part: ServerPart = list == .albums ? .album(group.id) : .artist(group.id)
                    treeRow(isSelected: page.selection == .server(server, part), indent: 2 * Self.indentStep,
                            action: { page.select(server: server, part: part) }) {
                        Text(group.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        songCount(group.trackCount)
                    }
                    .help(group.detail.isEmpty ? group.name : "\(group.name)（\(group.detail)）")
                }
            }
        }
    }

    /// Stays while it is chosen, also when its last song has gone.
    @ViewBuilder
    private func serverPartRow(_ part: ServerPart, _ title: String, _ symbol: String, count: Int, of server: String) -> some View {
        let isSelected = page.selection == .server(server, part)
        if count > 0 || isSelected {
            treeRow(isSelected: isSelected, indent: Self.indentStep, action: { page.select(server: server, part: part) }) {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(title)
                Spacer(minLength: 4)
                songCount(count)
            }
        }
    }

    /// What can be done with all songs of a part, and what the part is.
    @ViewBuilder
    private func serverPartNote(_ tracks: [FolderTrackRow]) -> some View {
        if case .server(let server, let part?) = page.selection, part == .gone || part == .downloaded, !tracks.isEmpty {
            HStack(spacing: 12) {
                Text(part == .gone ? "服务器上已删除这些歌曲，其中下载过的仍可播放。" : "这些歌曲保存在资料库文件夹中，断开网络后也能播放。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(part == .gone ? "全部清除…" : "全部移除…") { isClearingPart = true }
                    .buttonStyle(AppPanelButtonStyle())
            }
            .confirmationDialog(part == .gone ? "清除 \(tracks.count) 首歌曲？" : "移除 \(tracks.count) 首歌曲的下载？", isPresented: $isClearingPart) {
                Button(part == .gone ? "清除" : "移除下载", role: .destructive) { clear(tracks.map(\.id), of: server, part) }
                Button("取消", role: .cancel) {}
            } message: {
                Text(part == .gone ? "歌曲、已下载的文件和播放记录将从资料库移除。" : "歌曲仍在资料库中，联网时可以播放。")
            }
        }
    }

    private func clear(_ ids: [String], of server: String, _ part: ServerPart) {
        Task {
            do {
                if part == .gone {
                    try await session.write { try await $0.removeGoneServerSongs(server, among: ids) }
                    await session.leaveEmptyPages()
                } else {
                    try await session.downloads?.remove(ids)
                }
            } catch {
                Log.error("[StoreFolder] not cleared: \(error)", category: .library)
                uiState.showSidebarNotice("未能清除歌曲", style: .warning)
            }
        }
    }

    private func serverHeader(_ item: ServerOverview) -> some View {
        let state = serverState(item.id)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 42, height: 42)
                .background(themeStore.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.server.displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(state.problem == .pluginOff ? "插件已停用，在“设置”的“插件”中开启后可继续播放。" : serverDetail(item))
                    .font(.caption)
                    .foregroundStyle(state.problem == nil ? Color.secondary : Color.orange)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            serverAction(item, state)
        }
        .task(id: item.id) {
            // Whoever watches the page sees the server come back. One that keeps
            // breaking off is asked less often.
            var pause = 10
            while !Task.isCancelled {
                session.servers?.checkAgain(item.id)
                try? await Task.sleep(for: .seconds(pause))
                pause = session.servers?.states[item.id]?.problem == nil ? 10 : min(pause * 2, 60)
            }
        }
    }

    @ViewBuilder
    private func serverAction(_ item: ServerOverview, _ state: StoreServerService.State) -> some View {
        if state.problem == .pluginOff {
            Button("前往设置") { uiState.requestSettingsNavigation(category: .plugins, anchor: "plugins.installed") }
                .buttonStyle(AppPanelButtonStyle())
        } else if state.problem != nil, !state.isBusy {
            Button("重试") { session.servers?.refresh(item.id, readsSongs: true) }
                .buttonStyle(AppPanelButtonStyle())
        } else {
            Button {
                session.servers?.refresh(item.id, readsSongs: true)
            } label: {
                if state.isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(themeStore.accentColor)
            .frame(width: Self.sourceActionControlSize, height: Self.sourceActionControlSize)
            .background(themeStore.accentColor.opacity(0.12), in: Circle())
            .contentShape(Circle())
            .help("更新歌曲列表")
            .accessibilityLabel("更新歌曲列表")
            .disabled(state.isBusy)
        }
    }

    private var standaloneRow: some View {
        treeRow(isSelected: page.selection == .standalone, minHeight: 36, action: { page.select(.standalone) }) {
            Image(systemName: "music.note.list")
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 20)
            Text("单独添加的歌曲")
                .font(.body.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            songCount(page.standaloneTracks.count)
        }
    }

    private func songCount(_ count: Int) -> some View {
        Text("\(count) 首")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }

    /// `isOpen`: nil without anything to fold; its place stays, so names of
    /// one level line up.
    private func treeRow<Content: View>(
        isSelected: Bool,
        indent: CGFloat = 0,
        minHeight: CGFloat = 30,
        isOpen: Bool? = nil,
        onToggle: @escaping (Bool) -> Void = { _ in },
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8, content: content)
                .padding(.leading, indent + Self.chevronWidth)
                .padding(.trailing, 10)
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                .background(
                    isSelected ? themeStore.selectionFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .leading) {
            if let isOpen {
                Button {
                    animated { onToggle(!isOpen) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: Self.chevronWidth, height: minHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, indent)
                .accessibilityLabel(isOpen ? "收起" : "展开")
            }
        }
    }

    private func animated(_ change: () -> Void) {
        let policy = configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
        withAnimation(policy.animation(for: motionTokens[.microInteraction])) { change() }
    }

    private var stackedContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                sourceTree
                Divider()
                detailContent
                    .padding(22)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayerSpace }
    }

    private var miniPlayerSpace: some View {
        Color.clear
            .frame(height: miniPlayerBottomInset)
            .allowsHitTesting(false)
    }

    // MARK: Source menus

    private func isScanning(_ source: SourceRow) -> Bool {
        session.sync?.scanning.contains(source.id) == true
    }

    private func needsReconnecting(_ source: SourceRow) -> Bool {
        source.status != "available" || session.sync?.failed.contains(source.id) == true
    }

    private func rescan(_ source: SourceRow, folder: String? = nil) {
        Task { await session.sync?.scan(source.id, folder: folder) }
    }

    @ViewBuilder
    private func sourceMenu(_ source: SourceRow) -> some View {
        Button {
            rescan(source)
        } label: {
            Label("重新扫描", systemImage: "arrow.clockwise")
        }
        .disabled(isScanning(source))
        Button {
            reveal(path: source.lastKnownPath, bookmark: source.rootBookmark)
        } label: {
            Label("在访达中显示", systemImage: "arrow.up.forward.app")
        }
        Divider()
        if needsReconnecting(source) {
            Button {
                Task { await session.sync?.reconnect(source.id) }
            } label: {
                Label("重新连接…", systemImage: "link")
            }
        }
        Button(role: .destructive) {
            pendingRemoval = source
        } label: {
            Label("移除来源…", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func folderMenu(_ path: String, of source: SourceRow) -> some View {
        if !path.isEmpty {
            let excluded = source.excludedPaths
                .filter { path == $0 || path.hasPrefix($0 + "/") }
                .min { $0.count < $1.count }
            if excluded == nil {
                Button {
                    rescan(source, folder: path)
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
                .disabled(isScanning(source))
            }
            Button {
                reveal(path: (source.lastKnownPath as NSString).appendingPathComponent(path), bookmark: nil)
            } label: {
                Label("在访达中显示", systemImage: "arrow.up.forward.app")
            }
            Divider()
            Button {
                Task { await session.importer?.setExcluded(excluded == nil, folder: excluded ?? path, of: source) }
            } label: {
                Label(excluded == nil ? "排除此文件夹" : "取消排除文件夹", systemImage: excluded == nil ? "eye.slash" : "eye")
            }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detailPane: some View {
        if page.selectedSource != nil || page.selectedServer != nil || page.selection == .standalone {
            ScrollView {
                detailContent
                    .padding(22)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayerSpace }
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
        } else if let server = page.selectedServer {
            VStack(alignment: .leading, spacing: 18) {
                serverHeader(server)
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
        } else if page.isLoaded {
            VStack(spacing: 9) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(themeStore.accentColor)
                Text(MusicServers.areOffered ? "添加音乐文件夹或音乐服务器，在这里分别浏览。" : "添加音乐文件夹，按原有的层级浏览歌曲。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button(MusicServers.areOffered ? "添加音乐来源…" : "添加音乐…", action: addSource)
                .buttonStyle(AppPanelButtonStyle())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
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
            removeButton(source)
        }
    }

    private func removeButton(_ source: SourceRow) -> some View {
        Button(role: .destructive) {
            pendingRemoval = source
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .frame(width: Self.sourceActionControlSize, height: Self.sourceActionControlSize, alignment: .center)
        .background(Color.red.opacity(0.12), in: Circle())
        .contentShape(Circle())
        .help("移除来源")
        .accessibilityLabel("移除来源")
    }

    private func rescanButton(_ source: SourceRow) -> some View {
        let isScanning = isScanning(source)
        return Button {
            rescan(source)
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
                    .foregroundStyle(statusColor(source))
                Text(Self.statusTitle(source))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 8)
                Button("重新连接…") {
                    Task { await session.sync?.reconnect(source.id) }
                }
                .buttonStyle(AppPanelButtonStyle())
            }
            .padding(12)
            .background(
                statusColor(source).opacity(0.10),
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
                    let bound = Set(source.bindings.filter { $0.relativePath.isEmpty }.map(\.playlistID))
                    let candidates = trackActions.playlists().filter { !$0.isOnServer && !bound.contains($0.id) }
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
                        Image(systemName: "music.note.list")
                            .foregroundStyle(themeStore.accentColor)
                            .frame(width: 20)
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
        case .server(_, nil): "全部歌曲"
        case .server(_, .album(let id)): page.serverGroups.value?.albums.first { $0.id == id }?.name ?? "专辑"
        case .server(_, .artist(let id)): page.serverGroups.value?.artists.first { $0.id == id }?.name ?? "艺人"
        case .server(_, .downloaded): "已下载"
        case .server(_, .gone): "服务器已删除"
        }
    }

    private var emptyText: String {
        switch page.selection {
        case .server(_, .downloaded): "还没有下载歌曲。在歌曲、专辑或播放列表的右键菜单中选择“下载”，断开网络后也能播放。"
        case .server(_, .gone): "没有已删除的歌曲"
        default: "这个位置目前没有歌曲"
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
                    if page.isAskingServer {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("正在搜索服务器")
                    }
                    Text("\(tracks.count) 首")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            serverPartNote(tracks)
            if tracks.isEmpty {
                Text(page.isSearching ? "没有匹配的歌曲" : emptyText)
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
            if !track.available {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .frame(width: 20)
                    .help(page.serverID == nil ? "找不到文件" : "服务器上已没有这首歌")
                    .accessibilityLabel(page.serverID == nil ? "找不到文件" : "服务器上已没有这首歌")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title.isEmpty ? "未知歌曲" : track.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(track.artist.isEmpty ? "未知艺人" : track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if page.serverID != nil, let downloads = session.downloads {
                SongDownloadMark(service: downloads, trackID: track.id)
                    .foregroundStyle(.secondary)
            }
            if !track.path.isEmpty {
                Text(page.shownPath(of: track))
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
        if case .server(let server, let part) = page.selection {
            Divider()
            DownloadMenuItems(downloads: trackActions.downloads, subject: .tracks([track.id]))
            if part == .gone {
                Button(role: .destructive) { clear([track.id], of: server, .gone) } label: { Label("从资料库清除", systemImage: "trash") }
            }
        }
        if !track.path.isEmpty {
            Divider()
            Button {
                let path = source.map { ($0.lastKnownPath as NSString).appendingPathComponent(track.path) } ?? track.path
                reveal(path: path, bookmark: nil)
            } label: {
                Label("在访达中显示", systemImage: "arrow.up.forward.app")
            }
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

    /// A click plays from the song, or picks it in selection mode.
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

    // MARK: Source status

    private static func statusTitle(_ source: SourceRow) -> String {
        switch source.status {
        case "stale": "来源需要重新连接"
        case "permissionDenied": "来源权限失效"
        case "offline": "来源暂时离线"
        default: "来源可用"
        }
    }

    private static func statusIcon(_ source: SourceRow) -> String {
        switch source.status {
        case "stale", "permissionDenied": "lock.trianglebadge.exclamationmark"
        case "offline": "externaldrive.badge.xmark"
        default: "checkmark.circle.fill"
        }
    }

    private func statusColor(_ source: SourceRow) -> Color {
        switch source.status {
        case "stale", "permissionDenied": .orange
        case "offline": .secondary
        default: themeStore.accentColor
        }
    }
}

/// The system sidebar's material, for a source list that is not a `List`.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
