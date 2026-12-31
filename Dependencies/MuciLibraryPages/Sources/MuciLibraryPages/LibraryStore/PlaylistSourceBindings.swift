//
//  PlaylistSourceBindings.swift
//  kmgccc_player
//
//  Which folders a playlist follows: the button in the playlist header that
//  lists, adds and removes them, and the question asked before one is added
//  or removed, there and on the folders page.
//

import AppKit
import MotionKit
import MuciLibraryStore
import MuciPlayer
import MuciTheme
import SwiftUI

/// A playlist about to follow a folder, or to stop.
public struct PlaylistBindingQuestion: Identifiable, Equatable {
    enum Change: Equatable {
        case follow(source: String, folder: String)
        case unfollow(binding: String)
    }

    let change: Change
    let playlistID: String
    let playlistName: String
    /// The source, or the folder of it.
    let place: String
    /// Songs that join at once, or that only this folder put there.
    let count: Int
    public let id = UUID()

    static func place(_ source: String, _ folder: String) -> String {
        folder.isEmpty ? source : (folder as NSString).lastPathComponent
    }

    @MainActor
    public static func follow(_ source: SourceRow, folder: String = "", playlist: String, named name: String, in session: StoreLibrarySession) async -> Self? {
        let id = source.id
        guard let count = try? await session.read({ try $0.tracksJoining(playlist: playlist, source: id, folder: folder) }) else { return nil }
        return Self(change: .follow(source: id, folder: folder), playlistID: playlist, playlistName: name, place: place(source.displayName, folder), count: count)
    }

    /// Nil when no song depends on it: then there is nothing to ask.
    @MainActor
    public static func unfollow(_ binding: SourceBinding, of source: SourceRow, in session: StoreLibrarySession) async -> Self? {
        let id = binding.id
        guard let count = try? await session.read({ try $0.tracksOnlyHeld(byBinding: id) }), count > 0 else { return nil }
        return Self(change: .unfollow(binding: id), playlistID: binding.playlistID, playlistName: binding.playlistName,
                    place: place(source.displayName, binding.relativePath), count: count)
    }

    var title: String {
        switch change {
        case .follow: "绑定“\(place)”？"
        case .unfollow: "解除与“\(place)”的绑定？"
        }
    }

    var message: String {
        switch change {
        case .follow:
            (count > 0 ? "其中 \(count) 首歌曲会加入“\(playlistName)”，" : "") + "以后放进这个文件夹的歌曲会自动加入\(count > 0 ? "" : "“\(playlistName)”")。"
        case .unfollow:
            "“\(playlistName)”里有 \(count) 首歌曲由这个文件夹自动加入。解除后同步停止，这些歌曲可以一并移出，也可以留下。"
        }
    }
}

extension View {
    public func playlistBindingQuestion(_ question: Binding<PlaylistBindingQuestion?>, writes: @escaping () -> StoreLibraryWrites?) -> some View {
        confirmationDialog(
            question.wrappedValue?.title ?? "",
            isPresented: Binding(get: { question.wrappedValue != nil }, set: { if !$0 { question.wrappedValue = nil } }),
            presenting: question.wrappedValue
        ) { asked in
            switch asked.change {
            case .follow(let source, let folder):
                Button("绑定") { Task { await writes()?.bind(source, folder: folder, to: asked.playlistID) } }
            case .unfollow(let binding):
                Button("解除并移出 \(asked.count) 首歌曲", role: .destructive) { Task { await writes()?.unbind(binding) } }
                Button("解除并保留歌曲") { Task { await writes()?.unbind(binding, keepingTracks: true) } }
            }
            Button("取消", role: .cancel) {}
        } message: { asked in
            Text(asked.message)
        }
    }
}

/// In the header of a playlist whose library plays files in place. Shown
/// while the playlist is edited, and always when it follows a folder.
struct PlaylistSourceButton: View {
    let session: StoreLibrarySession
    let playlistID: String
    let playlistName: String
    let isEditing: Bool
    let buttonHeight: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(UIStateViewModel.self) private var uiState: UIStateViewModel?
    @EnvironmentObject private var themeStore: ThemeStore

