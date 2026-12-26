import AppKit
import MuciLibraryStore
import PluginKit
import PopupKit
import SwiftUI

struct LibrarySetupFlow: View {
    @Bindable var flow: LibrarySetupViewModel
    let onChange: @MainActor () async -> Void
    /// Called after the user explicitly dismisses the flow (取消/关闭) so a
    /// hosting window can close deterministically instead of relying on view
    /// diffing of the presentation state.
    var onRequestClose: () -> Void = {}

    @EnvironmentObject private var appSession: AppSessionHost
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var isPlaylistCreationPromptPresented = false
    @State private var shouldPresentPlaylistSourceSelectionAfterPromptDismiss = false
    @State private var isPlaylistSourceSelectionPresented = false

    @ViewBuilder
    var body: some View {
        Group {
            switch flow.presentation {
            case let .reconnectRequired(libraryID, mode):
                LibraryReconnectView(
                    flow: flow,
                    libraryID: libraryID,
                    mode: mode,
                    onChange: onChange,
                    onRequestClose: onRequestClose
                )
                .id("library-\(libraryID.uuidString)")
            case .none:
                EmptyView()
            default:
                setupDialog
            }
        }
        .sheet(isPresented: $isPlaylistSourceSelectionPresented) {
            let entries = LibraryImportSourceEntry.makeEntries(from: flow.selectedMusicURLs)
            LibraryImportSourceSelectionSheet(
                entries: entries,
                initiallySelectedIDs: flow.playlistSourceEntries.isEmpty
                    ? Set(entries.map(\.id))
                    : Set(flow.playlistSourceEntries.map(\.id))
            ) { entries in
                flow.setPlaylistSourceEntries(entries)
                flow.acceptLocalFiles()
            }
        }
        .sheet(
            isPresented: $isPlaylistCreationPromptPresented,
            onDismiss: {
                guard shouldPresentPlaylistSourceSelectionAfterPromptDismiss else { return }
                shouldPresentPlaylistSourceSelectionAfterPromptDismiss = false
                isPlaylistSourceSelectionPresented = true
            }
        ) {
            LibraryPlaylistCreationPrompt(
                onCreate: {
                    shouldPresentPlaylistSourceSelectionAfterPromptDismiss = true
                    isPlaylistCreationPromptPresented = false
                },
                onSkip: {
                    flow.clearPlaylistSourceEntries()
                    flow.acceptLocalFiles()
                    isPlaylistCreationPromptPresented = false
                }
            )
        }
    }

    private func presentPlaylistSourceSelectionIfNeeded() {
        guard !flow.selectedMusicURLs.isEmpty else {
            flow.clearPlaylistSourceEntries()
            flow.acceptLocalFiles()
            return
        }
        isPlaylistCreationPromptPresented = true
    }

