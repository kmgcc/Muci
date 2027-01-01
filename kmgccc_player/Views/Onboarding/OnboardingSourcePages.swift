//
//  OnboardingSourcePages.swift
//  kmgccc_player
//
//  Where the music comes from, and what each source needs.
//

import MotionKit
import MuciInterface
import MuciModels
import MuciPlayer
import MuciTheme
import PluginKit
import PopupKit
import SwiftUI

// MARK: - Sources

struct OnboardingSourcesPage: View {
    let model: OnboardingModel

    @AppStorage("telemetry.anonymousUsageEnabled") private var telemetryEnabled = true

    var body: some View {
        OnboardingPage(subtitle: "请选择音乐来源，可多选，并可随时在设置中更改。") {
            VStack(spacing: 20) {
                HStack(spacing: 10) {
                    ForEach(OnboardingSource.allCases) { source in
                        OnboardingChoiceCard(
                            icon: source.icon, title: source.title, badge: source.badge, detail: source.detail,
                            isSelected: model.selectedSources.contains(source)
                        ) {
                            model.toggle(source)
                        }
                    }
                }
                SettingsSwitchRow(
                    title: "帮助改进 Muci",
                    isOn: Binding(
                        get: { telemetryEnabled },
                        set: {
                            telemetryEnabled = $0
                            TelemetryService.shared.setTelemetryEnabled($0)
                        }
                    ),
                    detail: "分享匿名使用统计，帮助我们为你带来更好的体验。可随时在设置中关闭。"
                )
            }
        }
    }
}

private extension OnboardingSource {
    var icon: OnboardingIcon {
        switch self {
        case .muci: .symbol(MusicServers.areOffered ? "music.note.house" : "internaldrive")
        case .appleMusic: .appleMusic
        case .otherPlayers: .symbol("play.rectangle.on.rectangle")
        }
    }

    var title: String {
        switch self {
        case .muci: MusicServers.areOffered ? "Muci" : "本地音乐"
        case .appleMusic: .appleMusicLogotype
        case .otherPlayers: "其他播放器"
        }
    }

    var badge: String? { self == .otherPlayers ? "Beta" : nil }

    var detail: String {
        switch self {
        case .muci: MusicServers.areOffered ? "播放本地与云端音乐，也能连接自己的音乐服务器。" : "将这台 Mac 上的音乐收入资料库。"
        case .appleMusic: "与“音乐”App 正在播放的歌曲同步。"
        case .otherPlayers: "部分播放器的功能与显示效果可能受限。"
        }
    }
}

