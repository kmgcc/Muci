import AppKit
import MotionKit
import MuciInterface
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

struct MusicSettingsView: View {
    @EnvironmentObject private var appSession: AppSessionHost
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var errorMessage: String?
    @State private var isUpdatingScanPreference = false
    @State private var pendingRecovery: LibraryManager.DamagedLibrary?
    @State private var pendingLibraryRemoval: LibraryManager.Entry?
    @State private var pendingLegacyRemoval: LegacyLibrary?
    private var flow: LibrarySetupViewModel { appSession.librarySetupFlow }
    private var libraries: LibraryManager { appSession.libraries }
    private var activeMode: MusicLibraryMode? { appSession.activeLibraryMode }
    private var isWorking: Bool { flow.operation == .working }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsSection("音乐存储方式") {
                HStack(spacing: 10) {
                    Text(storageModeDisplayTitle)
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text(storageModeDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
            }
            .settingsSearchAnchor("library.storage")

            librarySection
                .settingsSearchAnchor("library.libraries")
            if let session = appSession.storeSession {
                StoreLibraryOverviewSection(session: session)
                    .settingsSearchAnchor("library.overview")
                if MusicServers.areOffered || session.capabilities.followsFolders { StoreSourceSettings(session: session) }
                if session.servers?.states.isEmpty == false {
                    ServerSongSettings(session: session)
                        .settingsSearchAnchor("library.serverSongs")
                }
            }

            if let sync = appSession.storeSession?.sync {
                SettingsSection("扫描") {
                    SettingsSwitchRow(
                        title: "自动扫描资料库",
                        isOn: Binding(get: { sync.isAutomatic }, set: updateAutomaticScanPreference),
                        info: "音乐文件变化或磁盘重新连接时更新资料库。也可手动扫描。"
                    )
                    .disabled(isUpdatingScanPreference)
                }
                .settingsSearchAnchor("library.scan")
            }

            if let session = appSession.storeSession {
                StorageBackupsSection(session: session, refresh: {})
                    .settingsSearchAnchor("library.backups")
            }

            LibraryEnrichmentSettingsSection()
                .settingsSearchAnchor("library.enrichment")

            if let session = appSession.storeSession {
                StoreLibraryProblemSections(session: session)
            }
        }
        .onChange(of: flow.presentation) { _, presentation in
            guard presentation != .none else { return }
            LibrarySetupPanelPresenter.present(appSession: appSession)
        }
        .alert("恢复备份？", isPresented: Binding(get: { pendingRecovery != nil }, set: { if !$0 { pendingRecovery = nil } }), presenting: pendingRecovery) { damaged in
            Button("取消", role: .cancel) {}
            Button("恢复") { run { try await libraries.recoverDamaged(damaged) } }
        } message: { damaged in
            Text(LibraryManager.message(for: damaged))
        }
        .confirmationDialog(
            "移到废纸篓？",
            isPresented: Binding(get: { pendingLibraryRemoval != nil }, set: { if !$0 { pendingLibraryRemoval = nil } })
        ) {
            Button("移到废纸篓", role: .destructive) { removePendingLibrary() }
            Button("取消", role: .cancel) { pendingLibraryRemoval = nil }
        } message: {
            if let library = pendingLibraryRemoval {
                let dataMessage = switch library.libraryMode {
                case .managed: "资料库中的音乐和数据将移到废纸篓。"
                case .undecided: "资料库数据将移到废纸篓，服务器上的歌曲保留。"
                case .referenced, nil: "资料库数据将移到废纸篓，原位置的音乐不会删除。"
                }
                Text("资料库：\(library.displayName)\n位置：\(library.path)\n\(dataMessage)")
            }
        }
        .confirmationDialog(
            "将旧资料库移到废纸篓？",
            isPresented: Binding(get: { pendingLegacyRemoval != nil }, set: { if !$0 { pendingLegacyRemoval = nil } }),
            presenting: pendingLegacyRemoval
        ) { library in
            Button("移到废纸篓", role: .destructive) { run { try await libraries.removeLegacyLibrary(library) } }
            Button("取消", role: .cancel) {}
        } message: { library in
            Text(LibraryUpgradeText.removalMessage(library.root))
        }
        .alert("操作失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var storageModeDisplayTitle: String {
        activeMode?.dialogDisplayTitle ?? "未打开资料库"
    }

    private var storageModeDescription: String {
        switch activeMode {
        case .managed:
            return "音乐复制到资料库"
        case .referenced:
            return "音乐留在原位置，资料库保存索引"
        case .undecided:
            return "添加本地音乐时选择"
        case nil:
            return "打开或新建资料库后可选择"
        }
    }

    private var librarySection: some View {
        SettingsSection("资料库", headerTrailing: {
            Menu {
                Button("新建资料库…") { flow.present(.setup(.referenced)) }
                Button("打开资料库…") { openLibraryPanel() }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("添加资料库")
            .accessibilityLabel("添加资料库")
            .disabled(isWorking)
        }) {
            VStack(alignment: .leading, spacing: 10) {
                if libraries.libraries.isEmpty, libraries.legacyLibraries.isEmpty {
                    settingsEmptyState("还没有资料库", systemImage: "externaldrive")
                } else {
                    ForEach(libraries.libraries) { library in
                        libraryRow(library)
                    }
                    ForEach(libraries.legacyLibraries) { library in
                        LegacyLibrarySettingsRow(
                            library: library,
                            onUpgrade: { appSession.libraryUpgrade.request(library) },
                            onReveal: { _ = FinderRevealHelper.reveal(path: library.root.path, bookmarkData: nil) },
                            onRemove: { pendingLegacyRemoval = library }
                        )
                        .disabled(isWorking)
                    }
                }
            }
        }
    }

    private func revealLibrary(_ library: LibraryManager.Entry) {
        guard FinderRevealHelper.reveal(path: library.path, bookmarkData: library.bookmark) else {
            appSession.uiState.showSidebarNotice(
                "资料库位置无法访问，可能已被移动或删除。",
                style: .warning
            )
            return
        }
    }

    private func libraryRow(_ library: LibraryManager.Entry) -> some View {
        MusicLibrarySettingsRow(
            name: library.displayName,
            path: library.path,
            mode: library.libraryMode ?? .referenced,
            isActive: isOpen(library),
            onOpen: { open(library) },
            onReveal: { revealLibrary(library) },
            onRemove: { pendingLibraryRemoval = library }
        )
        .disabled(isWorking)
        .opacity(isWorking ? 0.72 : 1)
    }

    private func settingsEmptyState(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func isOpen(_ library: LibraryManager.Entry) -> Bool {
        library.uuid == libraries.session?.context.id
    }

    private func open(_ library: LibraryManager.Entry) {
        guard !isOpen(library), let id = library.uuid else { return }
        run { try await libraries.open(id) } failure: { error in
            if case LibraryManagerError.damaged = error, let damaged = libraries.damaged, damaged.backup != nil {
                flow.finishOperation()
                pendingRecovery = damaged
                return false
            }
            guard case LibraryManagerError.missing = error else { return true }
            flow.present(.reconnectRequired(libraryID: id, mode: library.libraryMode ?? .referenced))
            return false
        }
    }

    private func openLibraryPanel() {
        chooseDirectory(prompt: "打开") { url in run { try await libraries.openChosen(at: url) } }
    }

    /// One library operation, with its failure shown unless `failure` deals
    /// with it.
    private func run(_ work: @escaping @MainActor () async throws -> some Sendable, failure: @escaping @MainActor (any Error) -> Bool = { _ in true }) {
        let operation = flow.beginOperation()
        errorMessage = nil
        Task {
            do {
                _ = try await work()
                guard flow.isCurrentOperation(operation) else { return }
                flow.completeAndDismiss()
            } catch {
                guard flow.isCurrentOperation(operation), failure(error) else { return }
                let message = LibraryManagerError.message(for: error)
                flow.fail(message)
                errorMessage = message
            }
        }
    }

    private func chooseDirectory(
        prompt: String,
        completion: @escaping (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        panel.begin { result in
            if result == .OK, let url = panel.url {
                completion(url)
            }
        }
    }

    private func removePendingLibrary() {
        guard let id = pendingLibraryRemoval?.uuid else { return }
        pendingLibraryRemoval = nil
        run { try await libraries.remove(id) }
    }

    private func updateAutomaticScanPreference(_ enabled: Bool) {
        guard let sync = appSession.storeSession?.sync, !isUpdatingScanPreference else { return }
        isUpdatingScanPreference = true
        Task {
            defer { isUpdatingScanPreference = false }
            do { try await sync.setAutomatic(enabled) } catch { errorMessage = "无法更新自动扫描。" }
        }
    }
}

// Production fixture previews are defined in MusicSettingsContent.swift.
