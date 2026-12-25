import Foundation

// What one imported file becomes (design §9.5): the app reads tags, splits
// programs and videos, decodes NCM; the package identifies, places and
// commits. One `ImportedMedia` is one physical file with one or more tracks.

/// Technical properties of the physical file.
public struct ImportedAudio: Sendable, Equatable {
    public var format: String?
    public var codec: String?
    public var bitrateKbps: Int?
    public var sampleRate: Double?
    public var bitDepth: Int?
    public var channels: Int?
    public var decodedSampleRate: Double?
    public var isLossless: Bool?

    public init(format: String? = nil, codec: String? = nil, bitrateKbps: Int? = nil, sampleRate: Double? = nil, bitDepth: Int? = nil,
                channels: Int? = nil, decodedSampleRate: Double? = nil, isLossless: Bool? = nil) {
        self.format = format
        self.codec = codec
        self.bitrateKbps = bitrateKbps
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.decodedSampleRate = decodedSampleRate
        self.isLossless = isLossless
    }
}

/// A file as `stat` sees it: identity and size, no content read.
public struct ImportFileStat: Sendable, Equatable {
    public var volumeUUID: String?
    public var fileID: Int64
    public var size: Int64
    public var mtimeNs: Int64

    public static func of(_ url: URL) -> ImportFileStat? {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return ImportFileStat(volumeUUID: volume, fileID: Int64(bitPattern: UInt64(info.st_ino)), size: Int64(info.st_size),
                              mtimeNs: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
    }
}

/// An in-place file. For audio made from another file (an NCM conversion,
/// a movie's sound) the source path names the original, and the bookmark
/// and last known path name the file that plays, as the migration writes.
public struct ImportedLocation: Sendable, Equatable {
    public var sourceID: String?
    public var relativePath: String?
    public var bookmark: Data?
    public var path: String
    public var stat: ImportFileStat
    /// v1 `ReferencedVideoSource` JSON.
    public var videoSource: String?

    public init(sourceID: String?, relativePath: String?, bookmark: Data?, path: String, stat: ImportFileStat, videoSource: String? = nil) {
        self.sourceID = sourceID
        self.relativePath = relativePath
        self.bookmark = bookmark
        self.path = path
        self.stat = stat
        self.videoSource = videoSource
    }
}

/// A managed copy already in `Media/`, waiting for its rows.
public struct PlacedMedia: Sendable {
    public struct File: Sendable, Equatable {
        public var managedPath: String
        public var stat: ImportFileStat
        public var digest: String?
    }
    public let operationID: String
    public let assetID: String
    public let main: File
    /// By role: `wvc`, `cue`.
    public let companions: [String: File]
}

public struct ImportedCompanion: Sendable, Equatable {
    public var role: String
    public var location: ImportedLocation

    public init(role: String, location: ImportedLocation) {
        self.role = role
        self.location = location
    }
}

public enum ImportedPlacement: Sendable {
    case managed(PlacedMedia)
    case referenced(ImportedLocation, companions: [ImportedCompanion])
    /// More segments of a program the library already has.
    case existing(assetID: String)
}

public struct ImportedValue: Sendable, Equatable {
    public var field: MetadataField
    public var value: FieldValue
    public var source: ValueSource

    public init(_ field: MetadataField, _ value: FieldValue, _ source: ValueSource) {
        self.field = field
        self.value = value
        self.source = source
    }
}

/// Artwork whose file is already in `Artwork/`, its row not yet written.
public struct StagedArtwork: Sendable, Equatable {
    public var hash: String
    public var ext: String
    public var byteSize: Int64
    public var width: Int?
    public var height: Int?
}

public struct ImportedSegment: Sendable, Equatable {
    public var index: Int
    public var start: Int64
    public var length: Int64
    public var timescale: Int64
    public var area: Int?

    public init(index: Int, start: Int64, length: Int64, timescale: Int64, area: Int? = nil) {
        self.index = index
        self.start = start
        self.length = length
        self.timescale = timescale
        self.area = area
    }
}

public struct ImportedTrack: Sendable {
    public struct Motion: Sendable {
        public var variant: String
        public var hash: String
        public var durationMs: Int64?
        public init(variant: String, hash: String, durationMs: Int64?) {
            self.variant = variant
            self.hash = hash
            self.durationMs = durationMs
        }
    }

    public var id: String
    public var segment: ImportedSegment?
    public var durationMs: Int64
    public var values: [ImportedValue]
    /// The artists one by one, when the file names them apart (NCM).
    public var credits: [String]?
    public var artwork: StagedArtwork?
    public var artworkSource: ValueSource?
    public var lyrics: String?
    public var lyricsFormat: LyricsFormat
    public var lyricsSource: ValueSource?
    public var motion: [Motion]
    public var motionSource: ValueSource?
    public var externalIDs: [String: String]

