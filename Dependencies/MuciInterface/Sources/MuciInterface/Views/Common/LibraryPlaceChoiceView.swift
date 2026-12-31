//
//  LibraryPlaceChoiceView.swift
//  kmgccc_player
//
//  The artists or albums a song leads to, one capsule each. A click opens
//  the page; Esc or a click outside closes the popup.
//

import AppKit
import PopupKit
import SwiftUI

public struct LibraryPlaceChoice: Identifiable {
    public let id = UUID()
    /// Read by VoiceOver; the popup itself shows only the places.
    let title: String
    let labels: [String]
    let open: (Int) -> Void

    public init(title: String, labels: [String], open: @escaping (Int) -> Void) {
        self.title = title
        self.labels = labels
        self.open = open
    }
}

public struct LibraryPlaceChoiceView: View {
    public let choice: LibraryPlaceChoice

    @Environment(\.dismiss) private var dismiss

    public init(choice: LibraryPlaceChoice) {
        self.choice = choice
    }

    private static let unscrolledPlaces = 10
    private static let style: PopupStyle = {
        var style = PopupStyle()
        style.width = 280
        style.padding = 14
        return style
    }()

    public var body: some View {
        PopupSurface {
            Group {
                if choice.labels.count > Self.unscrolledPlaces {
                    ScrollView { places.scrollbarContentInset() }
                        .scrollbarViewport(outset: ScrollbarGutter.width)
                        .frame(height: CGFloat(Self.unscrolledPlaces) * (Self.style.buttonHeight + Self.style.buttonSpacing))
                } else {
                    places
                }
            }
            .padding(Self.style.padding)
        }
        .frame(width: Self.style.width)
        .appPopupAppearance(style: Self.style)
        .presentationBackground(.clear)
        .presentationCornerRadius(Self.style.cornerRadius)
        .background(PopupDismissMonitor { dismiss() })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(choice.title)
        .accessibilityAction(.escape) { dismiss() }
    }

    private var places: some View {
        VStack(spacing: Self.style.buttonSpacing) {
            ForEach(Array(choice.labels.enumerated()), id: \.offset) { index, label in
                Button {
                    dismiss()
                    choice.open(index)
                } label: {
                    Text(label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
            }
        }
    }
}

/// A sheet has no outside click of its own: closes it on one in the window
/// behind it, and on Esc.
private struct PopupDismissMonitor: NSViewRepresentable {
    let onDismiss: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) { view.onDismiss = onDismiss }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var onDismiss: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.window else { return event }
                let dismisses = event.type == .keyDown
                    ? event.keyCode == 53 && event.window === window
                    : event.window != nil && event.window === window.sheetParent
                guard dismisses else { return event }
                self.onDismiss()
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
