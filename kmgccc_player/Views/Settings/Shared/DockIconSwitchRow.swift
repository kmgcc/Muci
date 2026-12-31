//
//  DockIconSwitchRow.swift
//  myPlayer2
//
//  Shows or hides the Dock icon. Shared by the appearance and menu bar settings.
//

import MuciInterface
import MuciModels
import SwiftUI

struct DockIconSwitchRow: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        SettingsSwitchRow(
            title: "显示 Dock 图标",
            isOn: $settings.menuBarShowDockIcon,
            info: "启用菜单栏后可以隐藏，之后从菜单栏面板或右键菜单打开主窗口。"
        )
        .disabled(!settings.menuBarEnabled)
        .opacity(settings.menuBarEnabled ? 1 : 0.45)
    }
}
