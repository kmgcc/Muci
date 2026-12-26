import Foundation

public enum PluginOperation: String, Sendable, Hashable, CaseIterable {
    case browse, search, stream, artwork, lyrics
    case readPlaylists, editPlaylist
    case readFavorites, setFavorite
    case reportPlay, editMetadata
}

/// What an operation is done to, where that makes a difference.
public enum OperationTarget: Sendable, Hashable {
    case anything
    case track(String)
    case playlist(String)
}

/// Whether an operation can be used now, and everything that stands in the way.
public struct OperationStatus: Sendable, Equatable {
    public enum Availability: Sendable, Equatable {
        case available
        /// Confirmed; asking again changes nothing.
        case unavailable
        /// The connection is in trouble. Says nothing about the server's abilities.
        case interrupted
        case unknown
    }

    public enum Layer: Sendable, Equatable {
        case client, plugin, server, permission, connection, dependency, unconfirmed
    }

    public enum Remedy: Sendable, Equatable {
        case retry, signInAgain, checkAddress, checkAgain, enablePlugin, setUpDependency
        /// Keep the change in Muci alone.
        case keepInMuci
    }

    public struct Reason: Sendable, Equatable {
        public var layer: Layer
        /// What was seen, for diagnostics; not text for the listener.
        public var evidence: String
        public var remedies: [Remedy]
    }

    public var availability: Availability
    /// Most telling first.
    public var reasons: [Reason]
    public var isAvailable: Bool { availability == .available }
}

/// What is known about one connection's abilities. Knowledge comes from the
/// server's own report and from what operations actually ran into; a timeout
/// never turns into "not supported".
public struct OperationLedger: Sendable {
    private struct Key: Hashable, Sendable {
        var operation: PluginOperation
        var target: OperationTarget
    }
    private enum Trouble: Equatable, Sendable {
        case network(String), signIn(String), address(String)
    }

    /// What this version of Muci has a use for.
    public var client: Set<PluginOperation>
    /// Operations that need something the listener has not set up.
    public var missingDependencies: [PluginOperation: String] = [:]
    private var server: [PluginOperation: (supported: Bool, evidence: String)] = [:]
    private var permission: [Key: (allowed: Bool, evidence: String)] = [:]
    private var trouble: Trouble?

    public init(client: Set<PluginOperation>) { self.client = client }

    /// After signing in again, changing account or updating the plugin or
    /// server, nothing learned before counts.
    public mutating func forget() {
        server = [:]
        permission = [:]
        trouble = nil
    }

    public mutating func learn(_ report: ServerReport) {
        trouble = nil
        for (operation, supported) in report.supports {
            server[operation] = (supported, "\(report.name) \(report.version)")
        }
    }

    public mutating func learn(_ playlists: [SourcePlaylist]) {
        for playlist in playlists {
            let key = Key(operation: .editPlaylist, target: .playlist(playlist.id))
            if let editable = playlist.isEditable {
                permission[key] = (allowed: editable, evidence: editable ? "editable playlist" : "read-only playlist")
            } else {
                permission[key] = nil
            }
        }
    }

    public mutating func succeeded(_ operation: PluginOperation, on target: OperationTarget = .anything) {
        trouble = nil
        server[operation] = (true, "worked")
        permission[Key(operation: operation, target: target)] = (true, "worked")
    }

    public mutating func failed(_ operation: PluginOperation, on target: OperationTarget = .anything, with error: any Error) {
        switch error as? SourceError {
        case .timedOut: trouble = .network("timed out")
        case .unreachable(let text): trouble = .network(text)
        case .signIn(let text): trouble = .signIn(text)
        case .setup(let text): trouble = .address(text)
        case .needsSecureAddress: trouble = .address("needs https")
        case .notSupported(let text):
            trouble = nil
            server[operation] = (false, text)
        case .notPermitted(let text):
            trouble = nil
            permission[Key(operation: operation, target: target)] = (false, text)
        // One missing song or one odd answer says nothing about the ability.
        default: break
        }
    }

    func status(of operation: PluginOperation, on target: OperationTarget, provided: Bool, running: Bool) -> OperationStatus {
        typealias Reason = OperationStatus.Reason
        var confirmed: [Reason] = [], passing: [Reason] = []
        let keep: [OperationStatus.Remedy] = operation == .editMetadata || operation == .editPlaylist ? [.keepInMuci] : []

        if !client.contains(operation) { confirmed.append(Reason(layer: .client, evidence: "not in this version", remedies: [])) }
        if let known = server[operation], !known.supported {
            confirmed.append(Reason(layer: .server, evidence: known.evidence, remedies: keep))
        }
        if !provided { confirmed.append(Reason(layer: .plugin, evidence: "not offered", remedies: keep)) }
        if !running { confirmed.append(Reason(layer: .plugin, evidence: "switched off", remedies: [.enablePlugin])) }
        let allowed = permission[Key(operation: operation, target: target)]
            ?? permission[Key(operation: operation, target: .anything)]
        if let allowed, !allowed.allowed {
            confirmed.append(Reason(layer: .permission, evidence: allowed.evidence, remedies: keep))
        }
        if let missing = missingDependencies[operation] {
            confirmed.append(Reason(layer: .dependency, evidence: missing, remedies: [.setUpDependency]))
        }
        switch trouble {
        case .network(let text): passing.append(Reason(layer: .connection, evidence: text, remedies: [.retry]))
        case .signIn(let text): passing.append(Reason(layer: .connection, evidence: text, remedies: [.signInAgain]))
        case .address(let text): passing.append(Reason(layer: .connection, evidence: text, remedies: [.checkAddress]))
        case nil: break
        }

        if !confirmed.isEmpty { return OperationStatus(availability: .unavailable, reasons: confirmed + passing) }
        if !passing.isEmpty { return OperationStatus(availability: .interrupted, reasons: passing) }
        if server[operation]?.supported == true { return OperationStatus(availability: .available, reasons: []) }
        return OperationStatus(availability: .unknown, reasons: [
            Reason(layer: .unconfirmed, evidence: "never tried", remedies: [.checkAgain]),
        ])
    }
}
