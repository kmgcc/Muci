import Foundation
import Network

/// Muci Sync services that announce themselves on the local network.
public struct NearbyMuciSync: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var port: Int

    /// By its own name on the local network, which stays when the router
    /// gives the machine another address.
    public var address: URL { URL(string: "http://muci-sync-\(id).local:\(port)")! }

    /// `nil`: the announcement is not one of Muci Sync. It can come from
    /// anything on the network.
    init?(name: String, announced: [String: String]) {
        guard let id = announced["id"], id.count == 16, id.allSatisfy({ "0123456789abcdef".contains($0) }),
              let port = announced["port"].flatMap(Int.init), (1...65535).contains(port) else { return nil }
        self.id = id
        self.name = name
        self.port = port
    }

    /// What is there now, each time it changes, until the task ends.
    public static func all() -> AsyncStream<[NearbyMuciSync]> {
        AsyncStream { continuation in
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_muci-sync._tcp", domain: "local."), using: .tcp)
            browser.browseResultsChangedHandler = { results, _ in
                var found: [String: NearbyMuciSync] = [:]
                for result in results {
                    guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let record) = result.metadata,
                          let service = NearbyMuciSync(name: name, announced: record.dictionary) else { continue }
                    found[service.id] = service
                }
                continuation.yield(found.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) })
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "MuciSync.nearby"))
        }
    }
}
