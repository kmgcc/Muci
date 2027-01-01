import Foundation
import MuciModels
import MuciPlayer
import Observation

@MainActor
@Observable
final class LibrarySetupViewModel {
    enum Step: Equatable {
        /// The name, the place and the sources added so far.
        case library
        /// Without servers: how local files are kept, asked before the rest.
        case storage
        /// What one source needs, then back to the library.
        case music
        case server
    }

    enum Presentation: Equatable {
        case none
        case setup(MusicLibraryMode)
        case reconnectRequired(libraryID: UUID, mode: MusicLibraryMode)
    }

    struct ExistingLibrary: Equatable {
        let root: URL
        let mode: MusicLibraryMode?
    }

    enum Operation: Equatable {
        case idle
        case working
        case failed(String)
    }

    private(set) var presentation: Presentation = .none
    private(set) var operation: Operation = .idle
    /// Servers are among the sources to choose from. Without them the steps
    /// are the storage, the music and the place, in this order.
    let offersServers: Bool
    var step: Step
    /// Local files are among the sources, with or without any chosen yet.
    private(set) var hasLocalFiles = false
    /// Signed in to, and in memory only until the library is made.
    private(set) var servers: [PendingServer] = []
    private(set) var serverDraft: ServerDraft?
    /// How local files are kept, once they are among the sources.
    var mode: MusicLibraryMode
    var displayName = "音乐资料库"
    /// Chosen storage parent; first-run setup fills in the default location.
    /// Nil means the user has not selected a destination yet;
    /// `effectiveStorageParentURL` is only a picker browsing location and must
    /// never be passed to the creation service.
    var storageParentURL: URL?
    var hasSources: Bool { hasLocalFiles || !servers.isEmpty }
    var libraryMode: MusicLibraryMode { hasLocalFiles ? mode : .undecided }
    var isStorageLocationExplicitlyChosen: Bool { storageParentURL != nil }
    /// The chosen folder is a library already.
    private(set) var existingLibrary: ExistingLibrary?
    var selectedMusicURLs: [URL] = [] {
        didSet {
            rebuildInitialImportSelection()
        }
    }
    private(set) var playlistSourceEntries: [LibraryImportSourceEntry] = []
    private(set) var initialImportSelection: LibraryInitialImportSelection?
    private var operationGeneration: UInt64 = 0

    /// Default storage parent for a newly created library.
    ///
    /// The storage location is independent from the selected source folders.
    /// Falling back to the first source would put the library inside a user's
    /// music folder and, worse, make the result depend on selection order.
    var defaultStorageParentURL: URL {
        LibraryLocationStore.defaultLibraryRootURL
            .deletingLastPathComponent()
            .standardizedFileURL
    }

    /// The initial browsing location for the storage picker. Creation still
    /// requires `storageParentURL` to be explicitly set by the user.
    var effectiveStorageParentURL: URL {
        (storageParentURL ?? defaultStorageParentURL).standardizedFileURL
    }

    // MARK: Steps

    private var firstStep: Step { offersServers ? .library : .storage }

    var previousStep: Step? {
        switch step {
        case .storage: nil
        case .library: offersServers ? nil : .music
        case .music: offersServers ? .library : .storage
        case .server: .library
        }
    }

    // MARK: Sources

    func choose(_ type: MusicSourceType) {
        operation = .idle
        if type.isLocalFiles {
            step = .music
        } else {
            serverDraft = ServerDraft(pluginID: type.id)
            step = .server
        }
    }

    func acceptLocalFiles() {
        hasLocalFiles = true
        step = .library
    }

    func accept(_ server: PendingServer) {
        servers.append(server)
        serverDraft = nil
        operation = .idle
        step = .library
    }

    func removeLocalFiles() {
        hasLocalFiles = false
        playlistSourceEntries = []
        selectedMusicURLs = []
    }

    func removeServer(_ id: String) { servers.removeAll { $0.id == id } }

    /// Passwords go with it.
    private func forgetSources() {
        step = firstStep
        hasLocalFiles = false
        servers = []
        serverDraft = nil
    }

    func addMusicURLs(_ urls: [URL]) {
        var existing = Set(selectedMusicURLs.map { $0.standardizedFileURL.path })
        var appended = selectedMusicURLs
        for url in urls {
            let key = url.standardizedFileURL.path
            guard existing.insert(key).inserted else { continue }
            appended.append(url)
        }
        playlistSourceEntries = []
        selectedMusicURLs = appended
    }

    func removeMusicURL(_ url: URL) {
        let key = url.standardizedFileURL.path
        playlistSourceEntries = []
        selectedMusicURLs = selectedMusicURLs.filter { $0.standardizedFileURL.path != key }
    }

    func setPlaylistSourceEntries(_ entries: [LibraryImportSourceEntry]) {
        playlistSourceEntries = entries
        rebuildInitialImportSelection()
    }

    func clearPlaylistSourceEntries() {
        playlistSourceEntries = []
        rebuildInitialImportSelection()
    }

    init(mode: MusicLibraryMode = .referenced, offersServers: Bool = MusicServers.areOffered) {
        self.mode = mode
        self.offersServers = offersServers
        step = offersServers ? .library : .storage
    }

    func present(_ presentation: Presentation, storageParentURL: URL? = nil) {
        operationGeneration &+= 1
        self.presentation = presentation
        operation = .idle
        if case .setup(let mode) = presentation {
            self.mode = mode
            forgetSources()
            displayName = "音乐资料库"
            existingLibrary = nil
            playlistSourceEntries = []
            selectedMusicURLs = []
            self.storageParentURL = storageParentURL
        }
    }

    func dismiss() {
        operationGeneration &+= 1
        presentation = .none
        operation = .idle
        existingLibrary = nil
        selectedMusicURLs = []
        playlistSourceEntries = []
        storageParentURL = nil
        forgetSources()
    }

    @discardableResult
    func beginOperation() -> UInt64 {
        operationGeneration &+= 1
        existingLibrary = nil
        operation = .working
        return operationGeneration
    }
    func isCurrentOperation(_ generation: UInt64) -> Bool {
        operationGeneration == generation
    }
    func finishOperation() {
        operation = .idle
    }
    func fail(_ message: String) {
        operation = .failed(message)
    }
    /// Clears a failed attempt once the server fields are edited.
    func clearFailure() {
        guard case .failed = operation else { return }
        operation = .idle
    }
    func showExistingLibrary(_ library: ExistingLibrary) {
        existingLibrary = library
        operation = .idle
    }
    func returnFromExistingLibrary() {
        existingLibrary = nil
        storageParentURL = nil
        operation = .idle
    }
    func completeAndDismiss() {
        operationGeneration &+= 1
        operation = .idle
        presentation = .none
        existingLibrary = nil
        selectedMusicURLs = []
        storageParentURL = nil
        playlistSourceEntries = []
        initialImportSelection?.release()
        initialImportSelection = nil
        forgetSources()
    }

    private func rebuildInitialImportSelection() {
        initialImportSelection?.release()
        initialImportSelection = selectedMusicURLs.isEmpty
            ? nil
            : LibraryInitialImportSelection(
                urls: selectedMusicURLs,
                playlistSourceEntries: playlistSourceEntries
            )
    }
}
