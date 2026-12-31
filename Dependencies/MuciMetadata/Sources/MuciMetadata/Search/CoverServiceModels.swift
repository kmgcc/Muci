//
//  CoverServiceModels.swift
//  myPlayer2
//
//  kmgccc_player - Shared Cover Service Models
//

import Foundation
import ImageIO

public nonisolated enum CoverLookupConfiguration {
    public static let netEasePreferredTimeout: TimeInterval = 8
    public static let netEaseCandidatesTimeout: TimeInterval = 12
    public static let qqMusicCandidatesTimeout: TimeInterval = 15
    public static let sacadTimeout: TimeInterval = 18
    public static let importPerTrackTimeout: TimeInterval = 30
    static let netEaseCandidateLimit = 5
    public static let qqMusicCandidateLimit = 5
    public static let automaticCoverConfidenceThreshold = 0.74
    static let automaticTargetPixelSize = 1_200
    public static let appleMusicTimeout: TimeInterval = 8
}

public nonisolated enum CoverDownloadError: Error {
    case executableMissing(path: String)
    case processFailed(exitCode: Int32, message: String)
    case outputMissing
    case invalidImageData
    case cancelled
}

public nonisolated enum NetEaseCoverError: Error {
    case badURL
    case requestFailed(underlying: Error)
    case decodingFailed(underlying: Error)
    case noResults
    case imageDownloadFailed(underlying: Error)
}

public nonisolated enum CoverSource: Sendable {
    case appleMusic
    case sacad
    case netease
    case qqmusic

    public var shortLabel: String {
        switch self {
        case .appleMusic: return "AM"
        case .sacad: return "SC"
        case .netease: return "NE"
        case .qqmusic: return "QQ"
        }
    }

    var defaultConfidence: Double {
        switch self {
        case .appleMusic: return 0.96
        case .netease, .sacad, .qqmusic: return 0.78
        }
    }

    public var priority: Int { self == .appleMusic ? 0 : 1 }
}

public nonisolated enum CoverLookupTimeoutError: LocalizedError {
    case timedOut(seconds: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "Timed out after \(Int(seconds)) seconds"
        }
    }
}

public nonisolated func withCoverLookupTimeout<T: Sendable>(
    _ seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try Task.checkCancellation()
            return try await operation()
        }
        group.addTask {
            let timeoutNanoseconds = UInt64(seconds * 1_000_000_000)
            try await Task.sleep(nanoseconds: timeoutNanoseconds)
            throw CoverLookupTimeoutError.timedOut(seconds: seconds)
        }

        let result = try await group.next()!
        group.cancelAll()
        try Task.checkCancellation()
        return result
    }
}

/// A cover image candidate with stable identity and resolution metadata.
public nonisolated struct CoverCandidate: Identifiable, Equatable, Hashable, Sendable {
    public let id: String  // Stable identity: "sacad:<normalized-query>" or "netease:<album-id>"
    public let imageData: Data
    public let resolution: Int  // Larger dimension (e.g., 1200 for 1200x1200)
    public let width: Int
    public let height: Int
    public let source: CoverSource
    public let sourceItemId: String?  // Album ID or query hash
    public let confidence: Double
    public let matchedTitle: String?
    public let matchedArtist: String?
    public let matchedAlbum: String?
    public let imageURL: String?

    /// Creates a candidate with automatically computed dimensions.
    public init(
        imageData: Data,
        source: CoverSource,
        sourceItemId: String?,
        confidence: Double? = nil,
        matchedTitle: String? = nil,
        matchedArtist: String? = nil,
        matchedAlbum: String? = nil,
        imageURL: String? = nil
    ) {
        self.id = "\(source):\(sourceItemId ?? "unknown")"
        self.imageData = imageData
        self.source = source
        self.sourceItemId = sourceItemId
        self.confidence = min(max(confidence ?? source.defaultConfidence, 0), 1)
        self.matchedTitle = matchedTitle
        self.matchedArtist = matchedArtist
        self.matchedAlbum = matchedAlbum
        self.imageURL = imageURL
        let (w, h) = Self.computeDimensions(from: imageData)
        self.width = w
        self.height = h
        self.resolution = max(w, h)
    }

    /// Creates a candidate with explicit dimensions (for performance when known).
    init(
        imageData: Data,
        source: CoverSource,
        sourceItemId: String?,
        width: Int,
        height: Int,
        confidence: Double? = nil,
        matchedTitle: String? = nil,
        matchedArtist: String? = nil,
        matchedAlbum: String? = nil,
        imageURL: String? = nil
    ) {
        self.id = "\(source):\(sourceItemId ?? "unknown")"
        self.imageData = imageData
        self.source = source
        self.sourceItemId = sourceItemId
        self.confidence = min(max(confidence ?? source.defaultConfidence, 0), 1)
        self.matchedTitle = matchedTitle
        self.matchedArtist = matchedArtist
        self.matchedAlbum = matchedAlbum
        self.imageURL = imageURL
        self.width = width
        self.height = height
        self.resolution = max(width, height)
    }

    /// Returns true if the image is square (width == height within tolerance).
    var isSquare: Bool {
        abs(width - height) <= 2
    }

    /// Compact resolution label: "1200" for square, "1200×800" for non-square.
    public var resolutionLabel: String {
        if isSquare {
            return String(resolution)
        } else {
            return "\(width)×\(height)"
        }
    }

    var rankingScore: Double {
        confidence
    }

    /// Both edges matter: a 1600×400 banner is not a 1200px cover.
    public var squarePixelSize: Int { min(width, height) }
    public var meetsAutomaticTarget: Bool {
        squarePixelSize >= CoverLookupConfiguration.automaticTargetPixelSize
    }

    private static func computeDimensions(from data: Data) -> (Int, Int) {
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return (0, 0)
        }
        return (width, height)
    }

    // Equatable - compare by ID only for deduplication
    public static func == (lhs: CoverCandidate, rhs: CoverCandidate) -> Bool {
        lhs.id == rhs.id
    }

    // Hashable - hash by ID only
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
