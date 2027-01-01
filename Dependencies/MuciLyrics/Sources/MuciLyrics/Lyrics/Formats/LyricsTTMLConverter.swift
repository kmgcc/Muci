//
//  LyricsTTMLConverter.swift
//  kmgccc_player
//
//  Single entry point that turns lyric text from any source (local files,
//  tags, online search, other players) into validated TTML, the only lyric
//  format the app stores.
//
//  MelismaFormats parses, repairs, cleans, merges the translation and writes
//  the TTML. What belongs to Muci is the policy: which cleaning applies to
//  which source, and what counts as "no lyrics". Text that already is TTML is
//  validated and returned as it came.
//

import Foundation
import MelismaFormats
import MelismaModel
import MuciModels

public nonisolated enum LyricsConversionError: LocalizedError, Equatable, Sendable {
    case emptyText
    case unreadableFile
    case unreadableEncoding
    case unrecognizedFormat
    case missingTimeline
    case noLyricLines
    case instrumentalPlaceholder
    case invalidTTML(String)

    public var errorDescription: String? {
        switch self {
        case .emptyText: "歌词为空"
        case .unreadableFile: "无法读取歌词文件"
        case .unreadableEncoding: "无法识别文件编码"
        case .unrecognizedFormat: "无法识别歌词格式"
        case .missingTimeline: "歌词缺少时间轴"
        case .noLyricLines: "没有可用歌词"
        case .instrumentalPlaceholder: "这是纯音乐的占位歌词"
        case .invalidTTML(let message): message
        }
    }
}

public nonisolated struct LyricsConversionOptions: Equatable, Sendable {
    /// Removes credits and `Title - Artist` headers.
    var stripMetadata = true
    /// Ends a line-timed line after its estimated singing time when an interlude follows.
    var fixTimingIssues = true
    var inferBackgroundVocals = false
    var inferDuetVocals = false
    /// Honors `[offset:]`. Off for online lyrics, whose timestamps already include it.
    public var applyOffsetTag = true

    public init(
        stripMetadata: Bool = true,
        fixTimingIssues: Bool = true,
        inferBackgroundVocals: Bool = false,
        inferDuetVocals: Bool = false,
        applyOffsetTag: Bool = true
    ) {
        self.stripMetadata = stripMetadata
        self.fixTimingIssues = fixTimingIssues
        self.inferBackgroundVocals = inferBackgroundVocals
        self.inferDuetVocals = inferDuetVocals
        self.applyOffsetTag = applyOffsetTag
    }

    /// The user's choices for lyrics found online.
    public static func onlineSearch(in defaults: UserDefaults = .standard) -> Self {
        func isOn(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
        return Self(
            stripMetadata: isOn("lddc.stripExtraInfo"),
            fixTimingIssues: isOn("lddc.fixTimingProblems"),
            inferBackgroundVocals: isOn("lddc.inferBackgroundVocals"),
            inferDuetVocals: isOn("lddc.inferDuetVocals"),
            applyOffsetTag: false
        )
    }
}

public nonisolated enum LyricsTTMLConverter {
    /// `translation` is a separate line-timed document matched to `text` by time.
    @concurrent public static func ttml(
        from text: String,
        translation: String? = nil,
        options: LyricsConversionOptions = .init()
    ) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LyricsConversionError.emptyText }
        guard let format = LyricsFormatDetector.detect(in: trimmed) else {
            throw LyricsFormatDetector.containsTimeTags(trimmed)
                ? LyricsConversionError.unrecognizedFormat
                : LyricsConversionError.missingTimeline
        }

        let candidate = format == .ttml
            ? trimmed
            : try converted(trimmed, format: format, translation: translation, options: options)
        let validation = LyricsFormatSupport.validateTTML(candidate)
        if let message = validation.message {
            throw LyricsConversionError.invalidTTML(message)
        }
        return candidate
    }

    /// Lyrics that came as data, already timed by the word: kept as they are.
    @concurrent public static func ttml(from document: LyricsDocument) async throws -> String {
        guard !document.groups.isEmpty else { throw LyricsConversionError.noLyricLines }
        let text = try exported(document)
        if let message = LyricsFormatSupport.validateTTML(text).message { throw LyricsConversionError.invalidTTML(message) }
        return text
    }

    private static func exported(_ document: LyricsDocument) throws -> String {
        try LyricsExporter().export(
            markingSingleTimedWords(in: document),
            as: .ttml,
            options: .init(defaultTranslationLanguage: "zh-CN", includeMetadata: false)
        ).text
    }

    private static func converted(
        _ text: String,
        format: LyricsFormat,
        translation: String?,
        options: LyricsConversionOptions
    ) throws -> String {
        let result: LyricsPipelineResult
        do {
            result = try LyricsPipeline(configuration(for: format, options: options))
                .process(text, sideTracks: translationTrack(translation, options: options))
        } catch is LyricsFormatError {
            throw LyricsConversionError.noLyricLines
        }
        // MelismaFormats reports a placeholder instead of throwing.
        guard !result.cleanReport.isInstrumentalPlaceholder else {
            throw LyricsConversionError.instrumentalPlaceholder
        }
        guard !result.document.groups.isEmpty else { throw LyricsConversionError.noLyricLines }
        return try exported(result.document)
    }

    /// The LRC parser reads `[00:01.00]Yeah[00:02.00]` as a line without word timing, as it is in a
    /// line-timed song. Among word-timed lines it is a timed word, and has to sweep like the others.
    private static func markingSingleTimedWords(in document: LyricsDocument) -> LyricsDocument {
        guard document.isWordTimed else { return document }
        func marked(_ line: LyricLine) -> LyricLine {
            var line = line
            if line.words.count == 1, !line.range.isOpen, !line.isEndEstimated { line.isWordTimed = true }
            return line
        }
        var document = document
        for index in document.groups.indices {
            document.groups[index].main = marked(document.groups[index].main)
            document.groups[index].background = document.groups[index].background.map(marked)
        }
        return document
    }

    private static func configuration(
        for format: LyricsFormat,
        options: LyricsConversionOptions
    ) -> LyricsPipelineConfiguration {
        var clean = LyricsCleanOptions.none
        // Word-timed files are kept as written; only LRC is cleaned.
        if format == .lrc {
            clean = .playback
            clean.stripCreditLines = options.stripMetadata
            clean.truncateLongInterludes = options.fixTimingIssues
            clean.inferBracketBackground = options.inferBackgroundVocals
            clean.inferBracketDuet = options.inferDuetVocals
            clean.inferSpeakerDuet = options.inferDuetVocals
        } else if format == .lrcA2 {
            clean.foldPairedBilingualLines = true
        }
        return LyricsPipelineConfiguration(
            parse: .init(format: format),
            // Word-timed formats state how long each word is held; a last word sung into the
            // next line is not an error there, and clipping it cuts seconds off sustained notes.
            repair: .init(applyOffsetMetadata: options.applyOffsetTag, fixOverlaps: format == .lrc),
            clean: clean
        )
    }

    /// A translation that cannot be read is left out; it must not cost the user the lyrics.
    private static func translationTrack(
        _ translation: String?,
        options: LyricsConversionOptions
    ) throws -> [LyricsSideTrackInput] {
        guard let translation else { return [] }
        let document: LyricsDocument
        do {
            document = try LyricsParser().parseDocument(translation)
        } catch is LyricsFormatError {
            return []
        }
        return [LyricsSideTrackInput(
            source: .document(document),
            mergeOptions: .init(
                role: .translation,
                applyOffsetMetadata: options.applyOffsetTag,
                stripCreditLines: options.stripMetadata
            )
        )]
    }
}
