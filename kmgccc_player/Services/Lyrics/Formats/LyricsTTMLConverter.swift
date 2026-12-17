//
//  LyricsTTMLConverter.swift
//  kmgccc_player
//
//  Single entry point that turns lyric text in any supported local format
//  into validated TTML, the only lyric format the app stores.
//
//  Plain LRC keeps going through `LRCConverterService`, whose credit
//  stripping, placeholder detection, interlude timing and translation
//  matching are tuned for real-world LRC. MelismaFormats handles source
//  detection and the six word/line import syntaxes. TTML is validated without
//  a lossy parse/export round trip.
//

import MelismaFormats
import Foundation

nonisolated enum LyricsConversionError: LocalizedError, Equatable, Sendable {
    case emptyText
    case unreadableFile
    case unreadableEncoding
    case unrecognizedFormat
    case missingTimeline
    case noLyricLines
    case instrumentalPlaceholder
    case invalidTTML(String)

    var errorDescription: String? {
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

nonisolated enum LyricsTTMLConverter {
    @concurrent static func ttml(from text: String) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LyricsConversionError.emptyText }
        guard let format = LyricsFormatDetector.detect(in: trimmed) else {
            throw LyricsFormatDetector.containsTimeTags(trimmed)
                ? LyricsConversionError.unrecognizedFormat
                : LyricsConversionError.missingTimeline
        }

        let candidate: String
        switch format {
        case .ttml:
            candidate = trimmed
        case .lrc:
            candidate = try await ttmlFromLineSyncedLRC(trimmed)
        case .lrcA2:
            candidate = try writtenTTML(lrcA2Lyrics(trimmed))
        case .yrc, .qrc, .lys, .lyl, .lqe:
            candidate = try writtenTTML(ParsedLyrics.parse(format, trimmed))
        }

        let validation = LyricsFormatSupport.validateTTML(candidate)
        if let message = validation.message {
            throw LyricsConversionError.invalidTTML(message)
        }
        return candidate.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func writtenTTML(_ lyrics: ParsedLyrics) throws -> String {
        let normalized = lyrics.normalized()
        guard !normalized.lines.isEmpty else { throw LyricsConversionError.noLyricLines }
        return TTMLLyricsWriter.ttml(from: normalized)
    }

    private static func lrcA2Lyrics(_ text: String) throws -> ParsedLyrics {
        let split = LRCTranslationSplitter.split(text)
        var lyrics = try ParsedLyrics.parse(.lrcA2, split.original)
        if let translation = split.translation {
            lyrics.attachTranslation(LyricsTimestamp.lineTimedTexts(in: translation))
        }
        return lyrics.shifted(byMs: -LyricsTimestamp.lrcOffsetMs(in: text))
    }

    private static func ttmlFromLineSyncedLRC(_ text: String) async throws -> String {
        let split = LRCTranslationSplitter.split(text)
        do {
            if let translation = split.translation {
                return try await LRCConverterService.shared.convertToTTMLWithTranslation(
                    origContent: split.original,
                    transContent: translation,
                    applyOffsetTag: true
                )
            }
            return try await LRCConverterService.shared.convertToTTML(lrcContent: text, applyOffsetTag: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch LRCConversionError.instrumentalPlaceholderLyrics {
            throw LyricsConversionError.instrumentalPlaceholder
        } catch {
            throw LyricsConversionError.noLyricLines
        }
    }
}
