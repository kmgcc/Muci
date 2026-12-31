import AppKit
import MotionKit
import MuciColor
import MuciInterface
import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

/// Where a drop target paints its hover fill.
public enum LibraryTrackDropHighlight {
    /// Behind the content, for rows and cards.
    case underlay
    /// Over the content, for glass surfaces that would hide an underlay.
    case overlay
}

extension View {
    public func libraryTrackDrag(
        isEnabled: Bool = true,
        title: String,
        onSessionChanged: ((Bool) -> Void)? = nil,
        onSinkDropCompleted: (() -> Void)? = nil,
        previewContent: AnyView? = nil,
        previewHeight: CGFloat? = nil,
        cards: (([UUID]) -> [TrackRowModel])? = nil,
        payload: @escaping () -> LibraryTrackDragPayload
    ) -> some View {
        modifier(LibraryTrackDragModifier(
            isEnabled: isEnabled, title: title, onSessionChanged: onSessionChanged,
            onSinkDropCompleted: onSinkDropCompleted,
            previewContent: previewContent, previewHeight: previewHeight, cards: cards, payload: payload
        ))
    }

    public func libraryTrackDropTarget(
        _ target: LibraryTrackDropTarget,
        cornerRadius: CGFloat = 7,
        highlight: LibraryTrackDropHighlight = .underlay,
        sinkAnchor: LibraryTrackDropSinkAnchor? = nil
    ) -> some View {
        modifier(LibraryTrackDropModifier(
            target: target, cornerRadius: cornerRadius, highlight: highlight,
            sinkAnchor: sinkAnchor ?? LibraryTrackDropModifier.defaultSinkAnchor(for: target)
        ))
    }

    public func libraryTrackDropGroup(isExpanded: Binding<Bool>, notice: String) -> some View {
        modifier(LibraryTrackDropGroupModifier(isExpanded: isExpanded, notice: notice))
    }
}

/// Rows hand their cards to the window, which tracks the mouse itself. The
/// gesture here only claims the drag so the row's tap does not fire on release.
private struct LibraryTrackDragModifier: ViewModifier {
    let isEnabled: Bool
    let title: String
    let onSessionChanged: ((Bool) -> Void)?
    let onSinkDropCompleted: (() -> Void)?
    let previewContent: AnyView?
    let previewHeight: CGFloat?
    /// The dragged tracks' rows, in order; without them the cards show the
    /// title alone.
    let cards: (([UUID]) -> [TrackRowModel])?
    let payload: () -> LibraryTrackDragPayload
    @Environment(\.libraryTrackActions) private var trackActions
    @Environment(LibraryCacheServices.self) private var cacheServices
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled, trackActions.canDragTracks {
            content
                .background(LibraryTrackDragSourceAnchor(makeStart: makeStart))
                .highPriorityGesture(DragGesture(minimumDistance: 4))
        } else {
            content
        }
    }

    private func makeStart() -> LibraryTrackDragStart? {
        let payload = payload()
        let ids = payload.trackIDs
        guard let first = ids.first else { return nil }
        var rows = cards?(ids) ?? []
        if rows.isEmpty { rows = [TrackRowModel(titleOnly: title, id: first)] }
        let cardHeight = previewHeight ?? Constants.Layout.TrackRow.height
        // The row's own card describes a single-track drag exactly; a
        // selection is drawn from the dragged tracks in list order.
        let cards: [AnyView]
        if let previewContent, ids.count == 1 {
            cards = [themed(previewContent)]
        } else {
            cards = rows.prefix(LibraryTrackDragPileView.maxVisibleCards).map { themed(AnyView(rowCard($0))) }
        }
        let policy = configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
        return LibraryTrackDragStart(
            payload: payload,
            cards: cards,
            count: ids.count,
            cardHeight: cardHeight,
            accentColor: themeStore.accentColor,
            backgroundColor: themeStore.backgroundColor,
            colorScheme: colorScheme,
            motion: LibraryTrackDragMotion(
                control: policy.animation(for: motionTokens[.control]),
                settle: policy.animation(for: motionTokens[.gestureSettle]),
                settleDuration: policy.visualCompletionDelay(for: motionTokens[.gestureSettle])
            ),
            onSessionChanged: onSessionChanged,
            onSinkDropCompleted: { _ in onSinkDropCompleted?() }
        )
    }

    private func rowCard(_ model: TrackRowModel) -> some View {
        TrackRowView(
            model: model, isPlaying: false, isSelected: true,
            enableSecondaryInteractions: false, showsAudioQuality: settings.trackAudioQualityVisible, onTap: { _ in },
            rowPrimaryColor: themeStore.appForegroundPalette.primaryColor,
            rowSecondaryColor: themeStore.appForegroundPalette.secondaryColor,
            rowTertiaryColor: themeStore.appForegroundPalette.tertiaryColor,
            artworkTintMode: settings.artworkTintMode
        ) { EmptyView() }
    }

    /// The window overlay is its own hosting view and inherits nothing.
    private func themed(_ card: AnyView) -> AnyView {
        AnyView(card
            .environment(cacheServices)
            .environment(settings)
            .environmentObject(themeStore)
            .environment(\.libraryPresentedAccentColor, themeStore.accentColor)
            .tint(themeStore.accentColor)
            .accentColor(themeStore.accentColor)
            .environment(\.colorScheme, colorScheme)
            .environment(\.motionTokens, motionTokens)
            .environment(\.motionPolicy, configuredMotionPolicy))
    }
}

