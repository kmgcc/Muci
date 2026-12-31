//
//  StoreLibraryDiagnostics.swift
//  kmgccc_player
//
//  What the settings page says about the open library: its size and
//  formats, songs that look like duplicates, and songs whose file cannot
//  be played now.
//

import MotionKit
import MuciInterface
import MuciLibraryPages
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI

// MARK: - Overview

struct StoreLibraryOverviewSection: View {
    let session: StoreLibrarySession

    @EnvironmentObject private var themeStore: ThemeStore
    @State private var summary = LiveQueryModel<LibrarySummary>()
    @State private var sources = LiveQueryModel<[SourceRow]>()

    var body: some View {
        SettingsSection("资料库概览") { content(summary.value ?? LibrarySummary()) }
            .task(id: session.generation) {
                summary.start(session: session, dependency: ChangeDependency(membership: .all, rows: true), debounce: .milliseconds(500)) {
                    try $0.librarySummary()
                }
                sources.start(session: session, dependency: ChangeDependency(collections: [.sources])) { try $0.sources() }
            }
            .onDisappear {
                summary.stop()
                sources.stop()
            }
    }

    /// Single files count as one source together.
    private var sourceCount: Int {
        let sources = sources.value ?? []
        return sources.count { $0.kind == .directory } + (sources.contains { $0.kind != .directory } ? 1 : 0)
    }

    private func content(_ summary: LibrarySummary) -> some View {
        let capabilities = session.capabilities
        let root = session.context.rootURL
        var metrics: [(title: String, value: String, color: Color)] = [
            ("歌曲", "\(summary.tracks)", themeStore.accentColor),
            ("可播放", "\(summary.playable)", .green),
            ("总时长", Self.durationText(Double(summary.durationMs) / 1000), .secondary),
        ]
        if capabilities.followsFolders { metrics.append(("来源", "\(sourceCount)", .secondary)) }
        if summary.tracks > summary.playable { metrics.append(("异常", "\(summary.tracks - summary.playable)", .orange)) }

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 11) {
                Image(systemName: capabilities.followsFolders ? "folder.fill" : "externaldrive.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(themeStore.accentColor)
                    .frame(width: 34, height: 34)
                    .background(themeStore.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(root.lastPathComponent)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(root.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(session.mode.shortTitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.055), in: Capsule(style: .continuous))
            }

            Divider()

            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(metrics.enumerated()), id: \.offset) { index, metric in
                    if index > 0 { Spacer(minLength: 12) }
                    metricView(metric.title, value: metric.value, color: metric.color)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !summary.formats.isEmpty { formatBreakdown(summary) }
        }
        .padding(14)
    }

    private func metricView(_ title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func formatBreakdown(_ summary: LibrarySummary) -> some View {
        let entries = Array(summary.formats.prefix(6))
        let total = max(summary.tracks, 1)
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                HStack(spacing: 1) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { index, item in
                        Rectangle()
                            .fill(formatColor(index))
                            .frame(width: max(3, proxy.size.width * CGFloat(item.count) / CGFloat(total)))
                    }
                    Spacer(minLength: 0)
                }
                .clipShape(Capsule(style: .continuous))
            }
            .frame(height: 10)

