//
//  StorageBackupsSection.swift
//  kmgccc_player
//
//  Settings › Storage: the library's database backups, made on their own or
//  by hand, and going back to one.
//

import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciPlayer
import SwiftUI

struct StorageBackupsSection: View {
    let session: StoreLibrarySession?
    /// Measures the page again.
    let refresh: () async -> Void

    @EnvironmentObject private var appSession: AppSessionHost

    private enum Question: Identifiable {
        case restore(LibraryStore.BackupFile), delete(LibraryStore.BackupFile)

        var id: String {
            switch self {
            case .restore(let backup): "restore:" + backup.name
            case .delete(let backup): "delete:" + backup.name
            }
        }

        var title: String {
            switch self {
            case .restore(let backup): "将资料库恢复到 \(StorageBackupsSection.day(backup.createdAt))？"
            case .delete: "删除这份备份？"
            }
        }

        var message: String {
            switch self {
            case .restore: "此后的编辑、歌单改动和播放记录会退回到当时的状态。恢复前会先备份现在的资料库，播放将停止。"
            case .delete(let backup): "将删除 \(StorageBackupsSection.day(backup.createdAt)) 的资料库备份。删除后无法恢复。"
            }
        }
    }

    @State private var backups: [LibraryStore.BackupFile] = []
    @State private var isAutomatic = true
    @State private var state: LibraryStore.AutomaticBackup?
    @State private var isBusy = false
    @State private var question: Question?
    @State private var failure: String?

    var body: some View {
        SettingsSection("备份") {
            VStack(alignment: .leading, spacing: SettingsStyleTokens.groupSpacing) {
                SettingsSwitchRow(
                    title: "自动备份",
                    isOn: Binding(get: { isAutomatic }, set: setAutomatic),
                    info: "资料库有改动时，在空闲时备份，每天最多一次；满两天没有备份时会直接备份。保留最近的 5 份，更早的每周留 1 份，最多 4 份。"
                )
                if case .noSpace(let required, let available)? = state {
                    Text("磁盘空间不足，自动备份已暂停。备份需要 \(Self.size(required)) 可用空间，现在有 \(Self.size(available))。")
                        .settingsDescriptionStyle()
                }
                ForEach(backups) { backup in
                    Divider()
                    row(backup)
                }
                Divider()
                VStack(alignment: .leading, spacing: SettingsStyleTokens.inlineSpacing) {
                    StorageActionButton(title: "立即备份", isBusy: isBusy, isDisabled: session == nil, action: backUp)
                    Text("备份保存歌曲信息、歌词、歌单和播放记录。音频文件、封面原图与动态封面留在资料库文件夹里，需要另外保存。")
                        .settingsDescriptionStyle()
                    if let failure {
                        Text(failure)
                            .settingsDescriptionStyle()
                    }
                }
            }
        }
        .task(id: session?.generation) { await load() }
        .alert(question?.title ?? "", isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }), presenting: question) { asked in
            Button("取消", role: .cancel) {}
            switch asked {
            case .restore(let backup): Button("恢复") { restore(backup) }
            case .delete(let backup): Button("删除", role: .destructive) { delete(backup) }
            }
        } message: { asked in
            Text(asked.message)
        }
    }

    private func row(_ backup: LibraryStore.BackupFile) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Self.day(backup.createdAt))
                    .settingsRowLabelStyle()
                Text(Self.size(backup.bytes))
                    .settingsDescriptionStyle()
                    .monospacedDigit()
            }
            Spacer(minLength: 16)
            StorageActionButton(title: "恢复…", isDisabled: isBusy) { question = .restore(backup) }
            StorageActionButton(title: "删除…", isDisabled: isBusy) { question = .delete(backup) }
        }
    }

    // MARK: Actions

    private func load() async {
        guard let session else { return }
        do {
            let found = try await session.read { (try $0.backups(), try $0.automaticBackup()) }
            backups = found.0
            state = found.1
            isAutomatic = found.1 != .off
        } catch {
            if !(error is StoreLibrarySessionError) { Log.error("[Storage] backups not read: \(error)", category: .library) }
        }
    }

    private func perform(_ problem: String, _ body: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        failure = nil
        Task {
            do { try await body() } catch {
                Log.error("[Storage] \(problem): \(error)", category: .library)
                failure = problem
            }
            isBusy = false
            await load()
            await refresh()
        }
    }

    private func setAutomatic(_ enabled: Bool) {
        guard let session else { return }
        isAutomatic = enabled
        perform("未能更改自动备份。") { try await session.setBacksUpAutomatically(enabled) }
    }

    private func backUp() {
        guard let session else { return }
        perform("未能备份资料库，请检查磁盘空间。") {
            try await session.read { store in
                try store.createBackup()
                _ = try store.pruneBackups()
            }
        }
    }

    private func delete(_ backup: LibraryStore.BackupFile) {
        guard let session else { return }
        perform("未能删除备份。") { try await session.read { try $0.deleteBackup(named: backup.name) } }
    }

    private func restore(_ backup: LibraryStore.BackupFile) {
        guard let session else { return }
        let libraries = appSession.libraries, id = session.context.id
        perform("未能恢复这份备份，资料库保持原样。") { _ = try await libraries.restore(id, backup: backup.name) }
    }

    fileprivate static func day(_ date: Date) -> String { date.formatted(date: .long, time: .shortened) }
    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
