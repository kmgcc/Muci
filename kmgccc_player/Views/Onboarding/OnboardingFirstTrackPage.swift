//
//  OnboardingFirstTrackPage.swift
//  kmgccc_player
//
//  The first song: chosen from the library, or started in another player.
//

import AppKit
import MotionKit
import SwiftUI

struct OnboardingFirstTrackPage: View {
    let model: OnboardingModel

    var body: some View {
        OnboardingPage(subtitle: subtitle) {
            if model.usesLocalFirstTrack {
                localTracks
            } else {
                externalStatus
            }
        }
    }

    private var subtitle: String {
        if model.usesLocalFirstTrack {
            return "选择一首歌曲，在全屏中欣赏它的词与画面。"
        }
        return model.selectedSources.contains(.appleMusic)
            ? "请在“音乐”App 中播放一首歌曲，在全屏中欣赏它的词与画面。"
            : "请在播放器中播放一首歌曲，在全屏中欣赏它的词与画面。"
    }

    private var localTracks: some View {
        ZStack {
            if model.readyTracks.isEmpty {
                status("正在准备歌曲与歌词")
                    .transition(.opacity)
            } else {
                VStack(spacing: 6) {
                    ForEach(model.readyTracks, id: \.id) { track in
                        OnboardingTrackRow(
                            track: track,
                            artworkCache: model.artworkCache,
                            isChosen: model.chosenTrackID == track.id
                        ) {
                            model.play(track)
                        }
                        .transition(.opacity)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .motionAnimation(.layout, value: model.readyTracks.map(\.id))
    }

    @ViewBuilder private var externalStatus: some View {
        if model.isPlaying {
            VStack(spacing: 14) {
                Image(systemName: "waveform")
                    .font(.system(size: 48, weight: .medium))
                    .symbolEffect(.variableColor.iterative)
                    .foregroundStyle(ThemeStore.shared.accentColor)
                Text("正在播放")
                    .font(.system(size: 17, weight: .semibold))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            status("等待播放")
        }
    }

    private func status(_ text: String) -> some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct OnboardingTrackRow: View {
    let track: Track
    let artworkCache: TrackArtworkCache?
    let isChosen: Bool
    let action: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore
    @State private var artwork: NSImage?
    @State private var artworkProbe = TrackArtworkFileProbe()

    private static let artworkSide: CGFloat = 36

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Group {
                    if let artwork {
                        Image(nsImage: artwork)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ArtworkPlaceholderView.queueRow(artworkSize: Self.artworkSide)
                    }
                }
                .frame(width: Self.artworkSide, height: Self.artworkSide)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(track.artist)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 12)
                Image(systemName: isChosen ? "waveform" : "play.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(themeStore.accentColor)
            }
            .padding(.leading, 10)
            .padding(.trailing, 20)
            .frame(height: 50)
            .background(
                isChosen ? themeStore.accentColor.opacity(0.14) : Color.primary.opacity(0.045),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .motionAnimation(.microInteraction, value: isChosen)
        .task(id: track.id) { await followArtwork() }
    }

    /// Covers arrive while the list is already up, and tracks do not announce
    /// them.
    private func followArtwork() async {
        guard let artworkCache else { return }
        var shownKey: String?
        while !Task.isCancelled {
            let file = await artworkProbe.resolve(for: track)
            if let source = track.trackArtworkSource(fallbackData: nil, fileSnapshot: file),
               source.sourceKey != shownKey,
               let image = await artworkCache.thumbnail(for: source) {
                artwork = image
                shownKey = source.sourceKey
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
