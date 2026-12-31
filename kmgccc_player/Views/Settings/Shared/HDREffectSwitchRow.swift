//
//  HDREffectSwitchRow.swift
//  myPlayer2
//
//  Global HDR switch. Available while the window sits on a display exposing
//  HDR or EDR headroom; disabled on pure SDR output.
//

import MuciColor
import MuciInterface
import MuciModels
import SwiftUI

struct HDREffectSwitchRow: View {
    @Environment(AppSettings.self) private var settings
    @State private var displayHDRInfo = DisplayHDRCapability.initialInfo

    private var isAvailable: Bool { displayHDRInfo.allowsHDRHighlight }

    var body: some View {
        @Bindable var settings = settings
        VStack(alignment: .leading, spacing: 6) {
            SettingsSwitchRow(
                title: "HDR 效果",
                // The saved choice stays untouched and returns when HDR/EDR is active.
                isOn: isAvailable ? $settings.audioVisualizationHDREnabled : .constant(false),
                info: "开启后部分视觉元素会使用 HDR 来增强可读性与视觉效果。"
            )
            .disabled(!isAvailable)
            .opacity(isAvailable ? 1 : 0.45)

            // Outside the dimmed row, so the reason stays readable.
            if !isAvailable {
                Text("当前显示器以 SDR 输出")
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
