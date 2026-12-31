//
//  GeneralSettingsView.swift
//  myPlayer2
//
//  kmgccc_player - General Settings View
//

import MuciInterface
import SwiftUI

/// General settings: system integration, updates and data sharing.
struct GeneralSettingsView: View {
    @EnvironmentObject private var appSession: AppSessionHost
    @ObservedObject private var seasonalEffects = SeasonalEffects.shared
    @AppStorage(UpdatePreferences.automaticUpdatesEnabledKey) private var automaticUpdatesEnabled = true
    @AppStorage("telemetry.anonymousUsageEnabled") private var telemetryEnabled: Bool = true
    @AppStorage(CrashReportPreferences.automaticUploadKey) private var automaticCrashReportUploadEnabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsHeaderLabel("通用", systemImage: "gearshape")

            SettingsSection("常规") {
                SettingsSwitchRow(
                    title: "自动更新",
                    isOn: $automaticUpdatesEnabled,
                    info: "自动检查并在后台下载更新；退出 App 或点击侧边栏“重启更新”时安装。"
                )
                VStack(alignment: .leading, spacing: 16) {
                    SettingsSwitchRow(title: "季节装饰", isOn: $seasonalEffects.isEnabled)
                    HStack {
                        Text("新手引导").settingsRowLabelStyle()
                        Spacer(minLength: 16)
                        Button("重新进入") { appSession.onboarding.requestRevisit() }
                            .audioDSPCapsuleButtonStyle()
                            .disabled(FullscreenWindowManager.shared.usesFullscreenPlayerUI)
                    }
                }
            }
            .settingsSearchAnchor("general.main")

            SettingsSection("数据共享") {
                VStack(alignment: .leading, spacing: 16) {
                    SettingsSwitchRow(
                        title: "帮助改进 Muci",
                        isOn: telemetryEnabledBinding,
                        detail: "发送与随机安装标识关联的使用与性能统计，包括后台任务的等待、完成情况和播放缓冲不足次数。"
                    )
                    SettingsSwitchRow(
                        title: "自动发送崩溃报告",
                        isOn: automaticCrashReportUploadBinding,
                        detail: "App 意外退出后，自动发送经过脱敏的技术报告，帮助定位错误。再次打开时会询问你是否愿意补充当时的操作。"
                    )
                }
            }
            .settingsSearchAnchor("general.privacy")
        }
        .onChange(of: automaticUpdatesEnabled) { _, enabled in
            UpdateCoordinator.shared.setAutomaticUpdatesEnabled(enabled)
        }
    }

    private var telemetryEnabledBinding: Binding<Bool> {
        Binding(
            get: { telemetryEnabled },
            set: { newValue in
                telemetryEnabled = newValue
                TelemetryService.shared.setTelemetryEnabled(newValue)
            }
        )
    }

    private var automaticCrashReportUploadBinding: Binding<Bool> {
        Binding(
            get: { automaticCrashReportUploadEnabled },
            set: { newValue in
                automaticCrashReportUploadEnabled = newValue
                CrashReportService.shared.automaticUploadPreferenceDidChange(newValue)
                MetricKitDiagnosticService.shared.automaticUploadPreferenceDidChange(newValue)
            }
        )
    }
}
