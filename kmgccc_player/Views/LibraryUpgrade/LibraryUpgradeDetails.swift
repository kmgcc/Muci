//
//  LibraryUpgradeDetails.swift
//  kmgccc_player
//
//  The report of an upgrade to read: what the new library holds, what was
//  wrong in the old one and with which songs, and which files stayed there.
//

import MuciInterface
import MuciLibraryStore
import MuciPlayer
import PopupKit
import SwiftUI

struct LibraryUpgradeDetails: View {
    let report: MigrationReport
    let migration: LibraryMigrationController

    @State private var titles: [String: String] = [:]

    private var findings: [LibraryUpgradeText.Finding] { LibraryUpgradeText.findings(report) }

    var body: some View {
        OnboardingPage(subtitle: "以下内容已写入新资料库，并与旧资料库逐项核对。") {
            AppPopupScrollRegion {
                VStack(alignment: .leading, spacing: 18) {
                    contents
                    if !findings.isEmpty {
                        section("旧资料库中原有的问题") {
                            ForEach(findings, id: \.text) { finding in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(finding.text)
                                        .font(.system(size: 12))
                                    if let songs = songs(finding) {
                                        Text(songs)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if !report.unmigratedUserFiles.isEmpty {
                        section("留在旧资料库中的文件") {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(report.unmigratedUserFiles, id: \.self) { path in
                                    Text(path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                        .help(path)
                                }
                            }
                        }
                    }
                }
            }
        }
        .task { titles = await migration.songTitles(findings.flatMap(\.songIDs)) }
    }

    private var contents: some View {
        VStack(spacing: 8) {
            ForEach(LibraryUpgradeText.contents(report), id: \.title) { item in
                HStack {
                    Text(item.title)
                    Spacer()
                    Text(item.count.formatted())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 13))
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .appPopupContentBackground(cornerRadius: 10)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    /// The report knows five songs of a kind at most.
    private func songs(_ finding: LibraryUpgradeText.Finding) -> String? {
        let names = finding.songIDs.compactMap { titles[$0] }
        guard !names.isEmpty else { return nil }
        return names.joined(separator: "、") + (finding.songIDs.count >= 5 ? "等" : "")
    }
}
