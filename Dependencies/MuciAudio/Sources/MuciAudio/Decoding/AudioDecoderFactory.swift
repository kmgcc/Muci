import AudioToolbox
import AVFoundation
import Darwin
import Foundation

public nonisolated enum AudioDecodingError: Error, LocalizedError {
    case unavailable
    case failed(String)
    case invalidRange
    public var errorDescription: String? {
        switch self {
        case .unavailable: return "音频解码组件不可用"
        case .failed(let message): return "音频读取失败：\(message)"
        case .invalidRange: return "分轨范围超出音频内容"
        }
    }
}

public nonisolated struct AudioDecoderInfo: Decodable, Sendable {
    struct ProgramTrack: Decodable, Sendable {
        let number: Int
        let title: String
        let artist: String
        let start: Int64
        let length: Int64
    }
    let sampleRate: Double
    let sourceSampleRate: Double
    let channels: Int
    let bitDepth: Int
    let frames: Int64
    let codec: String
    public var title: String?
    public var artist: String?
    public var album: String?
    public var album_artist: String?
    public var lyrics: String?
    var cuesheet: String?
    public var date: String?
    var track: String?
    public var musicbrainz_albumid: String?
    public var compilation: String?
    public var artwork: String?
    var lossless: Bool?
    public var estimatedFrames: Bool?
    var bitrateKbps: Int?
    var channelMask: UInt64?
    var programStart: Int64?
    var area: Int?
    public var availableAreas: [Int]?
    var tracks: [ProgramTrack]?
    public var duration: Double { Double(frames) / sampleRate }
    public var audioProperties: TrackAudioProperties {
        var properties = TrackAudioProperties(codec: codec.uppercased(), sampleRateHz: Int(sourceSampleRate),
            bitDepth: bitDepth > 0 ? bitDepth : nil, channelCount: channels)
        properties.decodedSampleRateHz = Int(sampleRate)
        properties.isLossless = lossless
        properties.bitrateKbps = bitrateKbps
        return properties
    }
}

nonisolated final class AudioCodecRuntime: @unchecked Sendable {
    typealias Open = @convention(c) (UnsafePointer<CChar>, Int32, Int32) -> UnsafeMutableRawPointer?
    typealias OpenStream = @convention(c) (UnsafeRawPointer, Double) -> UnsafeMutableRawPointer?
    typealias Info = @convention(c) (UnsafeMutableRawPointer) -> UnsafePointer<CChar>
    typealias Read = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Float>, Int32) -> Int32
    typealias Seek = @convention(c) (UnsafeMutableRawPointer, Int64) -> Int32
    typealias Close = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias Failure = @convention(c) () -> UnsafePointer<CChar>
    typealias IsOther = @convention(c) (UnsafePointer<CChar>) -> Int32
    typealias End = @convention(c) (UnsafeMutableRawPointer) -> Int64
    typealias Bitrate = @convention(c) (UnsafePointer<CChar>, Double) -> Int64
    static let shared: Result<AudioCodecRuntime, Error> = Result { try AudioCodecRuntime() }
    let open: Open
    let openStream: OpenStream
    let info: Info
    let read: Read
    let seek: Seek
    let close: Close
    let failure: Failure
    let isOtherFormat: IsOther
    let end: End
    let bitrate: Bitrate
    private let library: UnsafeMutableRawPointer

    private init() throws {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("AudioCodecs/libkmg_audio.dylib"),
              let library = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else { throw AudioDecodingError.unavailable }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let pointer = dlsym(library, name) else { throw AudioDecodingError.unavailable }
            return unsafeBitCast(pointer, to: type)
        }
        do {
            open = try symbol("kmg_audio_open", as: Open.self)
            openStream = try symbol("kmg_audio_open_timed_stream", as: OpenStream.self)
            info = try symbol("kmg_audio_info", as: Info.self)
            read = try symbol("kmg_audio_read", as: Read.self)
            seek = try symbol("kmg_audio_seek", as: Seek.self)
            close = try symbol("kmg_audio_close", as: Close.self)
            failure = try symbol("kmg_audio_error", as: Failure.self)
            isOtherFormat = try symbol("kmg_audio_is_other_format", as: IsOther.self)
            end = try symbol("kmg_audio_end", as: End.self)
            bitrate = try symbol("kmg_audio_bitrate", as: Bitrate.self)
            self.library = library
        } catch {
            dlclose(library)
            throw error
        }
    }
    deinit { dlclose(library) }
    func error() -> Error { AudioDecodingError.failed(String(cString: failure())) }
}

