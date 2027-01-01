//
//  ExternalPlaySettings.swift
//  kmgccc_player
//
//  Whether what was heard in other players is kept.
//

import MuciInterface
import MuciModels
import SwiftUI

struct ExternalPlaySettings: View {
    @State private var settings = AppSettings.shared

    var body: some View {
        SettingsSection("外部播放") {
            SettingsSwitchRow(
                title: "保存外部播放记录",
                isOn: Binding(get: { settings.keepsExternalPlays }, set: { settings.keepsExternalPlays = $0 }),
                info: "使用外部播放时，在 Apple Music 等播放器中听过的歌曲会单独保存在这台 Mac 上，与各个资料库分开，清除缓存后仍然保留。关闭后，新听的歌曲只留在临时缓存中，已有的记录保留。"
            )
        }
    }
}
