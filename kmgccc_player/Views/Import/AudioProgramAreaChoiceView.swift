import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI

struct AudioProgramAreaChoiceView: View {
    @Bindable var request: AudioProgramAreaChoice
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        SettingsTaskDialog(title: request.title, subtitle: request.fileName,
            systemImage: request.systemImage, iconColor: themeStore.accentColor, onClose: { finish(nil) }) {
            if request.areas.count > 1 {
                Picker("导入内容", selection: $request.selectedArea) {
                    ForEach(request.areas, id: \.self) { area in
                        Text(request.labels.isEmpty ? (area == 0 ? "立体声" : "多声道") : request.labels[area]).tag(area)
                    }
                }
                .pickerStyle(.radioGroup)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !request.trackTitles.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(request.trackTitles.enumerated()), id: \.offset) { _, title in
                            Text(title).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .scrollbarContentInset()
                }
                .scrollbarViewport(outset: ScrollbarGutter.width)
                .frame(maxHeight: 220)
            }
        } footer: {
            SettingsTaskDialogButton("取消", kind: .secondary) { finish(nil) }
            SettingsTaskDialogButton(request.actionTitle, kind: .primary) { finish(request.selectedArea) }
        }
        .frame(width: 440)
        .onDisappear { request.finish(nil) }
    }
    private func finish(_ area: Int?) {
        request.finish(area)
        dismiss()
    }
}
