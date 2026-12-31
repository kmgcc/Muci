@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciPlayer

/// design §16: the list of libraries and everything done to one.
@MainActor
final class LibraryManagerTests: XCTestCase {
    private var root: URL!
    private var bin: URL!
    private var opened: [LibraryManager] = []
    private var libraryIDs: Set<String> = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("library-manager-\(UUID().uuidString)").resolvingSymlinksInPath()
        bin = root.appendingPathComponent("Bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for manager in opened { await close(manager) }
        opened = []
        // The indexes of these libraries live outside them.
        for id in libraryIDs { try? FileManager.default.removeItem(at: LibraryDerivedData.root(libraryID: id)) }
        libraryIDs = []
        try? FileManager.default.removeItem(at: root)
    }

    private var standard: URL { root.appendingPathComponent("Standard", isDirectory: true) }

    private func manager(refusesToRecycle: Bool = false) -> LibraryManager {
        let bin = bin!
        let manager = LibraryManager(registryURL: root.appendingPathComponent("Registry.json"), legacyRegistryURL: root.appendingPathComponent("Old.json"),
                                     defaultRoots: [standard]) { url in
            if refusesToRecycle { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)"))
        }
        opened.append(manager)
        return manager
    }

    private func close(_ manager: LibraryManager) async {
        for entry in manager.libraries { libraryIDs.insert(entry.id) }
        guard let session = manager.session else { return }
        await session.quiesce()
        await session.close()
    }

    /// As if the App had quit.
    private func quit(_ manager: LibraryManager) async {
        await close(manager)
        opened.removeAll { $0 === manager }
    }

    private func made(_ manager: LibraryManager, _ name: String, _ mode: MusicLibraryMode = .managed, in parent: URL? = nil) async throws -> StoreLibrarySession {
        guard case .created(let session) = try await manager.create(mode: mode, in: parent ?? root, name: name) else {
            throw XCTSkip("\(name) was there already")
        }
        libraryIDs.insert(session.context.id.uuidString)
        return session
    }

