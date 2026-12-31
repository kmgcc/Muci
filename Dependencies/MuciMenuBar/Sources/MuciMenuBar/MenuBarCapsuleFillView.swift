//
//  MenuBarCapsuleFillView.swift
//  myPlayer2
//
//  Translucent menu bar capsule for macOS 26. There, a status item has no live backdrop:
//  glass and every visual effect material turn into an opaque, nearly black shape. A
//  plain fill still lets the menu bar show through.
//

import AppKit
import QuartzCore

public final class MenuBarCapsuleFillView: NSView {

    private var renderedDark: Bool?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
        updateTone()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = newSize.height * 0.5
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTone()
    }

    private func updateTone() {
        // A dark appearance means the menu bar draws its text in white, so the fill stays
        // faint. Behind black text a stronger white also helps legibility.
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard renderedDark != isDark else { return }
        renderedDark = isDark
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = CGColor(gray: 1, alpha: isDark ? 0.2 : 0.4)
        CATransaction.commit()
    }
}
