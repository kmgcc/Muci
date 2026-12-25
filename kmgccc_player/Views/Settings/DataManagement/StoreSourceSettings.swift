//
//  StoreSourceSettings.swift
//  kmgccc_player
//
//  The music sources of a library that plays songs in place, and what
//  importing and deleting songs do with their files.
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
    @State private var deletePolicy = ReferencedTrackDeletePolicy.onlyLibrary
    @State private var importPlacement = ImportFilePlacement.inPlace
    /// The source imported songs go to.
    @State private var importFolderID: String?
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
            preferencesSection
        }
        .task(id: session.generation) {
            sources.start(session: session, dependency: ChangeDependency(collections: [.sources, .playlists])) { try $0.sources() }
            deletePolicy = (try? await session.deletePolicy()) ?? .onlyLibrary
            importPlacement = await session.importPlacement()
        }
        // The only folder is the choice until there are several.
        .task(id: rows.map(\.id)) { importFolderID = (try? await session.importFolder())?.id }
        .onDisappear { sources.stop() }
        .sourceRemovalConfirmation($pendingRemoval, in: session)
    }

    private var sourceSection: some View {
        SettingsSection("音乐来源", headerTrailing: {
            HStack(spacing: 4) {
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
                Button {
                    Task {
                        guard let urls = await StoreImportService.pickFiles() else { return }
                        await session.importer?.importFiles(urls, to: .init(), origin: .setup)
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .help("添加音乐")
                .accessibilityLabel("添加音乐")
            }
        }) {
            VStack(alignment: .leading, spacing: 10) {
                if rows.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "folder")
                        Text("尚未添加来源")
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
                            selection: Binding(get: { importPlacement }, set: save),
                            label: { $0.dialogDisplayTitle }
                        )
                    }
                    if importPlacement != .inPlace { importFolderRow }
                }
                .settingsSearchAnchor("library.importPlacement")
                HStack(spacing: 12) {
                    Text("删除歌曲")
                        .font(.callout)
                    Spacer(minLength: 8)
                    AppDialogCapsuleSlider(
                        segments: ReferencedTrackDeletePolicy.allCases,
                        selection: Binding(get: { deletePolicy }, set: save),
                        label: { $0.dialogDisplayTitle }
                    )
                }
                .settingsSearchAnchor("library.deletion")
            }
        }
    }

    private var importFolderRow: some View {
        let folders = rows.filter { $0.kind == .directory }
        let chosen = folders.first { $0.id == importFolderID }
        return HStack(spacing: 12) {
            Text("存放位置")
                .font(.callout)
            Spacer(minLength: 8)
            Menu {
                ForEach(folders) { folder in
                    Button { save(folder: folder.id) } label: {
                        if folder.id == importFolderID {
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
        let previous = importPlacement
        let policy = configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
        withAnimation(policy.animation(for: motionTokens[.microInteraction])) { importPlacement = placement }
        Task {
            do {
                try await session.setImportPlacement(placement)
            } catch {
                Log.error("[StoreSourceSettings] import placement not saved: \(error)", category: .library)
                if importPlacement == placement { importPlacement = previous }
                appSession.uiState.showSidebarNotice("未能保存导入方式", style: .warning)
            }
        }
    }

    private func save(folder: String) {
        let previous = importFolderID
        importFolderID = folder
        Task {
            do {
                try await session.setImportFolder(folder)
            } catch {
                Log.error("[StoreSourceSettings] import folder not saved: \(error)", category: .library)
                if importFolderID == folder { importFolderID = previous }
                appSession.uiState.showSidebarNotice("未能保存存放位置", style: .warning)
            }
        }
    }

    private func addFolder() {
        Task {
            do {
                if let source = try await session.importer?.addFolder(to: session) { importFolderID = source.id }
            } catch {
                Log.error("[StoreSourceSettings] import folder not added: \(error)", category: .library)
                appSession.uiState.showSidebarNotice("未能添加这个文件夹", style: .warning)
            }
        }
    }

    private func save(_ policy: ReferencedTrackDeletePolicy) {
        let previous = deletePolicy
        deletePolicy = policy
        Task {
            do {
                try await session.setDeletePolicy(policy)
            } catch {
                Log.error("[StoreSourceSettings] delete policy not saved: \(error)", category: .library)
                if deletePolicy == policy { deletePolicy = previous }
                appSession.uiState.showSidebarNotice("未能保存删除方式", style: .warning)
            }
        }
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
