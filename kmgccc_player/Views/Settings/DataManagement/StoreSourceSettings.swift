//
//  StoreSourceSettings.swift
//  kmgccc_player
//
//  The music sources of a library, on this Mac and elsewhere, and what
//  importing and deleting songs do with files that stay in place.
//

import MotionKit
import MuciLibraryStore
import SwiftUI

struct StoreSourceSettings: View {
    let session: StoreLibrarySession

    @EnvironmentObject private var appSession: AppSessionHost
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    @State private var sources = LiveQueryModel<[SourceRow]>()
    /// What the library holds, whoever changed it.
    @State private var servers = LiveQueryModel<[ServerOverview]>()
    @State private var isAdding = false
    @State private var addsLocalFiles = false
    @State private var chosenMode: MusicLibraryMode?
    @State private var stored = LiveQueryModel<StoreFilePreferences>()
    /// What the controls show: a choice made here shows before it is saved.
    @State private var preferences = StoreFilePreferences()
    @State private var pendingSaves = 0
    @State private var pendingRemoval: SourceRow?
    @State private var isExpanded = false

    /// Long source lists collapse to this many rows until expanded.
    private static let collapsedCount = 6

    private var rows: [SourceRow] { sources.value ?? [] }
    private var scanning: Set<String> { session.sync?.scanning ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            sourceSection
                .settingsSearchAnchor("library.sources")
            if session.capabilities.followsFolders { preferencesSection }
        }
        .task(id: session.generation) {
            sources.start(session: session, dependency: ChangeDependency(collections: [.sources, .playlists])) { try $0.sources() }
            StoreServerRows.query(servers, in: session)
            stored.start(session: session, dependency: StoreFilePreferences.dependency) { try StoreFilePreferences.read($0) }
        }
        .onChange(of: stored.value) { _, value in
            if let value, pendingSaves == 0 { show(value) }
        }
        .onDisappear {
            sources.stop()
            servers.stop()
            stored.stop()
        }
        .sourceRemovalConfirmation($pendingRemoval, in: session)
        .sheet(isPresented: $isAdding, onDismiss: addLocalFiles) {
            if let service = session.servers {
                MusicSourceSheet(service: service, libraryName: session.info?.displayName ?? "", asksForMode: session.mode == .undecided) { mode in
                    chosenMode = mode
                    addsLocalFiles = true
                }
            }
        }
    }

    /// Once the sheet is gone: the file panel hangs on the same window.
    private func addLocalFiles() {
        guard addsLocalFiles else { return }
        addsLocalFiles = false
        Task {
            guard let urls = await StoreImportService.pickFiles() else { return }
            if let chosenMode, session.mode == .undecided {
                do { try await session.chooseMode(chosenMode) } catch {
                    Log.error("[StoreSourceSettings] library mode not saved: \(error)", category: .library)
                    return appSession.uiState.showSidebarNotice("未能保存存放方式", style: .warning)
                }
            }
            await session.importer?.importFiles(urls, to: .init(), origin: .setup)
        }
    }

    private var sourceSection: some View {
        SettingsSection("音乐来源", headerTrailing: {
            HStack(spacing: 4) {
                if session.capabilities.followsFolders {
                    Button {
                        Task { await session.sync?.scanAll() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .help("完整扫描全部来源")
                    .accessibilityLabel("完整扫描全部来源")
                    .disabled(rows.isEmpty || !scanning.isEmpty)
                }
                Button { isAdding = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .help("添加音乐来源")
                .accessibilityLabel("添加音乐来源")
                .disabled(session.servers == nil)
            }
        }) {
            VStack(alignment: .leading, spacing: 10) {
                if rows.isEmpty, servers.value?.isEmpty != false {
                    HStack(spacing: 10) {
                        Image(systemName: "folder")
                        Text(session.mode == .managed ? "本地音乐收存在资料库中" : "尚未添加来源")
                            .font(.callout)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    ForEach(isExpanded ? rows : Array(rows.prefix(Self.collapsedCount))) { source in
                        MusicSourceSettingsRow(
                            name: source.displayName,
                            path: source.lastKnownPath,
                            mode: source.kind == .directory ? .directory : .file,
                            status: ReferencedSourceStatus(rawValue: source.status) ?? .available,
                            isScanning: scanning.contains(source.id),
                            scanFailed: session.sync?.failed.contains(source.id) == true,
                            onRescan: { Task { await session.sync?.scan(source.id) } },
                            onReconnect: { Task { await session.sync?.reconnect(source.id) } },
                            onRemove: { pendingRemoval = source }
                        )
                        .settingsSearchAnchor("library.source.\(source.id)")
                    }
                }
                if rows.count > Self.collapsedCount { expandButton }
                if let service = session.servers, let servers = servers.value, !servers.isEmpty {
                    StoreServerRows(rows: servers, service: service)
                }
            }
        }
    }

    private var expandButton: some View {
        Button {
            let policy = configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
            withAnimation(policy.animation(for: motionTokens[.microInteraction])) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(isExpanded ? "收起" : "显示全部 \(rows.count) 个来源")
                    .font(.callout)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    private var preferencesSection: some View {
        SettingsSection("偏好设置") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Text("导入歌曲")
                            .font(.callout)
                        Spacer(minLength: 8)
                        AppDialogCapsuleSlider(
                            segments: ImportFilePlacement.allCases,
                            selection: Binding(get: { preferences.importPlacement }, set: save),
                            label: { $0.dialogDisplayTitle }
                        )
                    }
                    if preferences.importPlacement != .inPlace { importFolderRow }
                }
                .settingsSearchAnchor("library.importPlacement")
                HStack(spacing: 12) {
                    Text("删除歌曲")
                        .font(.callout)
                    Spacer(minLength: 8)
                    AppDialogCapsuleSlider(
                        segments: ReferencedTrackDeletePolicy.allCases,
                        selection: Binding(get: { preferences.deletePolicy }, set: save),
                        label: { $0.dialogDisplayTitle }
                    )
                }
                .settingsSearchAnchor("library.deletion")
            }
        }
    }

    private var importFolderRow: some View {
        let folders = rows.filter { $0.kind == .directory }
        let chosen = folders.first { $0.id == preferences.importFolderID }
        return HStack(spacing: 12) {
            Text("存放位置")
                .font(.callout)
            Spacer(minLength: 8)
            Menu {
                ForEach(folders) { folder in
                    Button { save(folder: folder.id) } label: {
                        if folder.id == preferences.importFolderID {
                            Label(folder.displayName, systemImage: "checkmark")
                        } else {
                            Text(folder.displayName)
                        }
                    }
                    .help(folder.lastKnownPath)
                }
                if !folders.isEmpty { Divider() }
                Button("其他文件夹…", action: addFolder)
            } label: {
                Text(chosen?.displayName ?? "选择文件夹")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .audioDSPCapsuleButtonStyle()
            .help(chosen?.lastKnownPath ?? "选择文件夹")
        }
    }

    private func save(_ placement: ImportFilePlacement) {
        var chosen = preferences
        chosen.importPlacement = placement
        save(chosen, problem: "未能保存导入方式") { try await $0.setImportPlacement(placement) }
    }

    private func save(folder: String) {
        var chosen = preferences
        chosen.importFolderID = folder
        save(chosen, problem: "未能保存存放位置") { try await $0.setImportFolder(folder) }
    }

    private func addFolder() {
        Task {
            do {
                _ = try await session.importer?.addFolder(to: session)
            } catch {
                Log.error("[StoreSourceSettings] import folder not added: \(error)", category: .library)
                appSession.uiState.showSidebarNotice("未能添加这个文件夹", style: .warning)
            }
        }
    }

    private func save(_ policy: ReferencedTrackDeletePolicy) {
        var chosen = preferences
        chosen.deletePolicy = policy
        save(chosen, problem: "未能保存删除方式") { try await $0.setDeletePolicy(policy) }
    }

    /// Shows `chosen` at once. What the library holds takes over again when
    /// the last save has ended, whether it succeeded or not.
    private func save(_ chosen: StoreFilePreferences, problem: String,
                      _ body: @escaping (StoreLibrarySession) async throws -> Void) {
        show(chosen)
        pendingSaves += 1
        Task {
            do {
                try await body(session)
            } catch {
                Log.error("[StoreSourceSettings] \(problem): \(error)", category: .library)
                appSession.uiState.showSidebarNotice(problem, style: .warning)
            }
            let saved = try? await session.read { try StoreFilePreferences.read($0).value }
            pendingSaves -= 1
            if let saved, pendingSaves == 0 { show(saved) }
        }
    }

    private func show(_ value: StoreFilePreferences) {
        guard value != preferences else { return }
        let policy = configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
        withAnimation(policy.animation(for: motionTokens[.microInteraction])) { preferences = value }
    }
}

extension View {
    /// Asked in the settings and on the sources page before a source leaves.
    func sourceRemovalConfirmation(_ pending: Binding<SourceRow?>, in session: StoreLibrarySession) -> some View {
        confirmationDialog(
            "移除“\(pending.wrappedValue?.displayName ?? "")”？",
            isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
            presenting: pending.wrappedValue
        ) { source in
            Button("移除来源", role: .destructive) {
                Task { await session.importer?.removeSource(source.id) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("其中的歌曲将从资料库移除，原文件保留在原处。")
        }
    }
}
