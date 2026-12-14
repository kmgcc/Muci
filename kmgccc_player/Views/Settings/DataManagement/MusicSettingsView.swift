import AppKit
import MotionKit
import SwiftUI

struct MusicSettingsView: View {
    @EnvironmentObject private var appSession: AppSessionHost
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var registry = MusicLibraryRegistry()
    @State private var errorMessage: String?
    @State private var isUpdatingScanPreference = false
    @State private var pendingLibraryRemoval: MusicLibraryBookmark?
    private var flow: LibrarySetupViewModel { appSession.librarySetupFlow }
    private var activeContext: LibraryContext? { appSession.activeLibraryBinding.context }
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
                if !session.isManaged { StoreSourceSettings(session: session) }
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

            LibraryEnrichmentSettingsSection()
                .settingsSearchAnchor("library.enrichment")

            if let session = appSession.storeSession {
                StoreLibraryProblemSections(session: session)
            }
        }
        .task(id: appSession.activeLibraryBinding.generation) {
            await reload()
        }
        .onChange(of: flow.presentation) { _, presentation in
            guard presentation != .none else { return }
            LibrarySetupPanelPresenter.present(appSession: appSession) { await reload() }
        }
        .confirmationDialog(
            "移到废纸篓？",
            isPresented: Binding(get: { pendingLibraryRemoval != nil }, set: { if !$0 { pendingLibraryRemoval = nil } })
        ) {
            Button("移到废纸篓", role: .destructive) { removePendingLibrary() }
            Button("取消", role: .cancel) { pendingLibraryRemoval = nil }
        } message: {
            if let library = pendingLibraryRemoval {
                let dataMessage = library.modeProjection == .managed
                    ? "资料库中的音乐和数据将移到废纸篓。"
                    : "资料库数据将移到废纸篓，原位置的音乐不会删除。"
                Text("资料库：\(library.displayName)\n位置：\(library.lastKnownPath)\n\(dataMessage)")
            }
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
                if registry.libraries.isEmpty {
                    settingsEmptyState("还没有资料库", systemImage: "externaldrive")
                } else {
                    ForEach(registry.libraries) { library in
                        libraryRow(library)
                    }
                }
            }
        }
    }

    private func revealLibrary(_ library: MusicLibraryBookmark) {
        guard FinderRevealHelper.reveal(path: library.lastKnownPath, bookmarkData: library.rootBookmarkData) else {
            appSession.uiState.showSidebarNotice(
                "资料库位置无法访问，可能已被移动或删除。",
                style: .warning
            )
            return
        }
    }

    private func libraryRow(_ library: MusicLibraryBookmark) -> some View {
        MusicLibrarySettingsRow(
            name: library.displayName,
            path: library.lastKnownPath,
            mode: library.modeProjection,
            isActive: library.id == activeContext?.id,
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

    private func reload() async {
        registry = await appSession.musicLibraryRegistrySnapshot()
    }

    private func open(_ library: MusicLibraryBookmark) {
        guard library.id != activeContext?.id else { return }
        let operation = flow.beginOperation()
        errorMessage = nil
        Task {
            do {
                let sourceIDs = try await appSession.activateRegisteredLibrary(id: library.id)
                guard flow.isCurrentOperation(operation) else { return }
                if sourceIDs.isEmpty {
                    flow.completeAndDismiss()
                } else {
                    flow.present(.sourceReconnect(libraryID: library.id, sourceIDs: sourceIDs))
                }
                await reload()
            } catch RegisteredLibraryActivationError.reconnectRequired {
                guard flow.isCurrentOperation(operation) else { return }
                flow.present(.reconnectRequired(libraryID: library.id, mode: library.modeProjection))
            } catch is CancellationError {
                guard flow.isCurrentOperation(operation) else { return }
                flow.finishOperation()
            } catch {
                guard flow.isCurrentOperation(operation) else { return }
                let message = LibraryOpenFailure.message(for: error)
                flow.fail(message)
                errorMessage = message
            }
        }
    }

    private func openLibraryPanel() {
        chooseDirectory(prompt: "打开") { url, access in
            let operation = flow.beginOperation()
            errorMessage = nil
            Task {
                defer { access.release() }
                do {
                    let sourceIDs = try await appSession.openMusicLibrary(at: url)
                    guard flow.isCurrentOperation(operation) else { return }
                    if let libraryID = appSession.activeLibraryBinding.context?.id,
                       !sourceIDs.isEmpty {
                        flow.present(.sourceReconnect(libraryID: libraryID, sourceIDs: sourceIDs))
                    } else {
                        flow.completeAndDismiss()
                    }
                    await reload()
                } catch is CancellationError {
                    guard flow.isCurrentOperation(operation) else { return }
                    flow.finishOperation()
                } catch {
                    guard flow.isCurrentOperation(operation) else { return }
                    let message = LibraryOpenFailure.message(for: error)
                    flow.fail(message)
                    errorMessage = message
                }
            }
        }
    }

    private func chooseDirectory(
        prompt: String,
        completion: @escaping (URL, LibraryInitialImportSelection) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        panel.begin { result in
            if result == .OK, let url = panel.url {
                completion(url, LibraryInitialImportSelection(urls: [url]))
            }
        }
    }

    private func removePendingLibrary() {
        guard let library = pendingLibraryRemoval else { return }
        pendingLibraryRemoval = nil
        let operation = flow.beginOperation()
        Task {
            let latestRegistry = await appSession.musicLibraryRegistrySnapshot()
            guard let latest = latestRegistry.library(id: library.id),
                  latest.lastKnownPath == library.lastKnownPath,
                  latest.modeProjection == library.modeProjection else {
                guard flow.isCurrentOperation(operation) else { return }
                flow.fail("资料库列表已变化，请重新加载后再操作。")
                errorMessage = "资料库列表已变化，未执行删除。"
                await reload()
                return
            }
            do {
                _ = try await appSession.removeMusicLibrary(id: library.id)
                guard flow.isCurrentOperation(operation) else { return }
                flow.completeAndDismiss()
                await reload()
            } catch {
                guard flow.isCurrentOperation(operation) else { return }
                flow.fail("无法移到废纸篓。")
                errorMessage = "资料库没有删除：\(error.localizedDescription)"
            }
        }
    }

    private func updateAutomaticScanPreference(_ enabled: Bool) {
        guard let context = activeContext, !isUpdatingScanPreference else { return }
        let generation = appSession.activeLibraryBinding.generation
        isUpdatingScanPreference = true
        Task { @MainActor in
            defer { isUpdatingScanPreference = false }
            do {
                try await appSession.setAutomaticLibraryScanEnabled(enabled, libraryID: context.id)
            } catch {
                guard appSession.activeLibraryBinding.generation == generation else { return }
                errorMessage = "无法更新自动扫描。"
            }
        }
    }

}

// Production fixture previews are defined in MusicSettingsContent.swift.
