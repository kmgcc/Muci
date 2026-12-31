import Foundation
import Observation

@Observable
@MainActor
public final class SkinParameterStore {
    @ObservationIgnored private let defaults: UserDefaults
    public private(set) var revision: UInt64 = 0
    /// Decoded values by storage key. A settings page reads every parameter several times over, and
    /// this store is the only writer.
    @ObservationIgnored private var decoded: [String: [String: SkinParameterValue]] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        migrateIfNeeded()
    }

    /// The v1 namespace held the experimental Zichao pacing parameters. The
    /// v2 move drops only those experimental ids; the skin's user-visible
    /// font, tempo, background and grading choices survive.
    private static let schemaVersion = 2
    private static let migrationKey = "skin.authorParameters.migrated.v2"

    private func migrateIfNeeded() {
        guard !defaults.bool(forKey: Self.migrationKey) else { return }
        let oldPrefix = "skin.authorParameters."
        let newPrefix = oldPrefix + "v\(Self.schemaVersion)."
        var allMigrated = true
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(oldPrefix) && !key.hasPrefix(newPrefix) {
            let rest = String(key.dropFirst(oldPrefix.count))
            guard let data = defaults.data(forKey: key) else {
                allMigrated = false
                continue
            }
            let migrated: Data?
            if rest.hasPrefix("user.zichao."),
               var saved = try? JSONDecoder().decode([String: SkinParameterValue].self, from: data) {
                // Drop the experimental pacing blob, but keep the user's
                // font, tempo, background, cinema, and LUT choices.
                for id in saved.keys where id.hasPrefix("dyn") && id != "dynPace" {
                    saved.removeValue(forKey: id)
                }
                migrated = try? JSONEncoder().encode(saved)
            } else {
                migrated = data
            }
            if let migrated {
                defaults.set(migrated, forKey: newPrefix + rest)
                defaults.removeObject(forKey: key)
            } else {
                allMigrated = false
            }
        }
        if allMigrated { defaults.set(true, forKey: Self.migrationKey) }
    }

    public func values(
        skinID: String,
        surface: SkinSurface,
        definitions: [SkinParameterDefinition]
    ) -> [String: SkinParameterValue] {
        _ = revision
        let savedValues = storedValues(skinID: skinID, surface: surface)
        return definitions.reduce(into: [:]) { result, definition in
            guard definition.surfaces.contains(surface) else { return }
            result[definition.id] = definition.resolvedValue(savedValues[definition.id])
        }
    }

    public func value(
        skinID: String,
        surface: SkinSurface,
        definition: SkinParameterDefinition
    ) -> SkinParameterValue {
        _ = revision
        guard definition.surfaces.contains(surface) else { return definition.defaultValue }
        return definition.resolvedValue(storedValues(skinID: skinID, surface: surface)[definition.id])
    }

    public func set(
        skinID: String,
        surface: SkinSurface,
        definition: SkinParameterDefinition,
        value: SkinParameterValue
    ) {
        var savedValues = storedValues(skinID: skinID, surface: surface)
        savedValues[definition.id] = definition.resolvedValue(value)
        if let data = try? JSONEncoder().encode(savedValues) {
            let key = storageKey(skinID: skinID, surface: surface)
            defaults.set(data, forKey: key)
            decoded[key] = savedValues
        }
        revision &+= 1
    }

    private func storedValues(skinID: String, surface: SkinSurface) -> [String: SkinParameterValue] {
        let key = storageKey(skinID: skinID, surface: surface)
        if let values = decoded[key] { return values }
        let values = defaults.data(forKey: key).flatMap {
            try? JSONDecoder().decode([String: SkinParameterValue].self, from: $0)
        } ?? [:]
        decoded[key] = values
        return values
    }

    private func storageKey(skinID: String, surface: SkinSurface) -> String {
        "skin.authorParameters.v\(Self.schemaVersion).\(skinID).\(surface.rawValue)"
    }
}
