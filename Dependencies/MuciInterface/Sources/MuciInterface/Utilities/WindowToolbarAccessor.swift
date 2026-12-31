//
//  WindowToolbarAccessor.swift
//  myPlayer2
//
//  kmgccc_player - Window Toolbar Accessor
//  Allows small AppKit adjustments (e.g. removing default toolbar items).
//

import AppKit
import SwiftUI

/// A tiny NSViewRepresentable that exposes the hosting NSWindow for configuration.
public struct WindowToolbarAccessor: NSViewRepresentable {

    let configure: (NSWindow) -> Void
    var configureContinuously: Bool = false

    public init(configure: @escaping (NSWindow) -> Void, configureContinuously: Bool = false) {
        self.configure = configure
        self.configureContinuously = configureContinuously
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if Thread.isMainThread {
            configureIfNeeded(for: nsView, coordinator: context.coordinator)
        } else {
            DispatchQueue.main.async {
                configureIfNeeded(for: nsView, coordinator: context.coordinator)
            }
        }
    }

    private func configureIfNeeded(for nsView: NSView, coordinator: Coordinator) {
        guard let window = nsView.window else { return }

        // Only configure once per window instance to avoid repeated AppKit churn.
        let needsConfigure = coordinator.lastConfiguredWindow !== window

        guard needsConfigure || configureContinuously else { return }
        if needsConfigure {
            coordinator.lastConfiguredWindow = window
        }
        configure(window)
    }

    public final class Coordinator {
        weak var lastConfiguredWindow: NSWindow?
    }
}