    private var setupDialog: some View {
        SettingsTaskDialog(
            title: title,
            subtitle: subtitle,
            systemImage: icon,
            iconColor: themeStore.accentColor,
            onClose: { dismissFlow() }
        ) {
            content.frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
        } footer: {
            Group {
                if canGoBack { SettingsTaskDialogButton("返回", kind: .secondary) { goBack() } }
                footerButtons
            }
        }
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 560)
        .dismissTextEditingOnOutsideClick()
        // The panel is allowed to close while a lifecycle operation is in
        // flight.  The operation is owned by AppSessionHost and will either
        // finish or be quiesced by the session coordinator.
        .interactiveDismissDisabled(false)
    }

    private var title: String {
        switch flow.presentation {
        case .reconnectRequired: return "找不到资料库"
        default:
            switch flow.step {
            case .source: return "音乐来源"
            case .music: return "本地文件"
            case .server: return MusicPlugins.shared.descriptor(flow.serverDraft?.pluginID ?? "")?.name ?? "连接服务器"
            case .location: return "新建资料库"
            }
        }
    }

    private var subtitle: String {
        switch flow.presentation {
        case .reconnectRequired: return "选择资料库的新位置"
        default:
            switch flow.step {
            case .source: return flow.hasSources ? "再添加一个音乐来源" : "选择音乐存放在本地还是云端"
            case .music: return "歌曲可稍后添加"
            case .server: return "填写服务器的地址与账号"
            case .location: return "确认资料库的名称、位置与音乐来源"
            }
        }
    }

    private var icon: String {
        switch flow.presentation {
        case .reconnectRequired: return "externaldrive.badge.exclamationmark"
        default: return "externaldrive.fill.badge.plus"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch flow.presentation {
        case .reconnectRequired:
            ContentUnavailableView("找不到资料库", systemImage: "externaldrive.badge.exclamationmark", description: Text("请使用“打开资料库”选择当前位置。"))
        case .setup:
            setupContent
        case .none:
            EmptyView()
        }
    }

    @ViewBuilder
    private var setupContent: some View {
        switch flow.step {
        case .source:
            MusicSourceTypePicker(place: $flow.place) { flow.choose($0) }
        case .music:
            VStack(alignment: .leading, spacing: 14) {
                AppDialogCapsuleSlider(segments: MusicLibraryMode.choices, selection: $flow.mode) { $0.dialogDisplayTitle }
                musicStepContent
            }
        case .server:
            if let draft = flow.serverDraft {
                VStack(alignment: .leading, spacing: 12) {
                    ServerDraftFields(draft: draft)
                        .disabled(flow.operation == .working)
                    operationStatus("正在连接")
                }
            }
        case .location:
            VStack(alignment: .leading, spacing: 12) {
                if let existing = flow.existingLibrary {
                    Label(
                        "所选位置已有资料库",
                        systemImage: "externaldrive.fill"
                    )
                    Text(existing.root.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("可以直接打开它；如需新建资料库，请选择上级文件夹。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 9) {
                        Image(systemName: "character.cursor.ibeam")
                            .foregroundStyle(themeStore.accentColor)
                            .frame(width: 18)
                        TextField("资料库名称", text: $flow.displayName)
                            .textFieldStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .appPopupContentBackground(cornerRadius: 10)
                    storageDirectorySection
                    sourceList
                    operationStatus("正在创建")
                }
            }
        }
    }

    @ViewBuilder
    private func operationStatus(_ working: String) -> some View {
        switch flow.operation {
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .working:
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text(working) }
        case .idle:
            EmptyView()
        }
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            if flow.servers.count + (flow.hasLocalFiles ? 1 : 0) > 2 {
                AppPopupScrollRegion { sourceRows }
                    .frame(maxHeight: 116)
            } else {
                sourceRows
            }
            Button {
                flow.step = .source
            } label: {
                Label("添加音乐源", systemImage: "plus")
            }
            .buttonStyle(AppPanelButtonStyle())
            .font(.system(size: 13, weight: .medium))
        }
        .disabled(flow.operation == .working)
    }

    private var sourceRows: some View {
        VStack(spacing: 6) {
            if flow.hasLocalFiles {
                sourceRow(symbol: MusicSourceType.localFiles.description.symbol, name: MusicSourceType.localFiles.name, detail: localFilesDetail) {
                    flow.removeLocalFiles()
                }
            }
            ForEach(flow.servers) { server in
                sourceRow(symbol: MusicPlugins.shared.descriptor(server.record.pluginID)?.source?.symbol ?? "server.rack",
                          name: server.record.displayName, detail: server.record.routes.first?.host() ?? "") {
                    flow.removeServer(server.id)
                }
            }
        }
    }

    private var localFilesDetail: String {
        let count = flow.selectedMusicURLs.count
        return count == 0 ? flow.mode.dialogDisplayTitle : "\(flow.mode.dialogDisplayTitle)，已选择 \(count) 项"
    }

    private func sourceRow(symbol: String, name: String, detail: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.callout)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onRemove) {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("移除")
            .accessibilityLabel("移除 \(name)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .appPopupContentBackground(cornerRadius: 10)
    }

    /// Step 2: incremental list of music sources. Re-opening the picker
    /// appends to the list; each row can be removed individually.
    private var musicStepContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    chooseMusic()
                } label: {
                    Label("添加文件或文件夹", systemImage: "plus")
                }
                .buttonStyle(AppPanelButtonStyle())
                .font(.system(size: 13, weight: .medium))
                Spacer()
                if !flow.selectedMusicURLs.isEmpty {
                    Text("已选择 \(flow.selectedMusicURLs.count) 项")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !flow.selectedMusicURLs.isEmpty {
                AppPopupScrollRegion {
                    VStack(spacing: 0) {
                        ForEach(Array(flow.selectedMusicURLs.enumerated()), id: \.element) { index, url in
                            HStack(spacing: 10) {
                                Image(systemName: url.hasDirectoryPath ? "folder.fill" : "music.note")
                                    .foregroundStyle(themeStore.accentColor)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent)
                                        .font(.callout)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(url.deletingLastPathComponent().path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    flow.removeMusicURL(url)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("移除")
                                .accessibilityLabel("移除 \(url.lastPathComponent)")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                Color.primary.opacity(0.045),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .padding(.bottom, index < flow.selectedMusicURLs.count - 1 ? 6 : 0)
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
        }
    }

    /// Step 3: required storage directory choice. The default directory is
    /// only the initial browsing location; it is not treated as selected.
    private var storageDirectorySection: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.fill")
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(flow.storageParentURL == nil ? "未选择" : "存储位置")
                    .font(.callout.weight(.medium))
                if let parent = flow.storageParentURL {
                    Text(parent.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(flow.storageParentURL == nil ? "选择位置" : "更改") {
                chooseStorageLocation()
            }
            .buttonStyle(AppPanelButtonStyle())
            .font(.system(size: 13, weight: .medium))
            .disabled(flow.operation == .working)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .appPopupContentBackground(cornerRadius: 10)
    }

    @ViewBuilder
    private var footerButtons: some View {
        switch flow.presentation {
        case .reconnectRequired:
            SettingsTaskDialogButton("关闭", kind: .secondary) { dismissFlow() }
        case .setup:
            switch flow.step {
            case .source:
                SettingsTaskDialogButton(
                    appSession.isAwaitingFirstRunLibrarySetup ? "使用默认设置" : "取消",
                    kind: .secondary
                ) { dismissFlow() }
            case .music:
                SettingsTaskDialogButton("稍后添加", kind: .secondary) {
                    flow.clearPlaylistSourceEntries()
                    flow.selectedMusicURLs = []
                    flow.acceptLocalFiles()
                }
                SettingsTaskDialogButton("下一步", kind: .primary) { presentPlaylistSourceSelectionIfNeeded() }
            case .server:
                SettingsTaskDialogButton(
                    "连接", kind: .primary, disabled: flow.operation == .working || flow.serverDraft?.isComplete != true
                ) { connectServer() }
            case .location:
                if let existing = flow.existingLibrary {
                    SettingsTaskDialogButton("重新选择位置", kind: .secondary) {
                        flow.returnFromExistingLibrary()
                    }
                    SettingsTaskDialogButton("打开", kind: .primary) { openExisting(existing) }
                } else {
                    SettingsTaskDialogButton(
                        "创建资料库",
                        kind: .primary,
                        disabled: flow.operation == .working
                            || !flow.hasSources
                            || !flow.isStorageLocationExplicitlyChosen
                            || flow.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) { createLibrary() }
                }
            }
        case .none:
            EmptyView()
        }
    }

    private var canGoBack: Bool {
        if case .setup = flow.presentation {
            guard flow.operation != .working else { return false }
            return flow.step != .source || flow.hasSources
        }
        return false
    }

    private func goBack() {
        flow.finishOperation()
        switch flow.step {
        case .music, .server, .location: flow.step = .source
        case .source: flow.step = .location
        }
    }

    private func dismissFlow() {
        flow.dismiss()
        onRequestClose()
    }

    private func chooseMusic() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = LibraryInitialImportSelection.contentTypes
        panel.resolvesAliases = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "添加"
        if let wizardPanel = LibrarySetupPanelPresenter.sheetAnchorPanel {
            // Attached as a sheet: closing the picker returns focus to the
            // wizard panel instead of the main window.
            panel.beginSheetModal(for: wizardPanel) { result in
                if result == .OK { flow.addMusicURLs(panel.urls) }
            }
        } else {
            panel.begin { result in
                if result == .OK { flow.addMusicURLs(panel.urls) }
                DispatchQueue.main.async { LibrarySetupPanelPresenter.bringToFront() }
            }
        }
    }

    private func chooseStorageLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择资料库的存储目录"
        panel.directoryURL = flow.effectiveStorageParentURL
        if let wizardPanel = LibrarySetupPanelPresenter.sheetAnchorPanel {
            panel.beginSheetModal(for: wizardPanel) { result in
                guard result == .OK, let parent = panel.url else { return }
                flow.storageParentURL = parent
            }
        } else {
            panel.begin { result in
                guard result == .OK, let parent = panel.url else { return }
                flow.storageParentURL = parent
                DispatchQueue.main.async { LibrarySetupPanelPresenter.bringToFront() }
            }
        }
    }

    private func connectServer() {
        guard let draft = flow.serverDraft else { return }
        let operation = flow.beginOperation()
        let password = draft.password
        Task {
            do {
                let server = try await StoreServerService.verify(draft.record(), password: password)
                guard flow.isCurrentOperation(operation) else { return }
                flow.accept(server)
            } catch {
                guard flow.isCurrentOperation(operation) else { return }
                flow.fail(ServerProblem(error).localizedDescription)
            }
        }
    }

    private func createLibrary() {
        guard let parent = flow.storageParentURL else {
            flow.fail("请先选择资料库存储位置。")
            return
        }
        let parentAccess = LibraryInitialImportSelection(urls: [parent])
        let operation = flow.beginOperation()
        let mode = flow.libraryMode
        let servers = flow.servers
        let displayName = flow.displayName
        let initialImportSelection = flow.initialImportSelection
        Task {
            defer { parentAccess.release() }
            do {
                let result = try await appSession.createLibrary(
                    mode: mode, in: parent, name: displayName, importing: initialImportSelection, servers: servers
                )
                guard flow.isCurrentOperation(operation) else { return }
                switch result {
                case .created:
                    flow.completeAndDismiss()
                    await onChange()
                case .existing(let info, let root):
                    flow.showExistingLibrary(.init(root: root, mode: MusicLibraryMode(rawValue: info.mode)))
                }
            } catch {
                guard flow.isCurrentOperation(operation) else { return }
                flow.fail(LibraryManagerError.message(for: error))
            }
        }
    }

    private func openExisting(_ library: LibrarySetupViewModel.ExistingLibrary) {
        let operation = flow.beginOperation()
        Task {
            do {
                let opened = try await appSession.libraries.openChosen(at: library.root)
                guard flow.isCurrentOperation(operation) else { return }
                guard opened else { return flow.finishOperation() }
                flow.completeAndDismiss()
                await onChange()
            } catch {
                guard flow.isCurrentOperation(operation) else { return }
                flow.fail(LibraryManagerError.message(for: error))
            }
        }
    }
}

/// Small custom confirmation used between the music and storage steps.  A
/// native alert here made the wizard switch visual languages; this keeps the
/// same glass header/footer and button treatment as the rest of the flow.
private struct LibraryPlaylistCreationPrompt: View {
    let onCreate: () -> Void
    let onSkip: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        AppPopupFrame(
            title: "创建播放列表？", subtitle: "从已选音乐中选择要同步的来源", systemImage: "music.note.list",
            onClose: { dismiss() }
        ) {
            Text("文件夹来源会持续同步；单独歌曲只加入这次创建的播放列表。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

        } footer: {
            AppPopupActionGroup {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
                Button("暂不新建") {
                    onSkip()
                    dismiss()
                }
                .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
                Button("创建播放列表") {
                    onCreate()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(
                    AppDialogGlassButtonStyle(kind: .primary, tint: themeStore.accentColor)
                )
            }
        }
        .frame(width: AppPopupStyle().width)
    }
}

/// Compact source selection shared by library creation and Settings source
/// import. It keeps all individual files as one selectable row and lets folder
/// rows opt into the persisted source-to-playlist binding.
struct LibraryImportSourceSelectionSheet: View {
    let entries: [LibraryImportSourceEntry]
    let onConfirm: ([LibraryImportSourceEntry]) -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var selectedEntryIDs: Set<String>

    init(
        entries: [LibraryImportSourceEntry],
        initiallySelectedIDs: Set<String> = [],
        onConfirm: @escaping ([LibraryImportSourceEntry]) -> Void
    ) {
        self.entries = entries
        self.onConfirm = onConfirm
        _selectedEntryIDs = State(initialValue: initiallySelectedIDs)
    }

    var body: some View {
        AppPopupFrame(
            title: "选择播放列表来源", subtitle: "选择要同步的来源", systemImage: "music.note.list",
            onClose: { dismiss() }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                AppPopupScrollRegion(height: 190) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(entries) { entry in
                            let isSelected = selectedEntryIDs.contains(entry.id)
                            Button {
                                if isSelected {
                                    selectedEntryIDs.remove(entry.id)
                                } else {
                                    selectedEntryIDs.insert(entry.id)
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? themeStore.accentColor : .secondary)
                                        .font(.system(size: 16, weight: .medium))
                                    Image(systemName: entry.kind == .directory ? "folder.fill" : "music.note.list")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.displayName)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(entry.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                isSelected
                                    ? themeStore.accentColor.opacity(0.10)
                                    : Color.primary.opacity(0.045),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                        }
                    }
                }
                .frame(maxHeight: 190)
                .padding(.leading, 4)

                Text("文件夹来源会随扫描更新。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        } footer: {
            AppPopupActionGroup {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
                Button("继续") {
                    let selected = entries.filter { selectedEntryIDs.contains($0.id) }
                    onConfirm(selected)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(
                    AppDialogGlassButtonStyle(kind: .primary, tint: themeStore.accentColor)
                )
            }
        }
        .frame(width: AppPopupStyle().width)
    }
}