/// The renderer's serial queue is the sole consumer after preparation hands off.
public nonisolated final class AudioDecoderResource: @unchecked Sendable {
    public let info: AudioDecoderInfo
    public let provider: any RendererPCMProvider
    let sourceFile: AVAudioFile?
    public let processingFormat: AVAudioFormat
    /// What the opener keeps with the audio, for as long as it is in use.
    public let companion: (any AnyObject & Sendable)?
    private var backingResource: AudioDecoderResource?
    public var length: AVAudioFramePosition { provider.totalFrames }
    public var sampleRate: Double { provider.sourceSampleRate }
    var fileFormat: AVAudioFormat { sourceFile?.fileFormat ?? processingFormat }
    private var readPosition: Int64 = 0
    private var readNeedsSeek = false
    public var framePosition: AVAudioFramePosition {
        get { readPosition }
        set { readPosition = max(0, min(newValue, length)); readNeedsSeek = true }
    }
    public func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount? = nil) throws {
        if readNeedsSeek { try provider.seek(to: readPosition); readNeedsSeek = false }
        let requested = min(frameCount ?? buffer.frameCapacity, buffer.frameCapacity)
        guard let channels = buffer.floatChannelData else { throw AudioDecodingError.invalidRange }
        guard let pcm = try provider.nextChunk(maxFrames: requested) else { buffer.frameLength = 0; return }
        guard Int(buffer.format.channelCount) == pcm.channelCount else { throw AudioDecodingError.invalidRange }
        for frame in 0..<pcm.frames {
            for channel in 0..<pcm.channelCount { channels[channel][frame] = pcm.data[frame * pcm.channelCount + channel] }
        }
        buffer.frameLength = AVAudioFrameCount(pcm.frames)
        readPosition += Int64(pcm.frames)
    }

    public init(info: AudioDecoderInfo, provider: any RendererPCMProvider, sourceFile: AVAudioFile? = nil,
         companion: (any AnyObject & Sendable)? = nil) throws {
        self.info = info
        self.companion = companion
        self.provider = AudioCursorPCMProvider(source: provider)
        self.sourceFile = sourceFile
        if let sourceFile {
            processingFormat = sourceFile.processingFormat
        } else {
            guard provider.sourceChannelCount > 0, provider.sourceChannelCount <= 64,
                  provider.sourceSampleRate.isFinite, provider.sourceSampleRate > 0,
                  let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(provider.sourceChannelCount)) else {
                throw AudioDecodingError.invalidRange
            }
            processingFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: provider.sourceSampleRate, interleaved: false, channelLayout: layout)
        }
    }
    public func selecting(_ selection: AudioMediaSelection) throws -> AudioDecoderResource {
        var rangeSelection = selection
        if selection.kind == .sacd {
            rangeSelection = AudioMediaSelection(kind: .sacd, groupID: selection.groupID,
                trackNumber: selection.trackNumber, start: selection.start - (info.programStart ?? 0),
                length: selection.length, timeScale: selection.timeScale, area: selection.area)
        }
        let range = try rangeSelection.decodedRange(sampleRate: sampleRate, totalFrames: length)
        let selected = try AudioDecoderResource(info: info,
            provider: AudioRegionPCMProvider(source: provider, start: range.lowerBound, length: range.upperBound - range.lowerBound),
            sourceFile: sourceFile)
        selected.backingResource = self
        return selected
    }

    public func makeProvider(startingFrame: Int64 = 0, frameCount: AVAudioFrameCount? = nil) -> any RendererPCMProvider {
        AudioRegionPCMProvider(source: provider, start: startingFrame,
            length: frameCount.map(Int64.init) ?? max(0, length - startingFrame),
            followsSourceEnd: frameCount == nil && info.estimatedFrames == true)
    }
}