/// Fills the height it is offered, its picture and text centered as one group.
private struct OnboardingChoiceCard: View {
    let icon: OnboardingIcon
    let title: String
    var badge: String?
    let detail: String
    let isSelected: Bool
    let action: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        Button(action: action) {
            VStack(spacing: 6) {
                OnboardingIconView(icon: icon, size: 38)
                    .foregroundStyle(themeStore.accentColor)
                    .frame(height: 48)
                    .padding(.bottom, 10)
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .accessibilityLabel(title.spokenLogotype)
                    if let badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize()
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 32, alignment: .top)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(isSelected ? themeStore.accentColor : Color.secondary.opacity(0.5))
                    .padding(12)
            }
            .background(isSelected ? themeStore.accentColor.opacity(0.14) : Color.primary.opacity(0.045), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .motionAnimation(.microInteraction, value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Library

struct OnboardingLibraryPage: View {
    let model: OnboardingModel

    var body: some View {
        OnboardingPage(subtitle: "请添加存放音乐的地方，可以添加多个，并可随时在设置中更改。") {
            VStack(alignment: .leading, spacing: 12) {
                if !model.importedMusicURLs.isEmpty || !model.addedServers.isEmpty {
                    ScrollView {
                        VStack(spacing: 6) {
                            if !model.importedMusicURLs.isEmpty {
                                AddedMusicSourceRow(
                                    symbol: MusicSourceType.localFiles.description.symbol, name: MusicSourceType.localFiles.name,
                                    detail: "已添加 \(model.importedMusicURLs.count) 项")
                            }
                            ForEach(Array(model.addedServers.enumerated()), id: \.offset) { _, server in
                                AddedMusicSourceRow(symbol: server.symbol, name: server.name, detail: server.kind)
                            }
                        }
                        .scrollbarContentInset()
                    }
                    .scrollIndicators(.automatic)
                    .scrollbarViewport(outset: ScrollbarGutter.width)
                    .fixedSize(horizontal: false, vertical: model.addedServers.count < 4)
                }
                Button { model.isChoosingSource = true } label: {
                    Label("添加音乐来源", systemImage: "plus")
                }
                .buttonStyle(AppPanelButtonStyle())
                .font(.system(size: 13, weight: .medium))
            }
        }
    }
}

// MARK: - Server

struct OnboardingServerPage: View {
    @Bindable var model: OnboardingModel

    @State private var showsMoreOptions = false

    var body: some View {
        OnboardingPage(subtitle: "填写服务器的地址与账号，其中的歌曲会列入资料库。") {
            VStack(alignment: .leading, spacing: 12) {
                if let draft = model.serverDraft {
                    ServerDraftFields(draft: draft, onEdit: { model.clearServerError() })
                }
                if showsMoreOptions, !model.importsIntoOpenLibrary {
                    OnboardingLibraryRow(model: model)
                        .transition(.opacity)
                }
                if let message = model.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                if !model.importsIntoOpenLibrary {
                    HStack {
                        Spacer(minLength: 0)
                        Button(showsMoreOptions ? "收起" : "更多选项") { showsMoreOptions.toggle() }
                            .buttonStyle(AppPanelButtonStyle())
                            .font(.system(size: 13, weight: .medium))
                    }
                }
            }
            .disabled(model.isWorking)
            .motionAnimation(.layout, value: showsMoreOptions)
        }
    }
}

// MARK: - Local music

struct OnboardingLocalMusicPage: View {
    @Bindable var model: OnboardingModel

    @EnvironmentObject private var themeStore: ThemeStore
    @State private var showsMoreOptions = false

    private static let listHeight: CGFloat = 74

    private var listedCount: Int { model.importedMusicURLs.count + model.musicURLs.count }
    private var hasMusic: Bool { listedCount > 0 }

    var body: some View {
        OnboardingPage(subtitle: subtitle) {
            VStack(alignment: .leading, spacing: 12) {
                if model.asksForMode {
                    HStack(spacing: 10) {
                        modeCard(.referenced)
                        modeCard(.managed)
                    }
                }
                if hasMusic {
                    musicList
                }
                if showsMoreOptions, !model.importsIntoOpenLibrary {
                    OnboardingLibraryRow(model: model)
                        .transition(.opacity)
                }
                if let message = model.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                actions
            }
            .disabled(model.isWorking)
            .motionAnimation(.layout, value: showsMoreOptions)
            .motionAnimation(.layout, value: listedCount)
        }
    }

    private var subtitle: String {
        if !model.importedMusicURLs.isEmpty {
            return "已添加的音乐会在后台收入资料库，你可以继续添加。"
        }
        if !model.asksForMode {
            return model.importMode == .managed
                ? "请选择想要收入 Muci 的歌曲或文件夹。"
                : "请选择存放音乐的文件夹。"
        }
        return "请选择音乐的存放方式，再选取你的音乐。"
    }

    private func modeCard(_ mode: MusicLibraryMode) -> some View {
        OnboardingChoiceCard(
            icon: .symbol(mode == .referenced ? "folder" : "square.on.square"),
            title: mode.dialogDisplayTitle,
            detail: mode == .referenced ? "歌曲留在原来的文件夹。" : "复制一份，由 Muci 统一收存。",
            isSelected: model.libraryMode == mode
        ) {
            model.libraryMode = mode
        }
    }

    private var musicList: some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach(model.importedMusicURLs, id: \.self) { url in
                    row(for: url, isImported: true)
                }
                ForEach(model.musicURLs, id: \.self) { url in
                    row(for: url, isImported: false)
                }
            }
            .scrollbarContentInset()
        }
        .scrollIndicators(.automatic)
        .scrollbarViewport(outset: ScrollbarGutter.width)
        .frame(height: !model.asksForMode
            ? nil : min(CGFloat(listedCount) * 40 - 6, Self.listHeight))
    }

