//
//  OnboardingView.swift
//  kmgccc_player
//
//  The onboarding card: the features first, then one page at a time beside a
//  panel with title and figures.
//

import AppKit
import MotionKit
import MuciInterface
import MuciModels
import MuciPlayer
import PopupKit
import SwiftUI

struct OnboardingView: View {
    @Bindable var model: OnboardingModel

    @State private var covers = OnboardingCover.placeholders

    /// The features are a picture over text; the pages after them have a panel
    /// beside them.
    private static let featuresWidth: CGFloat = 600
    static let width: CGFloat = 740
    static let height: CGFloat = 480
    /// The panel and the preview keep this distance from the card's edges, and
    /// their corners share its corners' centers.
    static let inset: CGFloat = 12
    static let cornerRadius: CGFloat = 32
    static var innerCornerRadius: CGFloat { cornerRadius - inset }

    static let panelWidth: CGFloat = 238

    private static var style: PopupStyle {
        var style = PopupStyle()
        style.cornerRadius = Double(cornerRadius)
        return style
    }

    var body: some View {
        let scene = OnboardingScene(step: model.step)
        PopupSurface {
            HStack(spacing: 0) {
                if let scene {
                    OnboardingSidePanel(scene: scene, covers: covers, cornerRadius: Self.innerCornerRadius)
                        .frame(width: Self.panelWidth)
                        .padding([.leading, .vertical], Self.inset)
                        .transition(.opacity)
                }
                VStack(spacing: 0) {
                    ZStack {
                        page
                            .id(model.step)
                            .transition(.opacity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .motionAnimation(.contentReplacement, value: model.step)

                    footer
                }
            }
            .frame(width: scene == nil ? Self.featuresWidth : Self.width, height: Self.height)
        }
        .motionAnimation(.navigation, value: scene == nil)
        .appPopupAppearance(style: Self.style)
        .sheet(isPresented: Bindable(model).isChoosingSource) { MusicSourcePicker { model.choose($0) } }
        .task { covers = await OnboardingCover.load() }
        .dismissTextEditingOnOutsideClick()
        .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermissionsOnActivation()
        }
    }

    @ViewBuilder private var page: some View {
        switch model.step {
        case .features: OnboardingFeaturesPage(model: model, covers: covers)
        case .sources: OnboardingSourcesPage(model: model)
        case .library: OnboardingLibraryPage(model: model)
        case .localMusic: OnboardingLocalMusicPage(model: model)
        case .server: OnboardingServerPage(model: model)
        case .appleMusic: OnboardingAppleMusicPage(model: model)
        case .otherPlayers: OnboardingOtherPlayersPage(model: model)
        case .firstTrack: OnboardingFirstTrackPage(model: model)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        let style = PopupStyle()
        return HStack(spacing: style.buttonSpacing) {
            Button("跳过") { model.skip() }
                .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
                .disabled(model.isWorking)

            Spacer()

            if model.isWorking || isCheckingPermission {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
            }
            if model.step != .features {
                Button("上一步") { model.goBack() }
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
                    .disabled(!model.canGoBack)
            }
            if model.step == .firstTrack {
                firstTrackActions
            } else {
                Button(primaryTitle) { model.performPrimaryAction() }
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                    .disabled(isPrimaryDisabled)
            }
        }
        .padding(EdgeInsets(
            top: style.buttonMarginTop,
            leading: style.buttonMarginLeading,
            bottom: style.buttonMarginBottom,
            trailing: style.buttonMarginTrailing
        ))
        .motionAnimation(.control, value: model.showsEnterButton)
        .motionAnimation(.control, value: model.isPlaying)
    }

    @ViewBuilder private var firstTrackActions: some View {
        if model.showsEnterButton {
            Button("进入 Muci") { model.finish(entersFullscreen: false) }
                .buttonStyle(AppDialogGlassButtonStyle(kind: model.isPlaying ? .secondary : .primary))
                .transition(.opacity)
        }
        if model.isPlaying {
            Button("进入全屏播放") { model.finish(entersFullscreen: true) }
                .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                .transition(.opacity)
        }
    }

    private var isCheckingPermission: Bool {
        switch model.step {
        case .appleMusic: model.appleMusicAccess.isBusy
        case .otherPlayers: model.otherPlayersAvailability == .checking
        default: false
        }
    }

    private var isPrimaryDisabled: Bool {
        if model.isWorking || isCheckingPermission { return true }
        if model.step == .appleMusic, model.appleMusicAccess.state != .allowed {
            return model.appleMusicAccess.state.nextAction == nil
        }
        switch model.step {
        case .sources: return model.selectedSources.isEmpty
        case .server: return model.serverDraft?.isComplete != true
        default: return false
        }
    }

    private var primaryTitle: String {
        switch model.step {
        case .features: "下一步"
        case .sources: "继续"
        case .library: model.hasLibrarySources ? "继续" : "添加音乐来源…"
        case .server: "连接"
        case .localMusic:
            if !model.musicURLs.isEmpty || model.hasLocalMusic {
                "继续"
            } else {
                model.importMode == .managed ? "选择音乐…" : "选择音乐文件夹…"
            }
        case .appleMusic:
            if model.appleMusicAccess.state == .allowed {
                "继续"
            } else {
                model.appleMusicAccess.state.nextAction.map { ExternalPlaybackAccessCopy.actionTitle($0) }
                    ?? ExternalPlaybackAccessCopy.actionTitle(.connect)
            }
        case .otherPlayers:
            model.otherPlayersAvailability.canProceed ? "继续" : ExternalPlaybackAccessCopy.recheck
        case .firstTrack: ""
        }
    }
}

/// Subtitle and content shared by every page after the features.
struct OnboardingPage<Content: View>: View {
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(subtitle)
                .font(.system(size: PopupStyle().bodySize))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onboardingPageInsets()
    }
}

extension View {
    /// The space around a page beside the panel, filling the rest of the card.
    func onboardingPageInsets() -> some View {
        padding(.horizontal, 28)
            .padding(.top, 34)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