public nonisolated enum AudioDecoderFactory {
    static let extendedExtensions = AudioFormatSupport.codecLibraryExtensions

    public static func open(_ url: URL, selection: AudioMediaSelection? = nil) throws -> AudioDecoderResource {
        let resource = try openPhysical(url, selection: selection)
        return try selection.map { try resource.selecting($0) } ?? resource
    }

    /// Core Audio looks into a file for its format, except into one named
    /// .mp3: that it reads as MP3 whatever it holds.
    public static func needsCodecLibrary(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if extendedExtensions.contains(ext) || ext == "iso" { return true }
        guard ext == "mp3", let runtime = try? AudioCodecRuntime.shared.get() else { return false }
        return url.path.withCString { runtime.isOtherFormat($0) } != 0
    }

    public static func openPhysical(_ url: URL, selection: AudioMediaSelection? = nil) throws -> AudioDecoderResource {
        func withLibrary() throws -> AudioDecoderResource {
            let provider = try NativeAudioPCMProvider(url: url, area: selection?.area ?? -1,
                track: url.pathExtension.lowercased() == "iso" ? 0 : 1)
            return try AudioDecoderResource(info: provider.info, provider: provider)
        }
        if needsCodecLibrary(url) { return try withLibrary() }
        do { return try openWithCoreAudio(url) } catch {
            do { return try withLibrary() } catch _ { throw error }
        }
    }

    private static func openWithCoreAudio(_ url: URL) throws -> AudioDecoderResource {
        let ext = url.pathExtension.lowercased()
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard file.length > 0, format.sampleRate.isFinite, format.sampleRate > 0,
              format.channelCount > 0 else { throw AudioDecodingError.invalidRange }
        let provider = AVFilePCMProvider(file: file)
        let description = file.fileFormat.streamDescription.pointee
        let codec = codecName(for: description.mFormatID) ?? ext.uppercased()
        var bits = Int(description.mBitsPerChannel)
        if codec == "ALAC" { bits = [1: 16, 2: 20, 3: 24, 4: 32][description.mFormatFlags] ?? bits }
        if codec == "FLAC", let depth: Int32 = fileProperty(kAudioFilePropertySourceBitDepth, of: url) { bits = Int(abs(depth)) }
        var info = AudioDecoderInfo(sampleRate: format.sampleRate, sourceSampleRate: format.sampleRate,
            channels: Int(format.channelCount), bitDepth: bits, frames: file.length, codec: codec)
        info.lossless = ["PCM", "FLAC", "ALAC"].contains(codec)
        return try AudioDecoderResource(info: info, provider: provider, sourceFile: file)
    }

    /// Bits per second of the audio itself, without tags and artwork. `nil`
    /// when the file does not tell.
    public static func bitrate(of resource: AudioDecoderResource, at url: URL) -> Int? {
        let duration = Double(resource.length) / resource.sampleRate
        guard duration > 0 else { return nil }
        if resource.sourceFile != nil {
            guard let bytes: Int64 = fileProperty(kAudioFilePropertyAudioDataByteCount, of: url), bytes > 0 else { return nil }
            return Int((Double(bytes) * 8 / duration).rounded())
        }
        let info = resource.info
        if url.pathExtension.lowercased() == "iso" {
            // DST is packed, and the disc does not say how tightly.
            return info.codec == "DSD" ? Int(info.sourceSampleRate) * info.channels : nil
        }
        guard let runtime = try? AudioCodecRuntime.shared.get() else { return nil }
        let bitrate = url.path.withCString { runtime.bitrate($0, duration) }
        return bitrate > 0 ? Int(bitrate) : nil
    }

    private static func fileProperty<Value: BinaryInteger>(_ property: AudioFilePropertyID, of url: URL) -> Value? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
        defer { AudioFileClose(file) }
        var value: Value = 0
        var size = UInt32(MemoryLayout<Value>.size)
        return AudioFileGetProperty(file, property, &size, &value) == noErr ? value : nil
    }

    static func codecName(for formatID: AudioFormatID) -> String? {
        let bytes = [
            UInt8((formatID >> 24) & 0xff),
            UInt8((formatID >> 16) & 0xff),
            UInt8((formatID >> 8) & 0xff),
            UInt8(formatID & 0xff)
        ]
        guard let rawTag = String(bytes: bytes, encoding: .ascii) else { return nil }
        switch rawTag.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "aac": return "AAC"
        case ".mp3": return "MP3"
        case "alac": return "ALAC"
        case "lpcm": return "PCM"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "vorb": return "Vorbis"
        case "ima4": return "IMA4"
        case "ulaw": return "μ-law"
        case "alaw": return "A-law"
        default: return nil
        }
    }


    public static func probe(_ url: URL, selection: AudioMediaSelection? = nil) throws -> AudioDecoderInfo {
        let resource = try open(url, selection: selection)
        guard let block = try resource.provider.nextChunk(maxFrames: 256), block.frames > 0 else {
            throw AudioDecodingError.invalidRange
        }
        return resource.info
    }
}

