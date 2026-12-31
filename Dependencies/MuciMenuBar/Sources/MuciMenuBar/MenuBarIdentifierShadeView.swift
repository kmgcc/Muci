//
//  MenuBarIdentifierShadeView.swift
//  myPlayer2
//
//  Gradient between the menu bar capsule and an identifier in color. It contrasts with
//  the menu bar's own text: dark behind white text, bright behind black text. It starts at
//  the capsule's leading edge and fades out toward the text.
//

import AppKit
import QuartzCore

public final class MenuBarIdentifierShadeView: NSView {

    /// The gradient has a fixed length, so it stays put while the capsule changes width.
    private static let length: CGFloat = 96

    /// The fade starts at the leading edge, inside the identifier. Added white spreads
    /// further to the eye than black does, so it is weaker and drops off sooner.
    private struct Tone {
        let gray: CGFloat
        let strength: CGFloat
        let falloff: CGFloat

        static let dark = Tone(gray: 0, strength: 0.48, falloff: 1.3)
        static let bright = Tone(gray: 1, strength: 0.36, falloff: 2)
    }

    private let gradient = CAGradientLayer()
    private var renderedDark: Bool?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.addSublayer(gradient)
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
        gradient.frame = CGRect(x: 0, y: 0, width: Self.length, height: newSize.height)
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTone()
    }

    private func updateTone() {
        // A dark appearance means the menu bar draws its text in white.
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard renderedDark != isDark else { return }
        renderedDark = isDark
        let tone: Tone = isDark ? .dark : .bright
        let steps = 12
        var colors: [CGColor] = []
        var locations: [NSNumber] = []
        for step in 0...steps {
            let t = CGFloat(step) / CGFloat(steps)
            // Smoothstep: the fade has no visible start or end line.
            let alpha = tone.strength * pow(1 - t * t * (3 - 2 * t), tone.falloff)
            colors.append(CGColor(gray: tone.gray, alpha: alpha))
            locations.append(NSNumber(value: Double(t)))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // On macOS 26 the status item blends within itself and the transition overlay with
        // the desktop behind it, so these filters would flash whenever the capsule moves
        // between the two. Plain blending looks the same in both.
        if #available(macOS 27.0, *) {
            layer?.compositingFilter = isDark ? "plusD" : "plusL"
        }
        gradient.colors = colors
        gradient.locations = locations
        CATransaction.commit()
    }
}
