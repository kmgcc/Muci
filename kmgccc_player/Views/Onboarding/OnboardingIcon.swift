//
//  OnboardingIcon.swift
//  kmgccc_player
//
//  A system symbol, or the Apple Music note.
//

import SwiftUI

enum OnboardingIcon {
    case symbol(String)
    case appleMusic
}

/// Takes the foreground style.
struct OnboardingIconView: View {
    let icon: OnboardingIcon
    /// Point size of a symbol; the note matches it.
    let size: CGFloat

    var body: some View {
        switch icon {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: size, weight: .medium))
        case .appleMusic:
            OnboardingAppleMusicNote()
                .frame(width: size, height: size)
        }
    }
}

extension String {
    /// The Apple Music name as its logotype: the Apple symbol and “Music”.
    static let appleMusicLogotype = "\u{F8FF}Music"

    /// The same text as it is spoken.
    var spokenLogotype: String {
        replacingOccurrences(of: Self.appleMusicLogotype, with: "Apple Music")
    }
}

/// Two eighth notes under a slanted beam.
private nonisolated struct OnboardingAppleMusicNote: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        // The beam and both stems, in a unit square.
        path.move(to: CGPoint(x: 0.30, y: 0.20))
        path.addQuadCurve(to: CGPoint(x: 0.36, y: 0.13), control: CGPoint(x: 0.30, y: 0.14))
        path.addLine(to: CGPoint(x: 0.87, y: 0.02))
        path.addQuadCurve(to: CGPoint(x: 0.94, y: 0.08), control: CGPoint(x: 0.94, y: 0.01))
        path.addLine(to: CGPoint(x: 0.94, y: 0.75))
        path.addLine(to: CGPoint(x: 0.85, y: 0.75))
        path.addLine(to: CGPoint(x: 0.85, y: 0.27))
        path.addLine(to: CGPoint(x: 0.39, y: 0.37))
        path.addLine(to: CGPoint(x: 0.39, y: 0.85))
        path.addLine(to: CGPoint(x: 0.30, y: 0.85))
        path.closeSubpath()

        for center in [CGPoint(x: 0.235, y: 0.85), CGPoint(x: 0.785, y: 0.75)] {
            path.addPath(
                Path(ellipseIn: CGRect(x: -0.165, y: -0.125, width: 0.33, height: 0.25)),
                transform: CGAffineTransform(translationX: center.x, y: center.y).rotated(by: -0.32)
            )
        }
        return path.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: rect.width, y: rect.height)
        )
    }
}
