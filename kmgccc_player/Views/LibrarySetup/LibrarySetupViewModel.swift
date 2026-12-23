import Foundation
import Observation

@MainActor
@Observable
final class LibrarySetupViewModel {
    enum Step: Equatable {
        case storage
        case music
        case location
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
    var step: Step = .storage
    var mode: MusicLibraryMode
    var displayName = "音乐资料库"
    /// Chosen storage parent; first-run setup fills in the default location.
    /// Nil means the user has not selected a destination yet;
    /// `effectiveStorageParentURL` is only a picker browsing location and must
    /// never be passed to the creation service.
    var storageParentURL: URL?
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

    init(mode: MusicLibraryMode = .referenced) {
        self.mode = mode
    }

    func present(_ presentation: Presentation, storageParentURL: URL? = nil) {
        operationGeneration &+= 1
        self.presentation = presentation
        operation = .idle
        if case .setup(let mode) = presentation {
            self.mode = mode
            step = .storage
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
