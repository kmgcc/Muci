import AppKit
import MuciInterface
import MuciModels
import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI

/// Finds a listed library that is gone from where it was.
struct LibraryReconnectView: View {
    @Bindable var flow: LibrarySetupViewModel
    let libraryID: UUID
    let mode: MusicLibraryMode
    let onChange: @MainActor () async -> Void
    let onRequestClose: () -> Void

    @EnvironmentObject private var appSession: AppSessionHost
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        SettingsTaskDialog(
            title: "重新连接资料库",
            subtitle: "选择原资料库的当前位置。",
            systemImage: "externaldrive.badge.questionmark",
            iconColor: themeStore.accentColor,
            onClose: { cancel() }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                emptyState
                if case .failed(let message) = flow.operation {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
        } footer: {
            Group {
                SettingsTaskDialogButton("取消", kind: .secondary) { cancel() }
                SettingsTaskDialogButton("选择资料库", kind: .primary, disabled: flow.operation == .working) { chooseLibraryRoot() }
            }
        }
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 560)
        .interactiveDismissDisabled(false)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(themeStore.accentColor)
            Text(mode == .managed ? "找不到资料库" : "资料库已断开")
                .font(.headline)
            Text("选择包含原资料库的文件夹。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .appPopupContentBackground(cornerRadius: 12)
    }

    private func chooseLibraryRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "连接"
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            let operation = flow.beginOperation()
            Task {
                do {
                    let opened = try await appSession.libraries.openChosen(at: url, reconnecting: libraryID)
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

    private func cancel() {
        flow.dismiss()
        onRequestClose()
    }
}
