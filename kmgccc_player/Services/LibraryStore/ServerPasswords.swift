//
//  ServerPasswords.swift
//  kmgccc_player
//
//  The passwords of music servers, in the login keychain by server ID.
//

import Foundation
import PluginKit
import Security

nonisolated struct ServerPasswords: Sendable {
    private let service: String

    init(service: String = "\(Bundle.main.bundleIdentifier ?? "kmgccc.player").music-servers") { self.service = service }

    private func item(_ server: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: server]
    }

    /// Blocks while the keychain asks the user.
    func read(_ server: String) throws -> String {
        var query = item(server)
        query[kSecReturnData] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data,
              let password = String(data: data, encoding: .utf8) else { throw SourceError.signIn("no password in the keychain") }
        return password
    }

    func save(_ password: String, for server: String) throws {
        let value: [CFString: Any] = [kSecValueData: Data(password.utf8)]
        var status = SecItemUpdate(item(server) as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item(server).merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func remove(_ server: String) { SecItemDelete(item(server) as CFDictionary) }
}
