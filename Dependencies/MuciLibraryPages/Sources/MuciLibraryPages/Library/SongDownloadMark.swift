//
//  SongDownloadMark.swift
//  kmgccc_player
//
//  Whether a server's song is kept or cached here, or how far it has come. Every state
//  is drawn in the same circle, in the foreground style around it.
//

import MuciPlayer
import SwiftUI

public struct SongDownloadMark: View {
    let service: StoreDownloadService
    let trackID: String

    static let size: CGFloat = 14

    public init(service: StoreDownloadService, trackID: String) {
        self.service = service
        self.trackID = trackID
    }

    public var body: some View {
        switch service.mark(of: trackID) {
        case .arriving(let fraction)?:
            DownloadProgressRing(fraction: fraction, lineWidth: 2)
                .frame(width: Self.size, height: Self.size)
                .help("正在下载")
                .accessibilityElement()
                .accessibilityLabel("正在下载")
                .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
        case .waiting?: disc("arrow.down", "等待下载", opacity: 0.4)
        case .done?: disc("arrow.down", "已下载", opacity: 0.85)
        case .failed(let reason)?: disc("exclamationmark", reason, opacity: 1)
        case .cached?: disc("checkmark", "已缓存，可离线听", opacity: 0.55)
        case nil: EmptyView()
        }
    }

    private func disc(_ symbol: String, _ label: String, opacity: Double) -> some View {
        Circle()
            .fill(.foreground.opacity(0.2))
            .frame(width: Self.size, height: Self.size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 8, weight: .heavy))
                    .opacity(opacity)
            }
            .help(label)
            .accessibilityElement()
            .accessibilityLabel(label)
    }
}

struct DownloadProgressRing: View {
    let fraction: Double
    let lineWidth: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .stroke(.foreground.opacity(0.2), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: min(max(fraction, 0.03), 1))
                .stroke(.foreground, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(lineWidth / 2)
    }
}