public nonisolated final class NativeAudioPCMProvider: RendererPCMProvider, @unchecked Sendable {
    /// Keeps what the decoder reads from alive as long as the decoder.
    private let stream: AnyObject?
    private let runtime: AudioCodecRuntime
    private let handle: UnsafeMutableRawPointer
    public let info: AudioDecoderInfo
    public var sourceChannelCount: Int { info.channels }
    public var sourceSampleRate: Double { info.sampleRate }
    public var totalFrames: AVAudioFramePosition { info.frames }
    public var sourceDSPFormat: DSPAudioFormat {
        let labels: [AudioChannelLabel] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right,
            kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround,
            kAudioChannelLabel_RightSurround, kAudioChannelLabel_LeftCenter, kAudioChannelLabel_RightCenter,
            kAudioChannelLabel_CenterSurround, kAudioChannelLabel_LeftSurroundDirect,
            kAudioChannelLabel_RightSurroundDirect, kAudioChannelLabel_TopCenterSurround,
            kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightCenter,
            kAudioChannelLabel_VerticalHeightRight, kAudioChannelLabel_TopBackLeft,
            kAudioChannelLabel_TopBackCenter, kAudioChannelLabel_TopBackRight]
        // Plain mono and stereo files often leave their layout out.
        let mask = info.channelMask ?? (info.channels == 1 ? 0b100 : info.channels == 2 ? 0b11 : 0)
        let ordered = labels.indices.filter { mask & (UInt64(1) << $0) != 0 }.map { UInt32(labels[$0]) }
        let known = ordered.count == info.channels && mask >> labels.count == 0
        return DSPAudioFormat(sampleRate: info.sampleRate, channelCount: info.channels,
            rawLayoutData: nil, channelLabels: known ? ordered : nil, layoutIsKnown: known)
    }

    convenience init(url: URL, area: Int, track: Int) throws {
        try self.init(stream: nil) { runtime in
            url.path.withCString { runtime.open($0, Int32(area), Int32(track)) }
        }
    }

    /// `open` runs on the calling thread, and so may wait for `stream`.
    init(stream: AnyObject?, open: (AudioCodecRuntime) -> UnsafeMutableRawPointer?) throws {
        let runtime = try AudioCodecRuntime.shared.get()
        guard let handle = open(runtime) else { throw runtime.error() }
        do {
            let data = Data(String(cString: runtime.info(handle)).utf8)
            info = try JSONDecoder().decode(AudioDecoderInfo.self, from: data)
            self.stream = stream
            self.runtime = runtime
            self.handle = handle
        } catch { runtime.close(handle); throw error }
    }
    /// Where a song of estimated length really ended, once decoding got there.
    var reachedEnd: Int64? { let end = runtime.end(handle); return end < 0 ? nil : end }
    deinit { runtime.close(handle) }
    public func nextChunk(maxFrames: AVAudioFrameCount) throws -> CanonicalPCM? {
        guard maxFrames > 0, maxFrames <= Int32.max else { throw AudioDecodingError.invalidRange }
        var samples = [Float](repeating: 0, count: Int(maxFrames) * sourceChannelCount)
        let count = samples.withUnsafeMutableBufferPointer { runtime.read(handle, $0.baseAddress!, Int32(maxFrames)) }
        guard count >= 0 else { throw runtime.error() }
        guard count > 0 else { return nil }
        samples.removeLast(samples.count - Int(count) * sourceChannelCount)
        return CanonicalPCM(frames: Int(count), channelCount: sourceChannelCount,
            sampleRate: sourceSampleRate, data: samples)
    }
    public func seek(to position: AVAudioFramePosition) throws {
        guard runtime.seek(handle, position) == 0 else { throw runtime.error() }
    }
}

