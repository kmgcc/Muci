//
//  AlbumOrderingFailureViews.swift
//  myPlayer2
//
//  Bottom-right notice and consolidated failure list for online album ordering.
//  Both surfaces reuse the shared popup components (PopupKit / AppPopupFrame).
//

import AppKit
import MuciColor
import MuciInterface
import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI

@MainActor
final class AlbumOrderingFailureDialogPresenter: NSObject, NSWindowDelegate {
    private static var activePresenter: AlbumOrderingFailureDialogPresenter?
    private var panel: NSPanel?

    static func present(uiState: UIStateViewModel, appSession: AppSessionHost) {
        if let activePresenter, let panel = activePresenter.panel {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let presenter = AlbumOrderingFailureDialogPresenter()
        Self.activePresenter = presenter

        let size = NSSize(width: 560, height: 460)
        let (panel, surface) = AppDialogTokens.makeInsetPanel(contentSize: size)
        panel.delegate = presenter
        presenter.panel = panel

        let rootView = AlbumOrderingFailureDialogView(
            uiState: uiState,
            appSession: appSession,
            onClose: { [weak presenter] in presenter?.panel?.close() }
        )
        .environmentObject(ThemeStore.shared)
        .frame(width: size.width, height: size.height)
        .padding(AppDialogTokens.panelShadowInset)

        let hostingView = AppDialogTokens.makeHostingView(rootView: rootView)
        hostingView.frame = surface.bounds
        hostingView.autoresizingMask = [.width, .height]
        surface.addSubview(hostingView)

        AppDialogTokens.presentWithMotion(panel)
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        if Self.activePresenter === self {
            Self.activePresenter = nil
        }
    }
}

private struct AlbumOrderingFailureDialogView: View {
    @Bindable var uiState: UIStateViewModel
    let appSession: AppSessionHost
    let onClose: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore
    @State private var retryingAlbumIDs: Set<String> = []

    var body: some View {
        SettingsTaskDialog(
            title: "专辑曲序",
            subtitle: subtitle,
            systemImage: "list.number",
            iconColor: themeStore.accentColor,
            onClose: onClose
        ) {
            if uiState.albumOrderingFailures.isEmpty {
                ContentUnavailableView(
                    "暂无待处理记录",
                    systemImage: "checkmark.circle"
                )
            } else {
                AppPopupScrollRegion {
                    LazyVStack(spacing: AppPopupStyle().rowSpacing) {
                        ForEach(uiState.albumOrderingFailures) { failure in
                            failureRow(failure)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } actions: {
                    EmptyView()
                }
            }
        } footer: {
            SettingsTaskDialogButton("清除记录", kind: .secondary) {
                uiState.clearAlbumOrderingFailures()
            }
            SettingsTaskDialogButton(
                "全部重试",
                kind: .secondary,
                disabled: uiState.albumOrderingFailures.isEmpty || !retryingAlbumIDs.isEmpty
            ) {
                retryAll()
            }
            SettingsTaskDialogButton("完成", kind: .primary, action: onClose)
        }
    }

    private var subtitle: String {
        let count = uiState.albumOrderingFailures.count
        return count == 0 ? "已处理" : "\(count) 张专辑"
    }

    private func failureRow(_ failure: AlbumOrderingFailure) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(themeStore.accentColor)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(failure.albumTitle.isEmpty ? "未知专辑" : failure.albumTitle)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                    .lineLimit(1)
                if !failure.artist.isEmpty {
                    Text(failure.artist)
                        .font(.caption)
                        .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                        .lineLimit(1)
                }
                Text(failure.detail)
                    .font(.caption)
                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Button("打开") {
                    openAlbum(failure.albumID)
                }
                .buttonStyle(AppDialogGlassButtonStyle())

                Button(retryingAlbumIDs.contains(failure.albumID) ? "重试中" : "重试") {
                    Task { await retry(failure.albumID) }
                }
                .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
                .disabled(retryingAlbumIDs.contains(failure.albumID))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .appPopupContentBackground(cornerRadius: 10)
    }

    private func openAlbum(_ albumID: String) {
        appSession.storeSession?.browse?.push(.album(albumID))
        onClose()
    }

    private func retryAll() {
        let ids = uiState.albumOrderingFailures.map(\.albumID)
        Task {
            for id in ids where !retryingAlbumIDs.contains(id) {
                await retry(id)
            }
        }
    }

    private func retry(_ albumID: String) async {
        guard !retryingAlbumIDs.contains(albumID) else { return }
        retryingAlbumIDs.insert(albumID)
        defer { retryingAlbumIDs.remove(albumID) }
        guard let session = appSession.storeSession else { return }
        uiState.applyAlbumOrderingOutcome(await StoreAlbumOrdering(session: session).organize(albumID))
    }
}
