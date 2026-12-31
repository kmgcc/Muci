//
//  PluginSettingsView.swift
//  kmgccc_player
//
//  The installed plugins, and the page of one with its connections in the
//  open library.
//

import MuciInterface
import MuciLibraryStore
import MuciPlayer
import MuciTheme
import PluginKit
import SwiftUI

struct PluginSettingsView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.navigateSettingsSubpage) private var navigate

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyleTokens.sectionSpacing) {
            SettingsHeaderLabel("插件", systemImage: "puzzlepiece.extension")
            SettingsSection("已安装的插件") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(MusicPlugins.shared.installed.map(\.descriptor), id: \.id, content: row)
                }
            }
            .settingsSearchAnchor("plugins.installed")
        }
    }

    private func row(_ plugin: PluginDescriptor) -> some View {
        HStack(spacing: 12) {
            Button { navigate(.plugin(plugin.id)) } label: {
                HStack(spacing: 12) {
                    Image(systemName: plugin.source?.symbol ?? "puzzlepiece.extension")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(themeStore.accentColor)
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plugin.name)
                            .font(.callout.weight(.medium))
                        if let summary = plugin.source?.summary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            PluginSwitch(plugin: plugin)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Turns a plugin on and off, and its servers with it.
private struct PluginSwitch: View {
    let plugin: PluginDescriptor

    @EnvironmentObject private var appSession: AppSessionHost

    var body: some View {
        Toggle(plugin.name, isOn: Binding(
            get: { MusicPlugins.shared.isEnabled(plugin.id) },
            set: { isEnabled in
                MusicPlugins.shared.setEnabled(isEnabled, for: plugin.id)
                let servers = appSession.storeSession?.servers
                Task { await servers?.pluginChanged(plugin.id) }
            }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
    }
}

struct PluginDetailSettingsView: View {
    let pluginID: String

    @EnvironmentObject private var appSession: AppSessionHost
    @State private var servers = LiveQueryModel<[ServerOverview]>()
    @State private var draft: ServerDraft?

    var body: some View {
        ScrollView {
            if let plugin = MusicPlugins.shared.descriptor(pluginID) {
                VStack(alignment: .leading, spacing: SettingsStyleTokens.sectionSpacing) {
                    SettingsHeaderLabel(plugin.name, systemImage: plugin.source?.symbol ?? "puzzlepiece.extension")
                    SettingsSection {
                        VStack(alignment: .leading, spacing: 12) {
                            line("启用") { PluginSwitch(plugin: plugin) }
                            line("版本") {
                                Text(plugin.version)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if plugin.source != nil, let session = appSession.storeSession, let service = session.servers {
                        connections(in: session, service)
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 72)
                .padding(.bottom, 40)
                .frame(maxWidth: 800, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func line(_ title: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.callout)
            Spacer(minLength: 8)
            value()
        }
    }

    private func connections(in session: StoreLibrarySession, _ service: StoreServerService) -> some View {
        let rows = (servers.value ?? []).filter { $0.server.pluginID == pluginID }
        return SettingsSection("“\(session.info?.displayName ?? "")”中的连接", headerTrailing: {
            Button { draft = ServerDraft(pluginID: pluginID) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help("添加音乐来源")
            .accessibilityLabel("添加音乐来源")
            .disabled(!MusicPlugins.shared.isEnabled(pluginID))
        }) {
            if rows.isEmpty {
                Text("尚未添加连接")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                StoreServerRows(rows: rows, service: service)
            }
        }
        .task(id: session.generation) { servers.startServers(in: session) }
        .onDisappear { servers.stop() }
        .sheet(item: $draft) { MusicSourceSheet(service: service, draft: $0, libraryName: session.info?.displayName ?? "") }
    }
}
