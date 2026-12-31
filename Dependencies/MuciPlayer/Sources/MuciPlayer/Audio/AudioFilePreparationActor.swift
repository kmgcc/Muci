//
//  AudioFilePreparationActor.swift
//  myPlayer2
//
//  Off-main audio file preparation for the playback start path.
//  Moves bookmark resolution, AVAudioFile(forReading:), and format/duration
//  extraction out of the MainActor so the real audio start path does no
//  synchronous disk I/O on the main thread.
//

import AVFoundation
import Foundation
import MuciAudio
import MuciFoundation
import MuciModels
import PluginKit

/// Sendable value snapshot captured cheaply on MainActor from a `Track`.
///
/// `Track` is a MainActor class; its stored properties cannot be read off-main. This snapshot carries the
/// unified locator inputs needed by `LocalAudioResourceResolver`. Only this
/// value (never the `Track`) crosses into
/// `AudioFilePreparationActor`.
struct AudioPrepRequest: Sendable {
    let trackID: UUID
    let locator: TrackMediaLocator
    let libraryPaths: LibraryPaths
    let authorizedSourceRoots: [UUID: AuthorizedSourceRoot]
    let titleForLog: String
    var mediaSelection: AudioMediaSelection? = nil
    /// The library's song the audio belongs to, when `trackID` stands for
    /// several of one recording.
    var versionID: UUID? = nil
    var streamQuality: StreamQuality = .original
    var durationHint: Double = 0
}

/// Result of off-main audio file preparation.
///
/// Decoder resources are prepared here and consumed on the renderer's serial
/// queue. Adjacent program ranges may retain the same physical decoder. The
/// preparation actor inspects immutable descriptors and creates range wrappers.
///
/// The resource's lease retains file access through prefetch and playback.
/// Discard, cancellation, replacement and stop release that lease explicitly.
struct PreparedAudioResource: @unchecked Sendable {
    let trackID: UUID
    let file: AudioDecoderResource
    /// The song's file; `nil` while a server is still sending it.
    let resolvedURL: URL?
    let lease: SecurityScopedResourceLease
    let refreshedLocator: TrackMediaLocator?
    let newAvailability: TrackAvailability
    let sampleRate: Double
    let frameLength: AVAudioFramePosition
    let duration: Double
    /// AAC encoder priming/padding metadata (nil when it could not be read).
    /// Consumed only by the gapless-append path to skip the encoder's
    /// leading/trailing silence at an AAC→AAC boundary; never used for
    /// single-track playback or for non-AAC files.
    let aacGaplessInfo: AACGaplessInfo?
    /// As in the request that opened it.
    var versionID: UUID? = nil
    /// Only override the library metadata when playback asked for a conversion.
    var streamProperties: TrackAudioProperties? {
        guard file.remote?.isOriginal == false else { return nil }
        return file.info.audioProperties
    }

    /// Servers that were asked before and did not answer.
    var silentSources: [SourceInstanceID] = []
}

