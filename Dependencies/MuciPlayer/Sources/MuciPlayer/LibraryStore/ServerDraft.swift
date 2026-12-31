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
public nonisolated struct PendingServer: Sendable, Identifiable {
    public let record: ServerRecord
    let password: String
    public var id: String { record.id }
}

@MainActor
@Observable
public final class ServerDraft: Identifiable {
    public internal(set) var name = ""
    public var address = ""
    public internal(set) var otherAddress = ""
    public var account = ""
    public internal(set) var password = ""
    public let pluginID: String
    /// The server being changed; nil for a new one.
    public let known: ServerRecord?

    public init(pluginID: String) {
        self.pluginID = pluginID
        known = nil
    }

    public init(_ server: ServerRecord) {
        pluginID = server.pluginID
        known = server
        name = server.displayName
        account = server.account
        address = server.routes.first?.absoluteString ?? ""
        otherAddress = server.routes.dropFirst().first?.absoluteString ?? ""
    }

    public var isComplete: Bool {
        !Self.trimmed(address).isEmpty && !Self.trimmed(account).isEmpty && (known != nil || !password.isEmpty)
    }

    /// Throws `ServerProblem` for an address that cannot be one.
    public func record() throws -> ServerRecord {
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
