//
//  FeatureTipTextView.swift
//  kmgccc_player
//
//  A feature tip made of a title and one paragraph.
//

import MuciInterface
import PopupKit
import SwiftUI

struct FeatureTipTextView: View {
    let title: String
    let text: String
    let onClose: () -> Void

    var body: some View {
        AppPopupFrame(
            title: title, onClose: onClose, showsFooter: false,
            rendersSurface: false, style: .appTip
        ) {
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } footer: {
            EmptyView()
        }
        .frame(width: 288, alignment: .leading)
    }
}
