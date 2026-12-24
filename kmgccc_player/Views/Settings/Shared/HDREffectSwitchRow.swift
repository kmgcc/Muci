//
//  HDREffectSwitchRow.swift
//  myPlayer2
//
//  Global HDR switch. Available only while the window sits on an XDR display.
//

import SwiftUI

struct HDREffectSwitchRow: View {
    @Environment(AppSettings.self) private var settings
    @State private var displayHDRInfo = HDRDisplayInfo.unsupported

    private var isAvailable: Bool { displayHDRInfo.allowsHDRHighlight }

    var body: some View {
        @Bindable var settings = settings
        VStack(alignment: .leading, spacing: 6) {
            SettingsSwitchRow(
                title: "HDR 效果",
                // The saved choice stays untouched and returns on an XDR display.
                isOn: isAvailable ? $settings.audioVisualizationHDREnabled : .constant(false),
                info: "开启后部分视觉元素会使用 HDR 来增强可读性与视觉效果。"
            )
            .disabled(!isAvailable)
            .opacity(isAvailable ? 1 : 0.45)

            // Outside the dimmed row, so the reason stays readable.
            if !isAvailable {
                Text("需要 XDR 显示器")
                    .settingsDescriptionStyle()
            }
        }
        .background {
            HDRDisplayCapabilityReader(info: $displayHDRInfo)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
        }
    }
}