    public init(id: String = UUID().uuidString, segment: ImportedSegment? = nil, durationMs: Int64, values: [ImportedValue],
                credits: [String]? = nil) {
        self.id = id
        self.segment = segment
        self.durationMs = durationMs
        self.values = values
        self.credits = credits
        lyricsFormat = .ttml
        motion = []
        externalIDs = [:]
    }
}

/// The NCM file the audio was made from.
public struct ImportedConversion: Sendable {
    public var id: String
    public var sourcePath: String
    public var sourceStat: ImportFileStat
    /// v1 `NCMConversionAssociation` JSON.
    public var payload: String?
    /// The `ncm_output` operation to confirm, when the output is in place.
    public var operationID: String?

    public init(id: String = UUID().uuidString, sourcePath: String, sourceStat: ImportFileStat, payload: String? = nil, operationID: String? = nil) {
        self.id = id
        self.sourcePath = sourcePath
        self.sourceStat = sourceStat
        self.payload = payload
        self.operationID = operationID
    }
}

public struct ImportedMedia: Sendable {
    public var placement: ImportedPlacement
    public var originalFileName: String
    public var audio: ImportedAudio
    /// The chosen SACD area and CUE sheet (`media_asset.segment_preferences`).
    public var preferredArea: Int?
    public var preferredCue: String?
    public var tracks: [ImportedTrack]
    /// Managed copies: where the copied file was, for a later re-import.
    public var origin: (path: String, stat: ImportFileStat)?
    public var conversion: ImportedConversion?
    /// Tracks these ones stand for: the user approved splitting a whole-file
    /// track into segments, or new segment bounds.
    public var replaces: [String]

    public init(placement: ImportedPlacement, originalFileName: String, audio: ImportedAudio, tracks: [ImportedTrack],
                origin: (path: String, stat: ImportFileStat)? = nil, conversion: ImportedConversion? = nil) {
        self.placement = placement
        self.originalFileName = originalFileName
        self.audio = audio
        self.tracks = tracks
        self.origin = origin
        self.conversion = conversion
        replaces = []
    }
}

/// A file the library already has: its tracks count as imported (they join
/// the destination playlist) and the file's place is recorded.
public struct ImportReuse: Sendable {
    public var assetID: String
    public var trackIDs: [String]
    /// The place it was found at; a byte-identical copy becomes another
    /// location of the same media.
    public var location: ImportedLocation?

    public init(assetID: String, trackIDs: [String], location: ImportedLocation? = nil) {
        self.assetID = assetID
        self.trackIDs = trackIDs
        self.location = location
    }
}

/// What preparing one file came to.
public enum PreparedImport: Sendable {
    case media(ImportedMedia)
    case reuse(ImportReuse)
    /// The file's known tracks stay as they are and join the destination;
    /// new segments of the same file are added to them.
    case extend(ImportedMedia, reuse: ImportReuse)
    /// Nothing to do, with the reason kept in the job ("ignored").
    case skipped(String)
    case failed(String)
}

/// Where imported tracks go and how the import behaves.
public struct ImportDestination: Sendable {
    /// A source, or one folder of it.
    public struct Folder: Sendable, Hashable {
        public var sourceID: String
        public var path: String
        public init(sourceID: String, path: String = "") {
            self.sourceID = sourceID
            self.path = path
        }
    }

    public var playlistID: String?
    /// Folders the user put on the playlist: it follows them from now on.
    public var boundFolders: [Folder]
    /// The user chose these files: earlier removals are forgotten. A source
    /// scan leaves them removed.
    public var isManual: Bool

    public init(playlistID: String? = nil, boundFolders: [Folder] = [], isManual: Bool) {
        self.playlistID = playlistID
        self.boundFolders = boundFolders
        self.isManual = isManual
    }
}

public struct ImportFailure: Sendable, Equatable {
    public var url: URL
    public var message: String
}

public struct ImportSummary: Sendable {
    public var jobID = ""
    public var scanned = 0
    /// Files that became new tracks.
    public var imported = 0
    /// Files already in the library, or seen twice in this import.
    public var duplicates = 0
    public var skipped = 0
    public var failed = 0
    public var batches = 0
    public var newTracks = 0
    public var reusedTracks = 0
    public var playlistAdditions = 0
    public var playlistMembers = 0
    /// Songs of the library whose file came into the filing folder.
    public var filedTracks = 0
    /// Originals to be moved that are still at their place, beside the copy.
    public var keptOriginals = 0
    public var wasCancelled = false
    /// The disk is full, the filing folder away or the database damaged: the
    /// import ended there.
    /// What was committed stays; the other files are not failures.
    public var stoppedBy: (any Error)?
    /// Every file was looked at.
    public var isComplete: Bool { !wasCancelled && stoppedBy == nil }
    /// The first failures, for the report; every one is in the job's items.
    public var failures: [ImportFailure] = []

    public init() {}
}
