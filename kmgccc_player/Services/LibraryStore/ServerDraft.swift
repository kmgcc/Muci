//
//  ServerDraft.swift
//  kmgccc_player
//
//  What is typed about a music server before a library knows it.
//

import Foundation
import MuciLibraryStore
import MusicSources
import Observation

/// A server that answered and accepted the account. Lives in memory until it
/// is added to a library.
nonisolated struct PendingServer: Sendable, Identifiable {
    let record: ServerRecord
    let password: String
    var id: String { record.id }
}

@MainActor
@Observable
final class ServerDraft: Identifiable {
    var name = ""
    var address = ""
    var otherAddress = ""
    var account = ""
    var password = ""
    let pluginID: String
    /// The server being changed; nil for a new one.
    let known: ServerRecord?

    init(pluginID: String) {
        self.pluginID = pluginID
        known = nil
    }

    init(_ server: ServerRecord) {
        pluginID = server.pluginID
        known = server
        name = server.displayName
        account = server.account
        address = server.routes.first?.absoluteString ?? ""
        otherAddress = server.routes.dropFirst().first?.absoluteString ?? ""
    }

    var isComplete: Bool {
        !Self.trimmed(address).isEmpty && !Self.trimmed(account).isEmpty && (known != nil || !password.isEmpty)
    }

    /// Throws `ServerProblem` for an address that cannot be one.
    func record() throws -> ServerRecord {
        guard let route = SourceConnection.route(typed: address) else { throw ServerProblem.incompleteAddress }
        var routes = [route]
        if !Self.trimmed(otherAddress).isEmpty {
            guard let other = SourceConnection.route(typed: otherAddress) else { throw ServerProblem.otherAddress }
            if other != route { routes.append(other) }
        }
        let name = Self.trimmed(name)
        guard var server = known else {
            return ServerRecord(id: SourceInstanceID.new().rawValue, pluginID: pluginID, displayName: name,
                                account: Self.trimmed(account), routes: routes)
        }
        server.routes = routes
        if !name.isEmpty { server.displayName = name }
        return server
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
