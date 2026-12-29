//
//  SongDownloadMark.swift
//  kmgccc_player
//
//  Whether a server's song is kept here, or how far it has come.
//

import SwiftUI

struct SongDownloadMark: View {
    let service: StoreDownloadService
    let trackID: String
    var size: CGFloat = 12

    var body: some View {
        switch service.mark(of: trackID) {
        case .arriving(let fraction)?:
            ProgressView(value: fraction)
                .progressViewStyle(.circular)
                .controlSize(.mini)
                .frame(width: size, height: size)
                .help("正在下载")
                .accessibilityLabel("正在下载")
                .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
        case .waiting?: symbol("arrow.down.circle.dotted", "等待下载")
        case .done?: symbol("arrow.down.circle.fill", "已下载")
        case .failed(let reason)?: symbol("exclamationmark.circle", reason)
        case nil: EmptyView()
        }
    }

    private func symbol(_ name: String, _ label: String) -> some View {
        Image(systemName: name)
            .font(.system(size: size))
            .help(label)
            .accessibilityLabel(label)
    }
}