extension TrackRowModel {
    /// A drag card for a track the caller holds.
    public init(dragCard track: Track) {
        let seconds = track.duration.isFinite ? Int(max(0, track.duration)) : 0
        self.init(
            id: track.id, title: track.title, artist: track.artist,
            lyricSnippetLine: nil, lyricSnippetStartTime: nil, lyricHighlightRanges: [],
            durationText: String(format: "%d:%02d", seconds / 60, seconds % 60),
            artworkData: nil, artworkFileURL: nil,
            artworkIdentity: track.artworkHash ?? "none:\(track.id.uuidString)", artworkHash: track.artworkHash, isMissing: track.availability == .missing,
            audioQuality: track.audioProperties.flatMap(AudioQuality.init)
        )
    }

    /// A card that knows only the title.
    init(titleOnly title: String, id: UUID) {
        self.init(
            id: id, title: title, artist: "", lyricSnippetLine: nil, lyricSnippetStartTime: nil,
            lyricHighlightRanges: [], durationText: "", artworkData: nil, artworkFileURL: nil,
            artworkIdentity: "none:\(id.uuidString)", isMissing: false
        )
    }
}

private struct LibraryTrackDropGroupModifier: ViewModifier {
    @Binding var isExpanded: Bool
    let notice: String
    @Environment(UIStateViewModel.self) private var uiState
    @State private var isTargeted = false
    @State private var expansionTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .background(LibraryTrackDropAnchor(target: nil, setTargeted: { isTargeted = $0 }) { _ in
                uiState.showSidebarNotice(notice, style: .warning)
                return false
            })
            .onChange(of: isTargeted) { _, targeted in
                expansionTask?.cancel()
                expansionTask = nil
                guard targeted, !isExpanded else { return }
                expansionTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    isExpanded = true
                }
            }
            .onDisappear {
                expansionTask?.cancel()
                expansionTask = nil
            }
    }
}

private struct LibraryTrackDropModifier: ViewModifier {
    let target: LibraryTrackDropTarget
    let cornerRadius: CGFloat
    let highlight: LibraryTrackDropHighlight
    let sinkAnchor: LibraryTrackDropSinkAnchor
    @Environment(\.libraryTrackActions) private var trackActions
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var isTargeted = false

    /// Sidebar playlist rows lead with their artwork; cards take the centre.
    static func defaultSinkAnchor(for target: LibraryTrackDropTarget) -> LibraryTrackDropSinkAnchor {
        if case .playlist = target { return .leading(inset: 21) }
        return .center
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if let drop = trackActions.drop {
            dropTarget(content, drop: drop)
        } else {
            content
        }
    }

    private func dropTarget(
        _ content: Content,
        drop: @escaping (LibraryTrackDragPayload, LibraryTrackDropTarget) async -> Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .background {
                if highlight == .underlay {
                    shape
                        .fill(themeStore.accentColor.opacity(isTargeted ? underlayOpacity : 0))
                        .allowsHitTesting(false)
                        .motionAnimation(.control, value: isTargeted)
                }
            }
            .overlay {
                if highlight == .overlay {
                    shape
                        .fill(themeStore.accentColor.opacity(isTargeted ? overlayOpacity : 0))
                        .allowsHitTesting(false)
                        .motionAnimation(.control, value: isTargeted)
                }
            }
            .background(LibraryTrackDropAnchor(
                target: target,
                sinkAnchor: sinkAnchor,
                cornerRadius: cornerRadius,
                setTargeted: { isTargeted = $0 }
            ) { payload in
                await drop(payload, target)
            })
    }

    private var underlayOpacity: Double { colorScheme == .dark ? 0.34 : 0.26 }
    private var overlayOpacity: Double { colorScheme == .dark ? 0.24 : 0.18 }
}
