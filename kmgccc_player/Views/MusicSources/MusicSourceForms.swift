//
//  MusicSourceForms.swift
//  kmgccc_player
//
//  Choosing a kind of music source and typing where a server is: the same in
//  a new library, in one that is open and in the onboarding.
//

import MuciLibraryStore
import MusicSources
import PluginKit
import SwiftUI

/// 本地 or 云端, then the kinds of sources there. A choice of a kind goes on
/// at once.
struct MusicSourceTypePicker: View {
    @Binding var place: SourceDescription.Place
    var plugins: MusicPlugins = .shared
    let onChoose: (MusicSourceType) -> Void

    var body: some View {
        let types = plugins.sourceTypes(in: place)
        VStack(alignment: .leading, spacing: 14) {
            AppDialogCapsuleSlider(segments: SourceDescription.Place.allCases, selection: $place) { $0.title }
            MusicSourceTypeList(types: types, onChoose: onChoose)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MusicSourceTypeList: View {
    let types: [MusicSourceType]
    let onChoose: (MusicSourceType) -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(types) { type in
                Button { onChoose(type) } label: { row(type) }
                    .buttonStyle(.plain)
            }
            if types.isEmpty {
                Text("可在“设置”的“插件”中启用音乐源")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ type: MusicSourceType) -> some View {
        HStack(spacing: 12) {
            Image(systemName: type.description.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(type.name)
                    .font(.callout.weight(.medium))
                Text(type.description.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .appPopupContentBackground(cornerRadius: 10)
    }
}

struct ServerDraftFields: View {
    @Bindable var draft: ServerDraft
    var plugins: MusicPlugins = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            field("地址", prompt: plugins.descriptor(draft.pluginID)?.source?.addressExample ?? "", text: $draft.address)
            field("备用地址", prompt: "可选，主地址连不上时使用", text: $draft.otherAddress)
            field("账号", prompt: "", text: $draft.account)
                .disabled(draft.known != nil)
            labelled("密码") {
                SecureField("", text: $draft.password, prompt: Text(draft.known == nil ? "" : "留空则沿用已保存的密码"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("密码")
            }
            field("名称", prompt: "可选", text: $draft.name)
        }
    }

    private func labelled(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            content()
        }
    }

    private func field(_ label: String, prompt: String, text: Binding<String>) -> some View {
        labelled(label) {
            TextField("", text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
        }
    }
}
