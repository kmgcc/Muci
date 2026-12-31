//
//  SidebarTaskProgress.swift
//  myPlayer2
//
//  Lightweight presentation model for compact sidebar background-task status.
//

import Foundation

public struct SidebarTaskProgress: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case running
        case completed
        case failed
        case reminder
    }

    public let title: String
    public let detail: String
    public let fractionCompleted: Double?
    public let state: State
    /// Symbol for a running task with known progress; a download arrow
    /// when nil.
    public var systemImage: String? = nil

    public nonisolated init(
        title: String,
        detail: String,
        fractionCompleted: Double?,
        state: State,
        systemImage: String? = nil
    ) {
        self.title = title
        self.detail = detail
        self.fractionCompleted = fractionCompleted
        self.state = state
        self.systemImage = systemImage
    }

    public var percentageText: String? {
        guard let fractionCompleted else { return nil }
        let bounded = min(1, max(0, fractionCompleted))
        return "\(Int((bounded * 100).rounded()))%"
    }
}
