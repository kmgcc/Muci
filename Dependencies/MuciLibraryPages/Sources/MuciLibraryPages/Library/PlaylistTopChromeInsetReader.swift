//
//  PlaylistTopChromeInsetReader.swift
//  myPlayer2
//
//  Reports how far a page's top edge sits below the window's content top,
//  so list pages can pad their scroll content under the toolbar chrome.
//

import AppKit
import SwiftUI

final class PlaylistTopChromeInsetReaderView: NSView {
    var onTopInsetChange: ((CGFloat) -> Void)?
    private var lastTopInset: CGFloat = -1

    override func layout() {
        super.layout()
        updateTopInsetIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTopInsetIfNeeded()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateTopInsetIfNeeded()
    }

    private func updateTopInsetIfNeeded() {
        guard bounds.width > 0, bounds.height > 0, let contentView = window?.contentView else { return }

        let frameInContent = convert(bounds, to: contentView)
        let topInset = max(0, contentView.bounds.maxY - frameInContent.maxY)
        guard abs(topInset - lastTopInset) >= 0.5 else { return }

        lastTopInset = topInset
        onTopInsetChange?(topInset)
    }
}

struct PlaylistTopChromeInsetReader: NSViewRepresentable {
    @Binding var topInset: CGFloat

    func makeNSView(context: Context) -> PlaylistTopChromeInsetReaderView {
        let view = PlaylistTopChromeInsetReaderView()
        view.onTopInsetChange = { topInset = $0 }
        return view
    }

    func updateNSView(_ nsView: PlaylistTopChromeInsetReaderView, context: Context) {
        nsView.onTopInsetChange = { topInset = $0 }
        nsView.needsLayout = true
    }
}
