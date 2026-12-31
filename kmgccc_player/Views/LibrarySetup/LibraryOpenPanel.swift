//
//  LibraryOpenPanel.swift
//  kmgccc_player
//
//  Opening a library folder the listener points at, from the setup flow,
//  Settings, the onboarding and the recovery page.
//

import AppKit
import MuciLibraryStore
import MuciPlayer

extension LibraryManager {
    /// Opens the library at `url`. A copy of a listed library is asked
    /// about first, the upgrade of an old one is offered; false when
    /// nothing was opened.
    @discardableResult
    func openChosen(at url: URL, reconnecting id: UUID? = nil) async throws -> Bool {
        do {
            if let id { try await reconnect(id, at: url) } else { try await open(at: url) }
            return true
        } catch LibraryManagerError.needsMigration(let root) where offerUpgrade?(root) == true {
            return false
        } catch LibraryManagerError.copy(let copy, let original) {
            switch await Self.ask(copy: copy, original: original) {
            case .alertFirstButtonReturn: try await openCopyAsNew(at: copy)
            case .alertSecondButtonReturn: try await open(at: original)
            default: return false
            }
            return true
        }
    }

    private static func ask(copy: URL, original: URL) async -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = "“\(copy.lastPathComponent)”是另一资料库的副本"
        alert.informativeText = "原资料库位于 \(original.path)。作为新资料库打开后，两者各自保存改动。"
        alert.addButton(withTitle: "作为新资料库打开")
        alert.addButton(withTitle: "打开原资料库")
        alert.addButton(withTitle: "取消")
        guard let window = NSApp.keyWindow ?? AppKitMainSplitWindowController.mainWindow else { return alert.runModal() }
        return await alert.beginSheetModal(for: window)
    }
}