    @State private var sources = LiveQueryModel<[SourceRow]>()
    @State private var isListPresented = false
    @State private var question: PlaylistBindingQuestion?

    private struct Followed: Identifiable {
        let source: SourceRow
        let binding: SourceBinding
        var id: String { binding.id }
    }

    private var followed: [Followed] {
        (sources.value ?? []).flatMap { source in
            source.bindings.filter { $0.playlistID == playlistID }.map { Followed(source: source, binding: $0) }
        }
    }

    /// Folders the playlist does not follow whole yet.
    private var candidates: [SourceRow] {
        let whole = Set(followed.filter { $0.binding.relativePath.isEmpty }.map(\.source.id))
        return (sources.value ?? []).filter { $0.kind == .directory && !whole.contains($0.id) }
    }

    var body: some View {
        Group {
            if isEditing || !followed.isEmpty {
                HeaderEditButton(isEditing: false, colorScheme: colorScheme, buttonHeight: buttonHeight,
                                 symbolName: followed.isEmpty ? "folder.badge.plus" : "folder.badge.gearshape") { isListPresented = true }
                    .help(followed.isEmpty ? "绑定文件夹" : "同步自 " + followed.map { PlaylistBindingQuestion.place($0.source.displayName, $0.binding.relativePath) }.joined(separator: "、"))
                    .accessibilityLabel("同步来源")
                    .popover(isPresented: $isListPresented, arrowEdge: .bottom) { list }
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: session.generation) {
            sources.start(session: session, dependency: ChangeDependency(collections: [.sources, .playlists])) { try $0.sources() }
        }
        .onDisappear { sources.stop() }
        .playlistBindingQuestion($question) { writes }
    }

    private var writes: StoreLibraryWrites { StoreLibraryWrites(session: session, uiState: uiState) }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("同步来源")
                    .font(.headline)
                Spacer()
                Menu {
                    ForEach(candidates) { source in
                        Button(source.displayName) { follow(source) }
                    }
                    if !candidates.isEmpty { Divider() }
                    Button("选择其中的文件夹…", action: chooseFolder)
                } label: {
                    Label("绑定文件夹", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            if followed.isEmpty {
                Text("绑定文件夹后，其中的歌曲会自动加入这个播放列表。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(followed) { item in
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(themeStore.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.source.displayName)
                                .lineLimit(1)
                            if !item.binding.relativePath.isEmpty {
                                Text("仅同步 \(item.binding.relativePath)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("解除绑定", role: .destructive) { unfollow(item) }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.red)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    private func follow(_ source: SourceRow, folder: String = "") {
        isListPresented = false
        Task { question = await .follow(source, folder: folder, playlist: playlistID, named: playlistName, in: session) }
    }

    private func unfollow(_ item: Followed) {
        isListPresented = false
        Task {
            question = await .unfollow(item.binding, of: item.source, in: session)
            if question == nil { await writes.unbind(item.binding.id) }
        }
    }

    /// One folder inside a source the library has already.
    private func chooseFolder() {
        isListPresented = false
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "选择音乐来源里的一个文件夹。"
        panel.prompt = "绑定"
        panel.directoryURL = (sources.value ?? []).first { $0.kind == .directory }.flatMap { session.sourceURL($0.id) }
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            let path = url.standardizedFileURL.path
            for source in sources.value ?? [] where source.kind == .directory {
                let root = (session.sourceURL(source.id)?.standardizedFileURL.path ?? source.lastKnownPath)
                if path == root { return follow(source) }
                if path.hasPrefix(root + "/") { return follow(source, folder: String(path.dropFirst(root.count + 1))) }
            }
            uiState?.showSidebarNotice("“\(url.lastPathComponent)”在音乐来源之外，请先将它添加为来源", style: .warning)
        }
    }
}