    /// One quiet line: adding more, and what only a few people need.
    private var actions: some View {
        HStack(spacing: 10) {
            if hasMusic || model.hasLocalMusic {
                Button {
                    model.chooseMusic()
                } label: {
                    Label("继续添加", systemImage: "plus")
                }
                .buttonStyle(AppPanelButtonStyle())
            }
            Spacer(minLength: 0)
            if !model.importsIntoOpenLibrary {
                if showsMoreOptions {
                    Button("打开已有资料库…") { model.openExistingLibrary() }
                        .buttonStyle(AppPanelButtonStyle())
                        .transition(.opacity)
                }
                Button(showsMoreOptions ? "收起" : "更多选项") { showsMoreOptions.toggle() }
                    .buttonStyle(AppPanelButtonStyle())
            }
        }
        .font(.system(size: 13, weight: .medium))
    }

    private func row(for url: URL, isImported: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: url.hasDirectoryPath ? "folder.fill" : "music.note")
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 16)
            Text(url.lastPathComponent)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(url.deletingLastPathComponent().path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if isImported {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(themeStore.accentColor)
                    .help("已添加")
                    .accessibilityLabel("已添加")
            } else {
                Button {
                    model.removeMusicURL(url)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("移除")
                .accessibilityLabel("移除 \(url.lastPathComponent)")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .appPopupContentBackground(cornerRadius: 10)
    }
}

/// The name and the place of the library that will be made.
private struct OnboardingLibraryRow: View {
    @Bindable var model: OnboardingModel

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.fill")
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 18)
            TextField("资料库名称", text: $model.displayName)
                .textFieldStyle(.plain)
                .frame(width: 110)
            Text(model.storageParentURL.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button("更改位置…") { model.chooseStorageLocation() }
                .buttonStyle(AppPanelButtonStyle())
                .font(.system(size: 13, weight: .medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .appPopupContentBackground(cornerRadius: 10)
    }
}

// MARK: - Apple Music

struct OnboardingAppleMusicPage: View {
    let model: OnboardingModel

    var body: some View {
        let access = model.appleMusicAccess
        OnboardingPage(
            subtitle: "Muci 通过系统的“自动化”权限读取“音乐”App 正在播放的歌曲，并控制它的播放。"
        ) {
            OnboardingAccessStatus(
                icon: .symbol("lock.shield.fill"),
                title: access.isBusy
                    ? ExternalPlaybackAccessCopy.title(access.activity)
                    : ExternalPlaybackAccessCopy.title(access.state),
                detail: detail(access),
                isReady: access.state == .allowed
            )
        }
    }

    private func detail(_ access: AppleMusicAccessCoordinator) -> String {
        if access.activity == .requestingConsent { return ExternalPlaybackAccessCopy.waitingForConsent }
        let detail = ExternalPlaybackAccessCopy.detail(access.state)
        return access.settingsOpenFailed ? detail + "\n" + ExternalPlaybackAccessCopy.settingsOpenFailed : detail
    }
}

// MARK: - Other players

struct OnboardingOtherPlayersPage: View {
    let model: OnboardingModel

    var body: some View {
        let availability = model.otherPlayersAvailability
        OnboardingPage(
            subtitle: "Muci 读取系统的“正在播放”信息。部分播放器的功能与显示效果可能受限。"
        ) {
            OnboardingAccessStatus(
                icon: .symbol("play.rectangle.on.rectangle"),
                title: ExternalPlaybackAccessCopy.title(availability),
                detail: ExternalPlaybackAccessCopy.detail(availability),
                isReady: availability.canProceed
            )
        }
    }
}

private struct OnboardingAccessStatus: View {
    let icon: OnboardingIcon
    let title: String
    let detail: String
    let isReady: Bool

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                OnboardingIconView(icon: isReady ? .symbol("checkmark.circle.fill") : icon, size: 52)
                    .id(isReady)
                    .transition(.blurReplace)
            }
            .foregroundStyle(themeStore.accentColor)
            .frame(height: 64)
            Text(title)
                .font(.system(size: 17, weight: .semibold))
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .motionAnimation(.contentReplacement, value: title)
    }
}
