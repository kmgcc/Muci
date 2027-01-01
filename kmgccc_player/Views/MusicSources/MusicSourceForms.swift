//
//  MusicSourceForms.swift
//  kmgccc_player
//
//  Choosing a kind of music source and saying where a server is: the same in
//  a new library, in one that is open and in the onboarding.
//

import MuciInterface
import MuciLibraryStore
import MuciPlayer
import MuciTheme
import MusicSources
import PluginKit
import PopupKit
import SwiftUI

/// The popup every way of adding a source begins with. A choice goes on to
/// what that source needs.
struct MusicSourcePicker: View {
    let onChoose: (MusicSourceType) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppPopupFrame(title: "添加音乐来源", systemImage: "music.note.list", onClose: { dismiss() }) {
            MusicSourceTypeList {
                onChoose($0)
                dismiss()
            }
        } footer: {
            AppPopupActionGroup {
                Button("取消") { dismiss() }
                    .buttonStyle(AppDialogGlassButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: AppPopupStyle().width)
    }
}

/// Local files and the kinds the plugins bring.
struct MusicSourceTypeList: View {
    var plugins: MusicPlugins = .shared
    let onChoose: (MusicSourceType) -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    private static let visibleCount = 5

    var body: some View {
        let types = plugins.sourceTypes
        if types.count > Self.visibleCount {
            AppPopupScrollRegion { rows(types) }
                .frame(height: 300)
        } else {
            rows(types)
        }
    }

    private func rows(_ types: [MusicSourceType]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(types) { type in
                Button { onChoose(type) } label: { row(type) }
                    .buttonStyle(.plain)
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
            Text(type.description.place.title)
                .font(.caption)
                .foregroundStyle(.secondary)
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

/// One source that was added, with what is known of it.
struct AddedMusicSourceRow: View {
    let symbol: String
    let name: String
    let detail: String
    var onRemove: (() -> Void)?

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.callout)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("移除")
                .accessibilityLabel("移除 \(name)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .appPopupContentBackground(cornerRadius: 10)
    }
}

struct ServerDraftFields: View {
    @Bindable var draft: ServerDraft
    var plugins: MusicPlugins = .shared
    /// A field changed after an earlier attempt failed.
    var onEdit: (() -> Void)?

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
        .onChange(of: draft.address) { _, _ in onEdit?() }
        .onChange(of: draft.otherAddress) { _, _ in onEdit?() }
        .onChange(of: draft.account) { _, _ in onEdit?() }
        .onChange(of: draft.password) { _, _ in onEdit?() }
        .onChange(of: draft.name) { _, _ in onEdit?() }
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