    private func assertFails(_ expected: LibraryManagerError, _ body: () async throws -> Void, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? LibraryManagerError, expected, "\(error)", line: line)
        }
    }

    // MARK: Launch

    func testAFirstLaunchFindsNothingAndMakesTheStandardLibrary() async throws {
        let first = manager()
        guard case .noLibrary = await first.openAtLaunch() else { return XCTFail("Nothing is there yet") }
        guard case .opened = await first.createDefault() else { return XCTFail("Not made") }
        let id = try XCTUnwrap(first.session?.context.id)
        XCTAssertEqual(first.session?.context.rootURL.path, standard.path)
        XCTAssertEqual(first.session?.mode, .referenced)
        await quit(first)

        let second = manager()
        guard case .opened = await second.openAtLaunch() else { return XCTFail("Not opened again") }
        XCTAssertEqual(second.session?.context.id, id)
        await quit(second)

        // A reinstalled App has no list, and takes the one in the standard place.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Registry.json"))
        let third = manager()
        guard case .opened = await third.openAtLaunch() else { return XCTFail("Not adopted") }
        XCTAssertEqual(third.session?.context.id, id)
    }

    func testAFailedLaunchSaysSoAndRetryTakesAnother() async throws {
        let first = manager()
        let other = try await made(first, "Other").context.id
        let active = try await made(first, "Active")
        let place = active.context.rootURL
        await quit(first)
        try FileManager.default.moveItem(at: place, to: bin.appendingPathComponent("away"))
        try FileManager.default.removeItem(at: bin.appendingPathComponent("away"))

        let second = manager()
        guard case .failed(let error) = await second.openAtLaunch() else { return XCTFail("The active library is gone") }
        XCTAssertEqual(error as? LibraryManagerError, .missing(active.context.id.uuidString))
        XCTAssertNil(second.session)
        guard case .opened = await second.retry() else { return XCTFail("Another one is there") }
        XCTAssertEqual(second.session?.context.id, other)
        XCTAssertEqual(second.libraries.count, 2)
    }

    func testAnUnreadableListIsReportedAndKept() async throws {
        let list = root.appendingPathComponent("Registry.json")
        try Data("not json".utf8).write(to: list)
        let manager = manager()
        guard case .failed(let error) = await manager.openAtLaunch() else { return XCTFail("Not readable") }
        XCTAssertEqual(error as? LibraryManagerError, .registryUnreadable)
        XCTAssertEqual(try Data(contentsOf: list), Data("not json".utf8))
    }

    // MARK: Opening

    func testSwitchingClosesTheOldLibraryOnlyOnceTheNewOneIsOpen() async throws {
        let manager = manager()
        var events: [String] = []
        manager.willClose = { events.append("close") }
        manager.didOpen = { events.append("open \($0.info?.displayName ?? "")") }
        let first = try await made(manager, "A"), second = try await made(manager, "B")
        XCTAssertFalse(first.isOpen)
        XCTAssertEqual(events, ["open A", "close", "open B"])

        // A folder that is no library leaves everything as it was.
        await assertFails(.noLibrary) { try await manager.open(at: self.bin) }
        XCTAssertTrue(second.isOpen)
        let same = try await manager.open(second.context.id)
        XCTAssertTrue(same === second)
        await assertFails(.notRegistered) { try await manager.open(UUID()) }
        XCTAssertEqual(events.count, 3)

        _ = try await manager.open(first.context.id)
        XCTAssertEqual(manager.registry.activeLibraryID, first.context.id.uuidString)
    }

    func testAnAskerThatGivesUpDoesNotStopTheSwitch() async throws {
        let manager = manager()
        let first = try await made(manager, "A").context.id
        _ = try await made(manager, "B")
        let asking = Task { try await manager.open(first) }
        await Task.yield()
        asking.cancel()
        _ = try? await asking.value
        while manager.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(manager.session?.context.id, first)
        XCTAssertEqual(manager.session?.isOpen, true)
    }

    func testALibraryIsFoundByItsFolderOrTheOneAboveAndNeverMadeTwice() async throws {
        let manager = manager()
        let session = try await made(manager, "A"), id = session.context.id, place = session.context.rootURL
        guard case .existing(let info, let found) = try await manager.create(mode: .managed, in: root, name: "A", findsFreeName: false) else {
            return XCTFail("It is there")
        }
        XCTAssertEqual(info.id, id.uuidString)
        XCTAssertEqual(found.path, place.path)
        let beside = try await made(manager, "A")
        XCTAssertEqual(beside.context.rootURL.lastPathComponent, place.lastPathComponent + " 2")
        await assertFails(.emptyName) { _ = try await manager.create(mode: .managed, in: self.root, name: "  ") }
    }

    func testACopyAsksWhichItIs() async throws {
        let manager = manager()
        let session = try await made(manager, "A"), id = session.context.id, place = session.context.rootURL
        _ = try await made(manager, "B")
        let copy = root.appendingPathComponent("Copy", isDirectory: true)
        try FileManager.default.copyItem(at: place, to: copy)
        do {
            try await manager.open(at: copy)
            XCTFail("A copy needs an answer")
        } catch LibraryManagerError.copy(let at, let original) {
            XCTAssertEqual(at.path, copy.path)
            XCTAssertEqual(original.path, place.path)
        }
        let new = try await manager.openCopyAsNew(at: copy)
        libraryIDs.insert(new.context.id.uuidString)
        XCTAssertNotEqual(new.context.id, id)
        XCTAssertEqual(manager.libraries.count, 3)
        let original = try await manager.open(id)
        XCTAssertEqual(original.context.rootURL.path, place.path)
    }

    // MARK: Changing

    func testTheChoiceOfALibraryThatBeganInTheCloudIsKept() async throws {
        let first = manager()
        let session = try await made(first, "Cloud", .undecided), id = session.context.id
        XCTAssertEqual(session.mode, .undecided)
        await quit(first)

        let second = manager()
        guard case .opened = await second.openAtLaunch() else { return XCTFail("Not opened") }
        XCTAssertEqual(second.session?.mode, .undecided)
        try await second.session?.chooseMode(.referenced)
        XCTAssertEqual(second.session?.mode, .referenced)
        XCTAssertEqual(second.libraries.first { $0.uuid == id }?.libraryMode, .referenced)
    }

    func testRenameReachesOpenAndClosedLibraries() async throws {
        let manager = manager()
        let closed = try await made(manager, "A"), open = try await made(manager, "B")
        try await manager.rename(closed.context.id, to: " First ")
        try await manager.rename(open.context.id, to: "Second")
        XCTAssertEqual(Set(manager.libraries.map(\.displayName)), ["First", "Second"])
        XCTAssertEqual(open.info?.displayName, "Second")
        let again = try await manager.open(closed.context.id)
        XCTAssertEqual(again.info?.displayName, "First")
        await assertFails(.emptyName) { try await manager.rename(closed.context.id, to: " ") }
    }

    func testRelocationMovesTheFolderAndOpensItThere() async throws {
        let manager = manager()
        let session = try await made(manager, "A"), id = session.context.id, old = session.context.rootURL
        try await session.write { _ = try await $0.createPlaylist(name: "Kept") }
        let parent = root.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let moved = try await manager.relocate(id, to: parent)
        XCTAssertFalse(moved.leftCopy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(moved.root.path, parent.appendingPathComponent(old.lastPathComponent).path)
        XCTAssertEqual(manager.session?.context.rootURL.path, moved.root.path)
        let names = try await manager.session?.read { try $0.playlistRecords().value.map(\.name) }
        XCTAssertEqual(names, ["Kept"])

        // Something else has the name: nothing moves.
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        await assertFails(.occupied(old.path)) { _ = try await manager.relocate(id, to: self.root) }
        XCTAssertEqual(manager.session?.isOpen, true)
    }

    func testRemovalRecyclesTheFolderAndOpensTheNext() async throws {
        let manager = manager()
        let other = try await made(manager, "Songs here", .referenced)
        let next = try await made(manager, "Next"), gone = try await made(manager, "Gone")
        _ = try await manager.open(other.context.id)
        _ = try await manager.open(gone.context.id)
        let derived = LibraryDerivedData.root(libraryID: gone.context.id.uuidString)
        try await manager.remove(gone.context.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.context.rootURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: derived.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: bin.path).count, 1)
        // One of the same kind before one used later.
        XCTAssertEqual(manager.session?.context.id, next.context.id)

        // Not the open one: what is open stays.
        try await manager.remove(other.context.id)
        XCTAssertEqual(manager.session?.context.id, next.context.id)
        // The last one is followed by a new standard library.
        try await manager.remove(next.context.id)
        XCTAssertEqual(manager.session?.context.rootURL.path, standard.path)
        XCTAssertEqual(manager.libraries.count, 1)
    }

    func testALibraryThatCannotBeRecycledStaysOpen() async throws {
        let manager = manager(refusesToRecycle: true)
        let id = try await made(manager, "A").context.id
        do {
            try await manager.remove(id)
            XCTFail("Nothing was recycled")
        } catch LibraryManagerError.notRecycled {}
        XCTAssertEqual(manager.session?.context.id, id)
        XCTAssertEqual(manager.session?.isOpen, true)
        XCTAssertEqual(manager.libraries.count, 1)
    }

    func testFinderMovesAreFollowedAndTrashedLibrariesDropped() async throws {
        let manager = manager()
        let open = try await made(manager, "A"), id = open.context.id
        let place = root.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.moveItem(at: open.context.rootURL, to: place)
        await manager.reconcile()
        XCTAssertEqual(manager.session?.context.id, id)
        XCTAssertEqual(manager.session?.context.rootURL.path, place.path)
        XCTAssertEqual(manager.library(id)?.path, place.path)

        let second = try await made(manager, "B")
        let trash = root.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: second.context.rootURL, to: trash.appendingPathComponent("B"))
        await manager.reconcile()
        XCTAssertEqual(manager.libraries.map(\.id), [id.uuidString])
        XCTAssertEqual(manager.session?.context.id, id)
    }

    /// Damaged while the App was away: the launch says so and names the
    /// backup; taking it opens the library again.
    func testADamagedLibraryComesBackFromItsBackup() async throws {
        let first = manager()
        let session = try await made(first, "A"), id = session.context.id, place = session.context.rootURL
        _ = try await session.write { try await $0.createPlaylist(name: "Before") }
        _ = try await session.read { try $0.createBackup(named: "point") }
        _ = try await session.write { try await $0.createPlaylist(name: "Later") }
        await quit(first)
        for name in ["Library.sqlite", "Library.sqlite-wal"] where FileManager.default.fileExists(atPath: place.appendingPathComponent(name).path) {
            try Data(repeating: 0xA5, count: 100_000).write(to: place.appendingPathComponent(name))
        }

        let second = manager()
        guard case .failed(let error) = await second.openAtLaunch() else { return XCTFail("The file is broken") }
        guard case .damaged? = error as? LibraryManagerError else { return XCTFail("\(error)") }
        let damaged = try XCTUnwrap(second.damaged)
        XCTAssertEqual(damaged.id, id)
        XCTAssertEqual(damaged.backup?.name, "point")
        try await second.recoverDamaged(damaged)
        XCTAssertNil(second.damaged)
        XCTAssertEqual(second.session?.context.id, id)
        let names = try await XCTUnwrap(second.session).read { try $0.playlistRecords().value.map(\.name) }
        XCTAssertEqual(names, ["Before"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: place.appendingPathComponent("Damaged").path))
    }

    /// Told once; idle work waits until there is room again.
    func testNoRoomAndDamageAreToldOnce() async throws {
        let session = try await made(manager(), "A")
        var told: [StoreLibrarySession.StorageProblem?] = []
        session.onStorageProblem = { told.append($0) }
        for _ in 0..<2 {
            do { try await session.write { _ in throw CocoaError(.fileWriteOutOfSpace) } } catch {}
        }
        XCTAssertEqual(told, [.noSpace])
        do { _ = try await session.read { _ -> Int in throw LibraryStoreError.damaged } } catch {}
        do { try await session.write { _ in throw CocoaError(.fileWriteOutOfSpace) } } catch {}
        XCTAssertEqual(told, [.noSpace, .damaged])
    }

    func testRestoringABackupKeepsTheStateBeforeIt() async throws {
        let manager = manager()
        let id = try await made(manager, "A").context.id
        func names() async throws -> [String] { try await XCTUnwrap(manager.session).read { try $0.playlistRecords().value.map(\.name) } }
        try await manager.session?.write { _ = try await $0.createPlaylist(name: "Before") }
        try await manager.session?.read { _ = try $0.createBackup(named: "point") }
        try await manager.session?.write { _ = try await $0.createPlaylist(name: "Later") }
        let forced = try await manager.restore(id, backup: "point")
        var now = try await names()
        XCTAssertEqual(now, ["Before"])
        let back = try XCTUnwrap(forced?.name)
        _ = try await manager.restore(id, backup: back)
        now = try await names()
        XCTAssertEqual(Set(now), ["Before", "Later"])
        do {
            _ = try await manager.restore(id, backup: "none")
            XCTFail("There is no such backup")
        } catch {}
        XCTAssertEqual(manager.session?.isOpen, true)
    }
}