/// Prepares audio files off the MainActor. Each `prepare(_:)` call is an
/// independent unit of work; a failure throws and never blocks other prepares.
actor AudioFilePreparationActor {
    private final class CachedDecoder {
        weak var resource: AudioDecoderResource?
        init(_ resource: AudioDecoderResource) { self.resource = resource }
    }
    private var programDecoders: [String: CachedDecoder] = [:]

    private func openDecoder(_ url: URL, selection: AudioMediaSelection?) throws -> AudioDecoderResource {
        guard let selection else { return try AudioDecoderFactory.open(url) }
        let fingerprint = try ReferencedFileIdentityProvider().fingerprint(for: url)
        let key = "\(url.standardizedFileURL.path)|\(fingerprint.fileSize)|\(fingerprint.modifiedAt)|\(selection.area ?? -1)"
        programDecoders = programDecoders.filter { $0.value.resource != nil }
        if let resource = programDecoders[key]?.resource { return try resource.selecting(selection) }
        // Selection is applied after opening the physical program so adjacent
        // tracks can retain its conversion history.
        let physicalSelection = selection.kind == .sacd ? selection : nil
        let resource = try AudioDecoderFactory.openPhysical(url, selection: physicalSelection)
        programDecoders[key] = CachedDecoder(resource)
        return try resource.selecting(selection)
    }

    private let bookmarkResolver: any BookmarkResolving
    private let requiresSecurityScope: Bool
    private let remoteSources: (any RemoteAudioLocating)?

    init(
        bookmarkResolver: any BookmarkResolving = SystemBookmarkResolver(),
        requiresSecurityScope: Bool = false,
        remoteSources: (any RemoteAudioLocating)? = nil
    ) {
        self.remoteSources = remoteSources
        self.bookmarkResolver = bookmarkResolver
        self.requiresSecurityScope = requiresSecurityScope
    }

    enum PrepError: Error {
        /// File does not exist / bookmark empty / security scope refused.
        case missingFile
        /// Bookmark data could not be resolved to a URL.
        case bookmarkUnresolved
        case permissionDenied
        case volumeUnavailable
        case notDownloaded
        /// The file resolved but AVAudioFile could not open it.
        case openFailed(underlying: Error)
        /// The prepare was cancelled (superseded by a newer play request).
        case cancelled
    }

    /// How long a server may take while there is another version to play.
    static let patience: Duration = .seconds(10)

    /// The first of `requests` that opens; each is tried once.
    nonisolated func prepare(firstOf requests: [AudioPrepRequest], patience: Duration = AudioFilePreparationActor.patience) async throws -> PreparedAudioResource {
        var failure: any Error = PrepError.missingFile, silent: [SourceInstanceID] = []
        for (index, request) in requests.enumerated() {
            do {
                let isLast = index == requests.count - 1
                var resource = try await isLast || !request.locator.isRemote ? prepare(request) : prepare(request, within: patience)
                resource.versionID = request.versionID
                resource.silentSources = silent
                return resource
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                if case PrepError.cancelled = error { throw error }
                // A server that is away says more than a file that is gone.
                if index == 0 || (error as? RemoteAudioError)?.concernsSource == true { failure = error }
                if case .remote(let song) = request.locator, (error as? RemoteAudioError)?.concernsSource == true { silent.append(song.source) }
                if index < requests.count - 1 { Log.info("[AudioPrepare] trying another version: \(error)", category: .audio) }
            }
        }
        throw failure
    }

    private nonisolated func prepare(_ request: AudioPrepRequest, within limit: Duration) async throws -> PreparedAudioResource {
        let opening = Task { try await prepare(request) }
        let timer = Task {
            try await Task.sleep(for: limit)
            opening.cancel()
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            do { return try await opening.value } catch is CancellationError {
                try Task.checkCancellation()
                throw RemoteAudioError.unreachable
            }
        } onCancel: { opening.cancel() }
    }

    /// Resolve the file URL off-main, open the audio file, and extract format
    /// and duration. Throws `PrepError` on any failure.
    ///
    /// `FirstUseHitchDiagnostics` is `nonisolated` and thread-safe (NSLock-
    /// guarded state + concurrency-safe `OSSignposter`), so its signposts are
    /// safe to emit from this actor's executor (off-main).
    ///
    /// The actor opens local files one after another. A song on a server is
    /// opened outside it, because waiting for the network here would hold up
    /// every local song asked for afterwards.
    nonisolated func prepare(_ request: AudioPrepRequest) async throws -> PreparedAudioResource {
        guard case .remote(let song) = request.locator else { return try await prepareLocal(request) }
        guard let remoteSources else { throw RemoteAudioError.noSource }
        return try await RemoteAudioOpener.open(song, from: remoteSources, trackID: request.trackID,
                                                quality: request.streamQuality, durationHint: request.durationHint)
    }

    private func prepareLocal(_ request: AudioPrepRequest) async throws -> PreparedAudioResource {
        let prepToken = FirstUseHitchDiagnostics.begin(
            "AudioPrepare",
            detail: "track=\(request.trackID.uuidString.prefix(8))"
        )
        defer { FirstUseHitchDiagnostics.end(prepToken) }

        if Task.isCancelled { throw PrepError.cancelled }

        // 1. Resolve every usable (possibly security-scoped) URL. A referenced
        // duplicate can put a metadata-readable but codec-incompatible copy
        // first; playback must then fall back to the original location.
        var resolutions = try resolveURLs(request)

        // If cancelled after starting security-scoped access but before opening
        // the file, release every access so it does not leak.
        if Task.isCancelled {
            resolutions.forEach { $0.lease.release() }
            throw PrepError.cancelled
        }

        // 2. Open the first playable file + extract format/duration. Resolver
        // failures (missing/permission) are handled before this loop; an
        // AVAudioFile failure is local to one physical location and should not
        // discard the remaining fallbacks.
        var file: AudioDecoderResource?
        var selectedResolution: Resolution?
        var lastOpenError: Error?
        while !resolutions.isEmpty {
            let resolution = resolutions.removeFirst()
            if Task.isCancelled {
                resolution.lease.release()
                resolutions.forEach { $0.lease.release() }
                throw PrepError.cancelled
            }

            let openToken = FirstUseHitchDiagnostics.begin(
                "AVAudioFile.open",
                detail: "track=\(request.trackID.uuidString.prefix(8))"
            )
            do {
                file = try openDecoder(resolution.url, selection: resolution.refreshedLocator?.referencedFile?.primaryAudioProperties?.mediaSelection ?? request.mediaSelection)
                FirstUseHitchDiagnostics.end(openToken)
                selectedResolution = resolution
                break
            } catch {
                FirstUseHitchDiagnostics.end(openToken)
                lastOpenError = error
                resolution.lease.release()
            }
        }

        guard let file, let resolution = selectedResolution else {
            resolutions.forEach { $0.lease.release() }
            throw PrepError.openFailed(
                underlying: lastOpenError ?? NSError(
                    domain: "AudioFilePreparation",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "No playable audio location"]
                )
            )
        }

        // The selected resource owns the only lease needed by the caller; all
        // later fallback candidates are released now that opening succeeded.
        resolutions.forEach { $0.lease.release() }

        let sampleRate = file.sampleRate
        let frameLength = file.length
        let duration = sampleRate > 0 ? Double(frameLength) / sampleRate : 0

        // Read AAC gapless metadata off-main here (cheap property reads on a
        // separate AudioToolbox handle). Carried on the resource and used only by
        // the gapless-append path; resilient (nil on any failure).
        let aacGaplessInfo = request.mediaSelection == nil ? AACGaplessMetadata.read(url: resolution.url) : nil

        return PreparedAudioResource(
            trackID: request.trackID,
            file: file,
            resolvedURL: resolution.url,
            lease: resolution.lease,
            refreshedLocator: resolution.refreshedLocator,
            newAvailability: resolution.newAvailability,
            sampleRate: sampleRate,
            frameLength: frameLength,
            duration: duration,
            aacGaplessInfo: aacGaplessInfo
        )
    }

    /// Opens a candidate and validates the format before handing it to the
    /// playback graph. AVAudioFile can construct a zero-frame resource for a
    /// damaged container; treating that as a failed candidate lets the caller
    /// try the next physical copy without retaining an unusable file.
    // MARK: - Resolution (mirrors Track.resolveFileURL semantics, off-main)

    private struct Resolution {
        let url: URL
        let lease: SecurityScopedResourceLease
        let refreshedLocator: TrackMediaLocator?
        let newAvailability: TrackAvailability
    }

    private func resolveURLs(_ request: AudioPrepRequest) throws -> [Resolution] {
        let resolveToken = FirstUseHitchDiagnostics.begin(
            "bookmark.resolve",
            detail: "track=\(request.trackID.uuidString.prefix(8))"
        )
        defer { FirstUseHitchDiagnostics.end(resolveToken) }

        let resolver = LocalAudioResourceResolver(
            paths: request.libraryPaths,
            authorizedSourceRoots: request.authorizedSourceRoots,
            bookmarkResolver: bookmarkResolver,
            requiresSecurityScope: requiresSecurityScope
        )
        do {
            return try resolver.resolveCandidates(request.locator).map { result in
                Resolution(
                    url: result.url,
                    lease: result.lease,
                    refreshedLocator: result.refreshedLocator,
                    newAvailability: result.availability
                )
            }
        } catch LocalAudioResolutionError.bookmarkUnresolved {
            throw PrepError.bookmarkUnresolved
        } catch LocalAudioResolutionError.permissionDenied {
            throw PrepError.permissionDenied
        } catch LocalAudioResolutionError.volumeUnavailable {
            throw PrepError.volumeUnavailable
        } catch LocalAudioResolutionError.notDownloaded {
            throw PrepError.notDownloaded
        } catch {
            throw PrepError.missingFile
        }
    }
}