            HStack(spacing: 6) {
                ForEach(Array(entries.enumerated()), id: \.offset) { index, item in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(formatColor(index))
                            .frame(width: 6, height: 6)
                        Text("\(item.name) \(item.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 7)
                    .padding(.vertical, 3)
                    .background(formatColor(index).opacity(0.12), in: Capsule(style: .continuous))
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func formatColor(_ index: Int) -> Color {
        [themeStore.accentColor, .blue, .purple, .orange, .green, .pink][index % 6]
    }

    private static func durationText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        let minutes = Int(seconds / 60)
        return minutes < 60 ? "\(minutes)分钟" : "\(minutes / 60)小时 \(minutes % 60)分"
    }
}

// MARK: - Problems

/// Duplicates and unplayable songs; each section shows only when there is
/// something to say.
struct StoreLibraryProblemSections: View {
    let session: StoreLibrarySession

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy
    @Environment(\.libraryTrackActions) private var actions

    @State private var duplicates = LiveQueryModel<[DuplicateGroup]>()
    @State private var unavailable = LiveQueryModel<[UnavailableTrack]>()
    @State private var isReviewPresented = false
    @State private var isExpanded = false
    @State private var deletionRequest: TrackDeletionConfirmationRequest?
    @State private var deletingIDs: Set<UUID> = []

    private static let collapsedCount = 6
    private static let shownStates: Set<String> = ["missing", "volumeUnavailable", "permissionDenied"]

    private var tracks: [UnavailableTrack] { unavailable.value ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let count = duplicates.value?.count, count > 0 {
                duplicatesSection(count)
                    .settingsSearchAnchor("library.duplicates")
            }
            if session.capabilities.followsFolders || !tracks.isEmpty {
                unavailableSection
                    .settingsSearchAnchor("library.missing")
            }
        }
        .task(id: session.generation) {
            let dependency = ChangeDependency(membership: .all, rows: true)
            duplicates.start(session: session, dependency: dependency, debounce: .milliseconds(500)) { try $0.duplicateGroups() }
            let states = Array(Self.shownStates)
            unavailable.start(session: session, dependency: dependency, debounce: .milliseconds(500)) {
                try $0.unavailableTracks(states: states)
            }
        }
        .onDisappear {
            duplicates.stop()
            unavailable.stop()
        }
        .sheet(isPresented: $isReviewPresented) {
            LibraryDuplicateReviewView(groups: duplicates.value ?? []) { await delete($0) }
                .storeLibraryEnvironment(session)
        }
        .trackDeletionConfirmation(item: $deletionRequest) { ids in
            Task { await delete(ids) }
        }
    }

    private func delete(_ ids: [UUID]) async {
        deletingIDs.formUnion(ids)
        await actions.delete?(ids)
        deletingIDs.subtract(ids)
    }

    private func duplicatesSection(_ count: Int) -> some View {
        SettingsSection("重复歌曲") {
            Button {
                isReviewPresented = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.on.doc.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Text("\(count) 组重复候选")
                        .font(.callout)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var unavailableSection: some View {
        SettingsSection("失效歌曲", headerTrailing: {
            if !tracks.isEmpty {
                Button("一键删除") {
                    deletionRequest = TrackDeletionConfirmationRequest(
                        trackIDs: tracks.compactMap { UUID(uuidString: $0.id) }, title: tracks[0].title)
                }
                .audioDSPCapsuleButtonStyle()
                .controlSize(.small)
                .disabled(!deletingIDs.isEmpty)
            }
        }) {
            if tracks.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(.secondary)
                    Text("没有失效歌曲")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("\(tracks.count) 首歌曲暂时不可用")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 2)
                    LazyVStack(spacing: 8) {
                        ForEach(isExpanded ? tracks : Array(tracks.prefix(Self.collapsedCount))) { row($0) }
                    }
                    if tracks.count > Self.collapsedCount { expandButton }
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
                Text(isExpanded ? "收起" : "显示全部 \(tracks.count) 首")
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

    private func row(_ track: UnavailableTrack) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .accessibilityLabel("失效")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(track.title.isEmpty ? "未命名歌曲" : track.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(Self.reason(track.state))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text(track.artist.isEmpty ? "未知艺术家" : track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let id = UUID(uuidString: track.id) {
                Button {
                    deletionRequest = TrackDeletionConfirmationRequest(trackIDs: [id], title: track.title)
                } label: {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.red)
                        .frame(width: 32, height: 32)
                        .background(Color.red.opacity(0.11), in: Circle())
                }
                .buttonStyle(.plain)
                .help("从资料库删除")
                .accessibilityLabel("从资料库删除")
                .disabled(deletingIDs.contains(id))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private static func reason(_ state: String) -> String {
        switch state {
        case "missing": "文件丢失"
        case "volumeUnavailable": "来源离线"
        case "permissionDenied": "无权限"
        default: "不可用"
        }
    }
}
