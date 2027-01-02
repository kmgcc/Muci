import Foundation
import Testing
@testable import MuciSync

@Suite struct NearbyTests {
    @Test func onlyMuciSyncIsTakenFromTheNetwork() throws {
        let found = try #require(NearbyMuciSync(name: "NAS", announced: ["id": "00112233445566ff", "port": "4534"]))
        #expect(found.address.absoluteString == "http://muci-sync-00112233445566ff.local:4534")
        for announced in [[:], ["id": "00112233445566ff"], ["id": "evil.example/00000", "port": "4534"], ["id": "00112233445566FF", "port": "4534"],
                          ["id": "00112233445566ff", "port": "0"], ["id": "00112233445566ff", "port": "4534@evil.example"]] {
            #expect(NearbyMuciSync(name: "NAS", announced: announced) == nil)
        }
    }

    /// With `MUCI_SYNC_NEARBY`, the name of a service that runs here.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUCI_SYNC_NEARBY"] != nil), .timeLimit(.minutes(1)))
    func aServiceOnThisNetworkIsFoundAndAnswers() async throws {
        let name = ProcessInfo.processInfo.environment["MUCI_SYNC_NEARBY"]
        for await all in NearbyMuciSync.all() {
            guard let found = all.first(where: { $0.name == name }) else { continue }
            let info = try #require(try await MuciSyncService.info(found.address))
            #expect(info.id == found.id && info.name == name)
            return
        }
    }
}