/// Composes source ranges and presents every logical track with a zero origin.
nonisolated final class AudioRegionPCMProvider: RendererPCMProvider, @unchecked Sendable {
    let source: any RendererPCMProvider
    let start: Int64
    private let fixedLength: Int64?
    var hasVariableLength: Bool { fixedLength == nil }
    var totalFrames: Int64 { fixedLength ?? max(0, source.totalFrames - start) }
    private var position: Int64 = 0
    private var needsSeek = true
    var sourceChannelCount: Int { source.sourceChannelCount }
    var sourceSampleRate: Double { source.sourceSampleRate }
    var sourceDSPFormat: DSPAudioFormat { source.sourceDSPFormat }
    init(source: any RendererPCMProvider, start: Int64, length: Int64, followsSourceEnd: Bool = false) {
        self.source = source
        self.start = max(0, min(start, source.totalFrames))
        fixedLength = followsSourceEnd ? nil : max(0, min(length, source.totalFrames - self.start))
    }
    func nextChunk(maxFrames: AVAudioFrameCount) throws -> CanonicalPCM? {
        let end = totalFrames
        guard position < end, maxFrames > 0 else { return nil }
        if needsSeek { try source.seek(to: start + position); needsSeek = false }
        let requested = AVAudioFrameCount(min(Int64(maxFrames), end - position))
        guard let pcm = try source.nextChunk(maxFrames: requested) else {
            // EOF can settle between the range check and the read.
            if hasVariableLength, position >= totalFrames { return nil }
            throw AudioDecodingError.invalidRange
        }
        position += Int64(pcm.frames)
        return pcm
    }
    func seek(to position: AVAudioFramePosition) throws {
        guard position >= 0, position <= totalFrames else { throw AudioDecodingError.invalidRange }
        self.position = position
        needsSeek = true
        if source.mayWait {
            try source.seek(to: start + position)
            needsSeek = false
        }
    }
    var mayWait: Bool { source.mayWait }
    func readiness(at position: AVAudioFramePosition, frames: AVAudioFramePosition) -> RendererPCMReadiness {
        guard position < totalFrames else { return .ended }
        return source.readiness(at: start + position, frames: min(frames, totalFrames - position))
    }
    func setDSPReadAheadEnabled(_ enabled: Bool) { source.setDSPReadAheadEnabled(enabled) }
    func peekChunk(at position: AVAudioFramePosition, maxFrames: AVAudioFrameCount,
        restoringTo restorePosition: AVAudioFramePosition) throws -> CanonicalPCM? {
        let end = totalFrames
        guard restorePosition >= 0, restorePosition <= end else { throw AudioDecodingError.invalidRange }
        let offset = max(0, min(position, end))
        let count = AVAudioFrameCount(min(Int64(maxFrames), end - offset))
        guard count > 0 else { return nil }
        let pcm = try source.peekChunk(at: start + offset, maxFrames: count, restoringTo: start + restorePosition)
        self.position = restorePosition
        needsSeek = false
        return pcm
    }
}


/// A seek to the existing cursor preserves decoder and resampler history at a
/// contiguous track boundary. All access stays on the renderer's serial queue.
nonisolated final class AudioCursorPCMProvider: RendererPCMProvider, @unchecked Sendable {
    private let source: any RendererPCMProvider
    private var position: Int64 = 0
    var sourceChannelCount: Int { source.sourceChannelCount }
    var sourceSampleRate: Double { source.sourceSampleRate }
    var sourceDSPFormat: DSPAudioFormat { source.sourceDSPFormat }
    var totalFrames: Int64 { source.totalFrames }
    init(source: any RendererPCMProvider) { self.source = source }
    func nextChunk(maxFrames: AVAudioFrameCount) throws -> CanonicalPCM? {
        let chunk = try source.nextChunk(maxFrames: maxFrames)
        position += Int64(chunk?.frames ?? 0)
        return chunk
    }
    func seek(to position: Int64) throws {
        guard position != self.position else { return }
        try source.seek(to: position)
        self.position = position
    }
    var mayWait: Bool { source.mayWait }
    func readiness(at position: AVAudioFramePosition, frames: AVAudioFramePosition) -> RendererPCMReadiness {
        source.readiness(at: position, frames: frames)
    }
    func setDSPReadAheadEnabled(_ enabled: Bool) { source.setDSPReadAheadEnabled(enabled) }
    func peekChunk(at position: AVAudioFramePosition, maxFrames: AVAudioFrameCount,
        restoringTo restorePosition: AVAudioFramePosition) throws -> CanonicalPCM? {
        let pcm = try source.peekChunk(at: position, maxFrames: maxFrames, restoringTo: restorePosition)
        self.position = restorePosition
        return pcm
    }
}
