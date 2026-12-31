import Foundation
import MuciLibraryStore

// muci-library: development entry for Library V2 (implementation plan, phase 3).
//   create <library> <name> <managed|referenced>
//   import <library> <source> [--batch N] [--reads N] [--virtual COUNT]
//   migrate <v1 library> <target .muci-migrating>   (env MIGRATE_GLOBAL, MIGRATE_OVERRIDES, MIGRATE_COMMIT_REGISTRY)
//   sortcheck|bench|thumbs|areas|backup|check <library>
//   mkbackup <library> <name> | bump <library> <n> | restore-child <library> <backup> | scale <src> <dst> <factor>
let arguments = CommandLine.arguments
switch arguments.count > 1 ? arguments[1] : "" {
case "create":
    guard arguments.count >= 5 else { print("usage: muci-library create <library-dir> <name> <managed|referenced>"); exit(2) }
    let created = try LibraryStore.create(at: URL(fileURLWithPath: arguments[2]), name: arguments[3], mode: arguments[4])
    let info = try created.libraryInfo()
    try created.close()
    print("\(info.id) \(info.instanceID)")
case "import": try await runImport(Array(arguments.dropFirst()))
case "migrate": runMigrate(Array(arguments.dropFirst()))
case "assess": runAssess(Array(arguments.dropFirst()))
case "": print("usage: muci-library create|import|migrate|sortcheck|bench|thumbs|areas|backup|check|mkbackup|bump|restore-child|scale …"); exit(2)
default: try await runQuery(arguments)
}
