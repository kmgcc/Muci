//
//  PageTransitions.swift
//  myPlayer2
//
//  MotionKit-driven page switching and skeleton reveal wipe transitions.
//

import AppKit
import MotionKit
import SwiftUI

extension MotionTokens {
    /// A compact, non-bouncy phase of the shared navigation motion.
    /// `phaseSpec` keeps custom Motion Kit speed scaling intact.
    var pageSwitch: MotionSpec {
        phaseSpec(
            for: .navigation,
            duration: 0.36,
            bounce: 0,
            blendDuration: 0.04
        )
    }
}

/// A fixed-size presentation surface shared by Home and center-pane routes.
/// The native compositor owns motion; descendant layout and interaction
/// animations stay independent of navigation.
public struct PagePresentation<Content: View, Placeholder: View>: View {
    let revision: String
    let colorScheme: ColorScheme
    let accentColor: Color
    var isPresented = true
    @ViewBuilder let content: () -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    @Environment(\.self) private var environment
    @Environment(\.motionTokens) private var tokens
    @Environment(\.motionPolicy) private var policy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        revision: String,
        colorScheme: ColorScheme,
        accentColor: Color,
        isPresented: Bool = true,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.revision = revision
        self.colorScheme = colorScheme
        self.accentColor = accentColor
        self.isPresented = isPresented
        self.content = content
        self.placeholder = placeholder
    }

    public var body: some View {
        GeometryReader { geometry in
            let resolvedPolicy = policy.resolving(accessibilityReduceMotion: reduceMotion)
            NativePagePresentation(
                revision: revision,
                colorScheme: colorScheme,
                isPresented: isPresented,
                spec: resolvedPolicy.resolve(tokens.pageSwitch),
                usesSpatialMotion: resolvedPolicy == .full,
                content: hostedPage(content()),
                placeholder: hostedPage(placeholder())
            )
        }
    }

    private func hostedPage(_ page: some View) -> AnyView {
        // Both roots are separate SwiftUI trees. Apply the current appearance
        // inside the environment snapshot, including the tint of native menus.
        AnyView(page
            .environment(\.colorScheme, colorScheme)
            .environment(\.libraryPresentedAccentColor, accentColor)
            .tint(accentColor)
            .accentColor(accentColor)
            .environment(\.self, environment)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea(.container, edges: .all))
    }
}

// MARK: - Left to Right Wipe Transition

/// Animatable mask modifier that reveals incoming content from left to right,
/// or sweeps away outgoing placeholder content from left to right, with a soft gradient edge.
public struct LeftToRightWipeModifier: AnimatableModifier {
    public var progress: CGFloat
    public var isIncoming: Bool
    public var softEdgeWidth: CGFloat

    public init(progress: CGFloat, isIncoming: Bool, softEdgeWidth: CGFloat = 0.25) {
        self.progress = progress
        self.isIncoming = isIncoming
        self.softEdgeWidth = softEdgeWidth
    }

    public var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    public func body(content: Content) -> some View {
        let p = max(0, min(1, progress))
        let span = 1.0 + softEdgeWidth
        let edgeStart = p * span - softEdgeWidth
        let edgeEnd = p * span

        let p1 = max(0, min(1, edgeStart))
        let p2 = max(0, min(1, edgeEnd))

        if isIncoming {
            // Incoming: sweeps revealed (.black) from left to right
            content.mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: p1),
                        .init(color: .clear, location: p2),
                        .init(color: .clear, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        } else {
            // Outgoing: sweeps clear (.clear) from left to right
            content.mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .clear, location: p1),
                        .init(color: .black, location: p2),
                        .init(color: .black, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }
    }
}

// MARK: - AnyTransition Extensions

public extension AnyTransition {
    /// Left-to-right wipe mask transition for skeleton-to-content transitions.
    /// New content sweeps in from left to right while placeholder sweeps out from left to right.
    static var leftToRightWipe: AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: LeftToRightWipeModifier(progress: 0, isIncoming: true),
                identity: LeftToRightWipeModifier(progress: 1, isIncoming: true)
            ),
            removal: .modifier(
                active: LeftToRightWipeModifier(progress: 1, isIncoming: false),
                identity: LeftToRightWipeModifier(progress: 0, isIncoming: false)
            )
        )
    }

}
