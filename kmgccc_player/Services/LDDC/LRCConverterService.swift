//
//  LRCConverterService.swift
//  myPlayer2
//
//  Swift-native LRC to TTML conversion service
//  Replaces Python script functionality with native Swift implementation
//

import Foundation

private struct LyricSegment {
    var time: Double
    var text: String
    var leadingSpace: String = ""
    var trailingSpace: String = ""
    var endTime: Double?
    var nextLineStart: Double?
}

private struct LyricLine {
    var segments: [LyricSegment]
    var isDuet: Bool = false
    var backgroundSegments: [LyricSegment] = []
}

private struct TranslationLine {
    var time: Double
    var text: String
}

private enum LyricType {
    case line
    case char
}

enum LRCConversionError: LocalizedError {
    case noValidLyricsData
    case instrumentalPlaceholderLyrics
    case fileReadFailed
    case invalidOutputPath

    var errorDescription: String? {
        switch self {
        case .noValidLyricsData:
            return "没有可用歌词"
        case .instrumentalPlaceholderLyrics:
            return "LDDC 返回的是纯音乐占位歌词，已按无歌词跳过"
        case .fileReadFailed:
            return "读取歌词文件失败"
        case .invalidOutputPath:
            return "歌词输出路径无效"
        }
    }
}

actor LRCConverterService {
    
    static let shared = LRCConverterService()
    
    private let metadataPatterns: [String: String] = [
        "ti": "title",
        "ar": "artist",
        "al": "album",
        "by": "creator",
        "offset": "offset",
        "tool": "tool"
    ]
    
    private let strictSongInfoKeywords: [String] = [
        "作词：", "作曲：", "编曲：", "制作：", "录音：", "混音：",
        "发行：", "出品：", "母带：", "监制：", "制作人：", "和声：",
        "统筹：", "企划：", "封面：", "SP：", "OP：",
        "作词:", "作曲:", "编曲:", "制作:", "录音:", "混音:",
        "发行:", "出品:", "母带:", "监制:", "制作人:", "和声:",
        "统筹:", "企划:", "封面:", "SP:", "OP:",
        "Lyrics:", "Music:", "Composer:", "Arrangement:", "Arranger:", "Producer:",
        "Recording:", "Mixing:", "Mastering:", "Engineer:", "Publisher:",
        "Promotion:", "Coordinator:", "Supervisor:", "Commissioner:",
        "版权", "未经许可", "不得翻唱", "不得使用",
        "文曲大模型", "歌词翻译由", "翻译由", "翻译水平有限",
        "授权网易云", "授权QQ音乐", "授权酷狗",
        "TME", "QQ音乐", "网易云音乐", "酷狗", "酷我", "LDDC", "lddc", "tool:",
        "TME享有本翻译作品的著作权"
    ]

    private let conservativeSongInfoKeywords: [String] = [
        "版权", "未经许可", "不得翻唱", "不得使用",
        "翻译水平有限", "授权网易云", "授权QQ音乐", "授权酷狗",
        "TME", "QQ音乐", "网易云音乐", "酷狗", "酷我", "LDDC", "lddc", "tool:"
    ]

    private let bareConservativeInfoFields: Set<String> = [
        "Dario", "吉他", "出品", "制作", "发行", "OP", "SP", "词", "曲",
        "作词", "作曲", "编曲", "录音", "混音", "母带", "监制", "制作人",
        "和声", "统筹", "企划", "封面"
    ]

    private let infoFieldNames: [String] = [
        "Dario", "吉他", "木吉他", "电吉他", "钢弦吉他", "贝斯", "贝司", "鼓", "鼓组", "架子鼓", "打击乐",
        "键盘", "钢琴", "电钢琴", "合成器", "笛子", "箫", "古筝", "二胡", "琵琶", "唢呐", "萨克斯", "小号", "长笛", "手风琴", "口琴",
        "出品", "出品人", "出品方", "制作", "制作人", "制作公司", "执行制作人", "配唱制作人", "联合制作人", "音乐制作", "制作团队",
        "发行", "发行方", "OP", "SP", "词", "曲", "词曲", "作词", "作曲", "编曲",
        "原唱", "翻唱", "演唱", "演唱者", "演奏", "程序", "编程",
        "录音", "录音师", "录音室", "录音棚", "录音工程", "录音工程师", "监棚", "配唱",
        "人声", "人声录制", "人声编辑", "修音",
        "混音", "混音师", "混音室", "母带", "母带师", "母带工程", "母带处理", "母带后期", "工作室", "音频编辑",
        "监制", "总监制", "音乐总监", "总策划", "策划", "统筹", "项目统筹", "企划", "宣传", "宣发", "推广",
        "封面", "封面视觉", "视觉", "设计", "文案", "版权", "特别鸣谢", "鸣谢", "歌词翻译", "翻译",
        "和声", "和声编写", "合声", "和音", "伴唱", "合音", "合唱团",
        "弦乐", "弦乐编写", "弦乐团", "管弦乐", "第一小提琴", "第二小提琴", "小提琴", "中提琴", "大提琴",
        "童声", "童声编写", "无缝播放",
        "Lyrics", "Lyrics by", "Lyricist", "Music", "Music by", "Composer", "Composed by", "Composition", "Written by", "Songwriter",
        "Artist", "Production",
        "Arrangement", "Arranger", "Arranged by",
        "Producer", "Produced by", "Executive Producer", "Co-Producer", "Associate Producer", "Vocal Producer", "Vocal Production",
        "Vocal", "Vocals", "Lead Vocals", "Backing Vocals", "Background Vocals", "Background Vocal Arrangement",
        "Operatic Vocals", "Additional Vocals", "Vocal Arrangement", "Choir", "Chorus",
        "Recording", "Recorded by", "Recording Studio", "Recording Studios", "Recording Engineer", "Recording Engineers",
        "Mixing", "Mixed by", "Mixing Engineer", "Mixing Studio",
        "Mastering", "Mastered by", "Mastering Engineer", "Mastering Studio",
        "Engineer", "Engineered by", "Additional Engineering", "Assistant Engineer",
        "Programmer", "Programming", "Synthesizer", "Synth", "Keyboards", "Keyboard", "Piano", "Rhodes Piano", "Organ",
        "Guitar", "Acoustic Guitar", "Electric Guitar", "Steel Guitar", "Bass", "Bass Guitar", "Drums", "Drum Set", "Percussion",
        "Strings", "String Arrangement", "String Arrangements", "First Violin", "Second Violin", "Violin", "Viola", "Cello",
        "Harp", "Flute", "Saxophone", "Trumpet", "Lyricon", "Emulator",
        "Publisher", "Studio", "Label", "Records", "Cover Visual", "Artwork",
        "Commissioner", "Promotion", "Coordinator", "Supervisor", "Gapless Playback"
    ]

    private let strictInfoSymbols: [String] = ["@", "Studio", "Records", "Label", "Copyright", "©"]
    
    private init() {}
    
    // MARK: - Public Methods
    
    /// Convert LRC content to TTML format.
    /// `applyOffsetTag` honors `[offset:]`; LDDC output already has its offset applied to every timestamp.
    func convertToTTML(
        lrcContent: String,
        stripMetadata: Bool = true,
        fixTimingIssues: Bool = true,
        applyOffsetTag: Bool = false,
        inferBackgroundVocals: Bool = false,
        inferDuetVocals: Bool = false
    ) throws -> String {
        let lines = lrcContent.components(separatedBy: .newlines)
        
        var metadata: [String: String] = [:]
        var lyricsData: [LyricLine] = []
        
        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty { continue }
            
            let lineMetadata = parseLRCMetadata(trimmedLine)
            metadata.merge(lineMetadata) { _, new in new }
            
            let isMetadataLine = metadataPatterns.keys.contains { tag in
                trimmedLine.contains("[\(tag):")
            }
            
            if !isMetadataLine {
                lyricsData.append(contentsOf: parseLRCLine(trimmedLine))
            }
        }
        
        guard !lyricsData.isEmpty else {
            throw LRCConversionError.noValidLyricsData
        }
        if applyOffsetTag {
            lyricsData = applyingOffset(metadata["offset"], to: lyricsData)
        }

        var processedLyricsData = lyricsData
        if stripMetadata {
            processedLyricsData = filterSongInfoLines(processedLyricsData, metadata: metadata)
        }
        
        guard !processedLyricsData.isEmpty else {
            throw LRCConversionError.noValidLyricsData
        }

        guard !isInstrumentalPlaceholderLyrics(processedLyricsData) else {
            throw LRCConversionError.instrumentalPlaceholderLyrics
        }

        if inferDuetVocals {
            processedLyricsData = applySpeakerRoleInference(processedLyricsData)
        }

        guard !processedLyricsData.isEmpty else {
            throw LRCConversionError.noValidLyricsData
        }
        
        let lyricType = detectLyricType(processedLyricsData)
        
        switch lyricType {
        case .line:
            processedLyricsData = calculateLineEndTimes(processedLyricsData, fixTimingIssues: fixTimingIssues)
        case .char:
            processedLyricsData = processedLyricsData.enumerated().map { index, line in
                let nextLineStart = index + 1 < processedLyricsData.count
                    ? processedLyricsData[index + 1].segments.first?.time
                    : nil
                return LyricLine(
                    segments: calculateSegmentEndTimes(line.segments, nextLineStart: nextLineStart),
                    isDuet: line.isDuet,
                    backgroundSegments: line.backgroundSegments
                )
            }
        }

        if inferBackgroundVocals || inferDuetVocals {
            processedLyricsData = applyBracketRoleInference(
                processedLyricsData,
                inferBackgroundVocals: inferBackgroundVocals,
                inferDuetVocals: inferDuetVocals
            )
        }
        
        return createTTMLStructure(metadata: metadata, lyricsData: processedLyricsData)
    }
    
    /// Convert LRC content with translation to TTML format
    func convertToTTMLWithTranslation(
        origContent: String,
        transContent: String,
        stripMetadata: Bool = true,
        fixTimingIssues: Bool = true,
        applyOffsetTag: Bool = false,
        inferBackgroundVocals: Bool = false,
        inferDuetVocals: Bool = false
    ) throws -> String {
        // Parse original
        let origLines = origContent.components(separatedBy: .newlines)
        
        var metadata: [String: String] = [:]
        var lyricsData: [LyricLine] = []
        
        for line in origLines {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty { continue }
            
            let lineMetadata = parseLRCMetadata(trimmedLine)
            metadata.merge(lineMetadata) { _, new in new }
            
            let isMetadataLine = metadataPatterns.keys.contains { tag in
                trimmedLine.contains("[\(tag):")
            }
            
            if !isMetadataLine {
                lyricsData.append(contentsOf: parseLRCLine(trimmedLine))
            }
        }
        
        guard !lyricsData.isEmpty else {
            throw LRCConversionError.noValidLyricsData
        }
        if applyOffsetTag {
            lyricsData = applyingOffset(metadata["offset"], to: lyricsData)
        }

        if stripMetadata {
            lyricsData = filterSongInfoLines(lyricsData, metadata: metadata)
        }
        
        guard !lyricsData.isEmpty else {
            throw LRCConversionError.noValidLyricsData
        }

        guard !isInstrumentalPlaceholderLyrics(lyricsData) else {
            throw LRCConversionError.instrumentalPlaceholderLyrics
        }

        if inferDuetVocals {
            lyricsData = applySpeakerRoleInference(lyricsData)
        }

        guard !lyricsData.isEmpty else {
            throw LRCConversionError.noValidLyricsData
        }
        
        // Parse translation
        let translations = try parseTranslationLRC(
            transContent,
            stripMetadata: stripMetadata,
            applyOffsetTag: applyOffsetTag
        )
        
        // Calculate end times
        let lyricType = detectLyricType(lyricsData)
        
        switch lyricType {
        case .line:
            lyricsData = calculateLineEndTimes(lyricsData, fixTimingIssues: fixTimingIssues)
        case .char:
            lyricsData = lyricsData.enumerated().map { index, line in
                let nextLineStart = index + 1 < lyricsData.count
                    ? lyricsData[index + 1].segments.first?.time
                    : nil
                return LyricLine(
                    segments: calculateSegmentEndTimes(line.segments, nextLineStart: nextLineStart),
                    isDuet: line.isDuet,
                    backgroundSegments: line.backgroundSegments
                )
            }
        }

        if inferBackgroundVocals || inferDuetVocals {
            lyricsData = applyBracketRoleInference(
                lyricsData,
                inferBackgroundVocals: inferBackgroundVocals,
                inferDuetVocals: inferDuetVocals
            )
        }
        
        return createTTMLStructureWithTranslation(metadata: metadata, lyricsData: lyricsData, translations: translations)
    }
    
    // MARK: - Private Methods
    
    private func parseLRCMetadata(_ line: String) -> [String: String] {
        var metadata: [String: String] = [:]
        
        for (tag, key) in metadataPatterns {
            let pattern = "\\[\(tag):([^\\]]*)\\]"
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: line, options: [], range: NSRange(line.startIndex..., in: line)) {
                let valueRange = Range(match.range(at: 1), in: line)!
                metadata[key] = String(line[valueRange]).trimmingCharacters(in: .whitespaces)
            }
        }
        
        return metadata
    }
    
    private func parseTimeToSeconds(_ timeStr: String) -> Double? {
        let pattern = "^(\\d+):(\\d{1,2})(?:[\\.,](\\d{1,3}))?$"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: timeStr, options: [], range: NSRange(timeStr.startIndex..., in: timeStr)) else {
            return nil
        }
        
        let minutesRange = Range(match.range(at: 1), in: timeStr)!
        let secondsRange = Range(match.range(at: 2), in: timeStr)!
        
        let minutes = Int(timeStr[minutesRange]) ?? 0
        let seconds = Int(timeStr[secondsRange]) ?? 0
        guard (0..<60).contains(seconds) else { return nil }

        let milliseconds: Int
        if match.range(at: 3).location != NSNotFound,
           let millisecondsRange = Range(match.range(at: 3), in: timeStr) {
            let raw = String(timeStr[millisecondsRange])
            let padded = raw.padding(toLength: 3, withPad: "0", startingAt: 0)
            milliseconds = Int(String(padded.prefix(3))) ?? 0
        } else {
            milliseconds = 0
        }
        
        return Double(minutes * 60 + seconds) + Double(milliseconds) / 1000.0
    }
    
    private func formatTimeForTTML(_ seconds: Double) -> String {
        let safeSeconds = max(0, seconds)
        let minutes = Int(safeSeconds / 60)
        let secs = safeSeconds.truncatingRemainder(dividingBy: 60)
        return String(format: "%02d:%06.3f", minutes, secs)
    }
    
    private func isSongInfoLine(_ text: String, lineIndex: Int, allowShortSymbolOnly: Bool = true) -> Bool {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.isEmpty { return false }

        if lineIndex < 10 {
            return isStrictSongInfoLine(trimmedText, allowShortSymbolOnly: allowShortSymbolOnly)
        }

        return isConservativeSongInfoLine(trimmedText)
    }

    private func isStrictSongInfoLine(_ trimmedText: String, allowShortSymbolOnly: Bool = true) -> Bool {
        if allowShortSymbolOnly && isShortSymbolOnlyLine(trimmedText) { return true }
        if matchesCompactedInfoFieldLine(trimmedText) { return true }

        for keyword in strictSongInfoKeywords {
            if containsInfoKeyword(keyword, in: trimmedText) { return true }
        }

        if matchesInfoFieldLine(trimmedText) { return true }

        for symbol in strictInfoSymbols {
            if containsInfoKeyword(symbol, in: trimmedText) { return true }
        }

        if trimmedText.allSatisfy({ $0.isASCII }) && trimmedText.count < 15 {
            let lowercased = trimmedText.lowercased()
            if lowercased.contains("studio") || lowercased.contains("records") ||
               lowercased.contains("label") || lowercased.contains("copyright") {
                return true
            }
        }

        return false
    }

    private func isShortSymbolOnlyLine(_ trimmedText: String) -> Bool {
        guard trimmedText.count <= 8 else { return false }
        return trimmedText.allSatisfy { character in
            character.isWhitespace || character.isPunctuation || character.isSymbol
        }
    }

    private func isConservativeSongInfoLine(_ trimmedText: String) -> Bool {
        for keyword in conservativeSongInfoKeywords {
            if containsInfoKeyword(keyword, in: trimmedText) { return true }
        }

        if bareConservativeInfoFields.contains(trimmedText) {
            return true
        }

        return matchesInfoFieldLine(trimmedText)
    }

    private func containsInfoKeyword(_ keyword: String, in text: String) -> Bool {
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKeyword.isEmpty else { return false }

        let isASCIIWord = trimmedKeyword.unicodeScalars.allSatisfy {
            $0.value < 128 && CharacterSet.alphanumerics.contains($0)
        }

        guard isASCIIWord else {
            return text.localizedCaseInsensitiveContains(trimmedKeyword)
        }

        let escapedKeyword = NSRegularExpression.escapedPattern(for: trimmedKeyword)
        let pattern = "(?i)(?<![A-Z0-9])\(escapedKeyword)(?![A-Z0-9])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return false
        }

        return regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) != nil
    }

    private func matchesInfoFieldLine(_ trimmedText: String) -> Bool {
        let normalizedText = trimmedText.replacingOccurrences(of: "：", with: ":")
        let escapedFields = infoFieldNames.map { NSRegularExpression.escapedPattern(for: $0) }
        let fieldAlternation = escapedFields.joined(separator: "|")
        let colonPatterns = [
            "^\\s*(?:\(fieldAlternation))\\s*[:：]",
            "^\\s*(?:\(fieldAlternation))\\s*[:：].*$"
        ]

        for pattern in colonPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               regex.firstMatch(in: normalizedText, options: [], range: NSRange(normalizedText.startIndex..., in: normalizedText)) != nil {
                return true
            }
        }

        guard let colonIndex = normalizedText.firstIndex(of: ":") else {
            return false
        }

        let compactPrefix = compactInfoText(String(normalizedText[..<colonIndex]))
        if compactPrefix.isEmpty { return false }

        let compactFields = infoFieldNames
            .map(compactInfoText)
            .filter { !$0.isEmpty }

        if compactFields.contains(where: { field in
            guard field.count > 1 else { return false }
            return compactPrefix == field || compactPrefix.contains(field)
        }) {
            return true
        }

        return ["op", "sp", "词", "曲"].contains(compactPrefix)
    }

    private func compactInfoText(_ text: String) -> String {
        text
            .precomposedStringWithCompatibilityMapping
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    private func normalizedLineText(_ lineData: LyricLine, separator: String = "") -> String {
        lineData.segments
            .map(\.text)
            .joined(separator: separator)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isWholeLineSongInfo(_ lineData: LyricLine, lineIndex: Int) -> Bool {
        let compactText = normalizedLineText(lineData)
        let spacedText = normalizedLineText(lineData, separator: " ")
        guard !compactText.isEmpty || !spacedText.isEmpty else { return false }

        if lineIndex < 10 {
            if isStrictSongInfoLine(spacedText) || isStrictSongInfoLine(compactText) {
                return true
            }
        }

        if isConservativeSongInfoLine(spacedText) || isConservativeSongInfoLine(compactText) {
            return true
        }

        if lineData.segments.count == 1,
           let segmentText = lineData.segments.first?.text.trimmingCharacters(in: .whitespacesAndNewlines),
           isSongInfoLine(segmentText, lineIndex: lineIndex) {
            return true
        }

        return false
    }

    private func matchesCompactedInfoFieldLine(_ trimmedText: String) -> Bool {
        let compacted = trimmedText
            .filter { !$0.isWhitespace }
            .replacingOccurrences(of: "：", with: ":")
            .lowercased()

        let prefixes = [
            "lyricsby:",
            "composedby:",
            "musicby:",
            "arrangementby:",
            "producedby:",
            "recordingby:",
            "mixedby:",
            "masteredby:"
        ]
        if prefixes.contains(where: { compacted.hasPrefix($0) }) {
            return true
        }

        return false
    }

    private func reconstructedLineText(_ lineData: LyricLine) -> String {
        var result = ""
        for (index, segment) in lineData.segments.enumerated() {
            if index > 0 && !segment.leadingSpace.isEmpty && !result.hasSuffix(" ") {
                result += segment.leadingSpace
            }
            result += segment.text
            if index < lineData.segments.count - 1 && !segment.trailingSpace.isEmpty && !result.hasSuffix(" ") {
                result += segment.trailingSpace
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isLikelyIntroTitleCreditLine(
        _ lineData: LyricLine,
        lineIndex: Int,
        metadata: [String: String]
    ) -> Bool {
        guard lineIndex < 3 else { return false }

        let reconstructed = reconstructedLineText(lineData)
        let spaced = lineData.segments.map(\.text).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateText = reconstructed.contains("-") || reconstructed.contains("—") || reconstructed.contains("–")
            ? reconstructed
            : spaced

        let dashParts: [String]
        if let separator = [" - ", " — ", " – ", "—", "–"].first(where: { candidateText.contains($0) }) {
            dashParts = candidateText.components(separatedBy: separator)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else if lineData.segments.count >= 3, candidateText.contains("-") {
            dashParts = candidateText.components(separatedBy: "-")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            return false
        }

        guard dashParts.count == 2 else { return false }
        let left = dashParts[0]
        let right = dashParts[1]
        let compactLeft = compactInfoText(left)
        let compactRight = compactInfoText(right)
        guard !compactLeft.isEmpty, !compactRight.isEmpty, compactLeft != compactRight else {
            return false
        }

        // Exact metadata match against [ti:] / [ar:] tags is always an intro header
        let metaTitle = compactInfoText(metadata["title"] ?? "")
        let metaArtist = compactInfoText(metadata["artist"] ?? "")
        if (!metaTitle.isEmpty && (compactLeft == metaTitle || compactRight == metaTitle))
            || (!metaArtist.isEmpty && (compactLeft == metaArtist || compactRight == metaArtist)) {
            return true
        }

        // Heuristic fallback for title - artist lines without [ti:]/[ar:] tags (e.g. "Animal Soul - AURORA")
        guard lineIndex < 2, candidateText.count <= 80, left.count <= 50, right.count <= 50 else {
            return false
        }

        let strippedParens = candidateText.replacingOccurrences(
            of: #"[（\(][^）\)]*[）\)]"#,
            with: "",
            options: .regularExpression
        )
        let forbiddenSentencePunctuation = CharacterSet(charactersIn: ",，。?？!！")
        if strippedParens.rangeOfCharacter(from: forbiddenSentencePunctuation) != nil {
            return false
        }

        let rightWords = right.lowercased().split { $0.isWhitespace }.map(String.init)
        guard rightWords.count <= 6 else { return false }

        let sentenceVerbs: Set<String> = [
            "am", "is", "are", "was", "were", "be", "been", "have", "has", "had",
            "do", "does", "did", "can", "could", "will", "would", "should",
            "don't", "can't", "won't", "didn't", "never", "because"
        ]
        if rightWords.contains(where: { sentenceVerbs.contains($0) }) {
            return false
        }

        return true
    }
    
    private func filterSongInfoLines(_ lyricsData: [LyricLine], metadata: [String: String]) -> [LyricLine] {
        var inLeadingCreditsBlock = true
        return lyricsData.enumerated().compactMap { index, lineData in
            if isLikelyIntroTitleCreditLine(lineData, lineIndex: index, metadata: metadata) {
                return nil
            }

            let effectiveIndex = (inLeadingCreditsBlock && index < 25) ? min(index, 9) : index
            if isWholeLineSongInfo(lineData, lineIndex: effectiveIndex) {
                return nil
            }

            inLeadingCreditsBlock = false
            return lineData
        }
    }

    private func isInstrumentalPlaceholderLyrics(_ lyricsData: [LyricLine]) -> Bool {
        let normalizedLines = lyricsData
            .map { lineData in
                normalizeInstrumentalPlaceholderText(lineData.segments.map(\.text).joined())
            }
            .filter { !$0.isEmpty }

        guard (1...2).contains(normalizedLines.count) else { return false }

        let combinedText = normalizedLines.joined()
        return isInstrumentalPlaceholderText(combinedText)
            || normalizedLines.allSatisfy(isInstrumentalPlaceholderText)
    }

    private func isInstrumentalPlaceholderText(_ normalizedText: String) -> Bool {
        normalizedText == "纯音乐请欣赏"
            || normalizedText == "纯音乐敬请欣赏"
    }

    private func normalizeInstrumentalPlaceholderText(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.unicodeScalars.reduce(into: "") { result, scalar in
            let character = Character(scalar)
            if character.isLetter || character.isNumber {
                result.unicodeScalars.append(scalar)
            }
        }
    }
    
    private func parseLRCLine(_ line: String) -> [LyricLine] {
        let pattern = "\\[(\\d+:\\d{1,2}(?:[\\.,]\\d{1,3})?)\\]([^\\[]*)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        
        let matches = regex.matches(in: line, options: [], range: NSRange(line.startIndex..., in: line))
        if matches.isEmpty { return [] }

        let parsed = matches.compactMap { match -> (time: Double, rawText: String)? in
            guard let timeRange = Range(match.range(at: 1), in: line),
                  let textRange = Range(match.range(at: 2), in: line),
                  let time = parseTimeToSeconds(String(line[timeRange])) else {
                return nil
            }
            return (time, String(line[textRange]))
        }
        guard !parsed.isEmpty else { return [] }

        let nonEmptyTexts = parsed
            .map { $0.rawText.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if parsed.count > 1,
           nonEmptyTexts.count == 1,
           parsed.last?.rawText.trimmingCharacters(in: .whitespaces).isEmpty == false {
            let text = parsed.last?.rawText.trimmingCharacters(in: .whitespaces) ?? ""
            return parsed.map { item in
                LyricLine(segments: [
                    LyricSegment(time: item.time, text: text)
                ])
            }
        }

        var segments: [LyricSegment] = []
        
        for (i, item) in parsed.enumerated() {
            let trimmedText = item.rawText.trimmingCharacters(in: .whitespaces)
            if !trimmedText.isEmpty {
                var segment = LyricSegment(
                    time: item.time,
                    text: trimmedText,
                    leadingSpace: leadingWhitespace(in: item.rawText),
                    trailingSpace: trailingWhitespace(in: item.rawText),
                    endTime: nil,
                    nextLineStart: nil
                )
                
                if i + 1 < parsed.count {
                    let nextText = parsed[i + 1].rawText.trimmingCharacters(in: .whitespaces)
                    if nextText.isEmpty {
                        segment.nextLineStart = parsed[i + 1].time
                    }
                }
                
                segments.append(segment)
            }
        }
        
        return segments.isEmpty ? [] : [LyricLine(segments: segments)]
    }
    
    private func parseTranslationLRC(
        _ content: String,
        stripMetadata: Bool,
        applyOffsetTag: Bool
    ) throws -> [TranslationLine] {
        var translations: [TranslationLine] = []
        var rawOffset: String?
        let lines = content.components(separatedBy: .newlines)
        let timestampPattern = "\\[(\\d+:\\d{1,2}(?:[\\.,]\\d{1,3})?)\\]"

        for (sourceLineIndex, line) in lines.enumerated() {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty { continue }

            let isMetadataLine = metadataPatterns.keys.contains { tag in
                trimmedLine.contains("[\(tag):")
            }
            if isMetadataLine {
                rawOffset = parseLRCMetadata(trimmedLine)["offset"] ?? rawOffset
                continue
            }
            
            guard let regex = try? NSRegularExpression(pattern: timestampPattern, options: []) else {
                continue
            }

            let matches = regex.matches(in: trimmedLine, options: [], range: NSRange(trimmedLine.startIndex..., in: trimmedLine))
            guard let firstMatch = matches.first,
                  let firstMatchRange = Range(firstMatch.range, in: trimmedLine),
                  firstMatchRange.lowerBound == trimmedLine.startIndex,
                  let lastMatch = matches.last,
                  let lastMatchRange = Range(lastMatch.range, in: trimmedLine) else {
                continue
            }

            let text = String(trimmedLine[lastMatchRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }

            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("//") {
                continue
            }
            
            if stripMetadata && isSongInfoLine(text, lineIndex: sourceLineIndex) {
                continue
            }
            
            for match in matches {
                guard let timeRange = Range(match.range(at: 1), in: trimmedLine),
                      let startTime = parseTimeToSeconds(String(trimmedLine[timeRange])) else {
                    continue
                }
                translations.append(TranslationLine(time: startTime, text: text))
            }
        }

        guard applyOffsetTag else { return translations }
        let offset = offsetSeconds(from: rawOffset)
        return translations.map { TranslationLine(time: max(0, $0.time - offset), text: $0.text) }
    }

    /// `[offset:±ms]` in seconds. A positive offset shows lyrics earlier.
    private func offsetSeconds(from rawOffset: String?) -> Double {
        guard let rawOffset, let milliseconds = Double(rawOffset) else { return 0 }
        return milliseconds / 1000
    }

    private func applyingOffset(_ rawOffset: String?, to lyricsData: [LyricLine]) -> [LyricLine] {
        let offset = offsetSeconds(from: rawOffset)
        guard offset != 0 else { return lyricsData }
        return lyricsData.map { line in
            LyricLine(segments: line.segments.map { segment in
                var shifted = segment
                shifted.time = max(0, segment.time - offset)
                shifted.nextLineStart = segment.nextLineStart.map { max(0, $0 - offset) }
                return shifted
            })
        }
    }
    
    private func matchTranslationsToLines(
        lyricsData: [LyricLine],
        translations: [TranslationLine],
        earlyTolerance: Double = 0.8,
        fallbackTolerance: Double = 1.2,
        extendedEarlyTolerance: Double = 8.0
    ) -> [Int: String] {
        guard !lyricsData.isEmpty, !translations.isEmpty else { return [:] }

        var matches: [Int: String] = [:]
        var usedLineIndexes: Set<Int> = []

        for translation in translations {
            let candidates = translationTargetCandidates(
                for: translation.time,
                lyricsData: lyricsData,
                earlyTolerance: earlyTolerance,
                fallbackTolerance: fallbackTolerance,
                extendedEarlyTolerance: extendedEarlyTolerance
            )

            guard let candidate = candidates.first(where: { !usedLineIndexes.contains($0.index) }) else {
                continue
            }

            matches[candidate.index] = translation.text
            usedLineIndexes.insert(candidate.index)
        }

        return matches
    }

    private func translationTargetCandidates(
        for translationTime: Double,
        lyricsData: [LyricLine],
        earlyTolerance: Double,
        fallbackTolerance: Double,
        extendedEarlyTolerance: Double
    ) -> [(index: Int, score: Double)] {
        lyricsData.indices
            .compactMap { index -> (index: Int, score: Double)? in
                guard let lineStart = lyricsData[index].segments.first?.time else { return nil }
                let nextStart = nextLineStart(after: index, in: lyricsData)
                let distance = abs(translationTime - lineStart)
                let lead = lineStart - translationTime
                let isInsideLineWindow = translationTime >= lineStart
                    && (nextStart.map { translationTime < $0 } ?? true)
                let insideLineTolerance = max(fallbackTolerance, 2.5)

                if distance <= 0.02 {
                    return (index, distance)
                }

                if lead > 0, lead <= earlyTolerance {
                    return (index, 10 + lead)
                }

                if isInsideLineWindow, distance <= insideLineTolerance {
                    return (index, 20 + distance)
                }

                if distance <= fallbackTolerance {
                    return (index, 30 + distance)
                }

                if lead > earlyTolerance, lead <= extendedEarlyTolerance {
                    return (index, 70 + lead)
                }

                return nil
            }
            .sorted {
                if $0.score == $1.score {
                    return $0.index < $1.index
                }
                return $0.score < $1.score
            }
    }

    private func nextLineStart(after index: Int, in lyricsData: [LyricLine]) -> Double? {
        guard index + 1 < lyricsData.count else { return nil }
        return lyricsData[index + 1].segments.first?.time
    }
    
    private func detectLyricType(_ lyricsData: [LyricLine]) -> LyricType {
        var charLevelIndicators = 0
        var lineLevelIndicators = 0
        
        for lineData in lyricsData {
            let segments = lineData.segments
            if segments.count > 1 {
                charLevelIndicators += 1
            } else if segments.count == 1 {
                lineLevelIndicators += 1
            }
        }
        
        return lineLevelIndicators > charLevelIndicators ? .line : .char
    }
    
    private func calculateLineEndTimes(_ lyricsData: [LyricLine], fixTimingIssues: Bool = true) -> [LyricLine] {
        var result: [LyricLine] = []
        let count = lyricsData.count
        
        for i in 0..<count {
            let lineData = lyricsData[i]
            guard !lineData.segments.isEmpty else {
                result.append(lineData)
                continue
            }
            
            // A mostly line-timed file can still contain inline word timing.
            // Never collapse those rows to their first word (including ad-libs).
            if lineData.segments.count > 1 {
                let next = i + 1 < count ? lyricsData[i + 1].segments.first?.time : nil
                var timed = lineData
                timed.segments = calculateSegmentEndTimes(lineData.segments, nextLineStart: next)
                result.append(timed)
                continue
            }

            var segment = lineData.segments[0]
            
            if let explicitEnd = segment.nextLineStart {
                let clippedEnd: Double
                if i + 1 < count, !lyricsData[i + 1].segments.isEmpty {
                    let nextLineStart = lyricsData[i + 1].segments[0].time
                    clippedEnd = explicitEnd > nextLineStart ? nextLineStart : explicitEnd
                } else {
                    clippedEnd = explicitEnd
                }
                segment.endTime = max(segment.time, clippedEnd)
            } else if i + 1 < count && !lyricsData[i + 1].segments.isEmpty {
                let nextLineStart = lyricsData[i + 1].segments[0].time
                if fixTimingIssues {
                    let rawDuration = nextLineStart - segment.time
                    let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let textLen = max(1, trimmed.count)
                    let words = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
                    let syllableEstimate: Double
                    if words.count > 1 {
                        syllableEstimate = Double(words.count) * 0.45
                    } else {
                        syllableEstimate = Double(textLen) * 0.35
                    }
                    let estimatedSingingDuration = max(2.5, min(syllableEstimate + 1.2, 8.0))
                    let interludeThreshold: Double = 4.0
                    if rawDuration > estimatedSingingDuration + interludeThreshold {
                        segment.endTime = segment.time + estimatedSingingDuration
                    } else {
                        segment.endTime = max(segment.time, nextLineStart)
                    }
                } else {
                    segment.endTime = max(segment.time, nextLineStart)
                }
            } else {
                let textLen = segment.text.count
                let duration = max(2.0, Double(textLen) * 0.3)
                segment.endTime = segment.time + duration
            }
            
            result.append(LyricLine(
                segments: [segment],
                isDuet: lineData.isDuet,
                backgroundSegments: lineData.backgroundSegments
            ))
        }
        
        return result
    }
    
    private func calculateSegmentEndTimes(
        _ segments: [LyricSegment],
        nextLineStart: Double? = nil,
        defaultDuration: Double = 0.5
    ) -> [LyricSegment] {
        var result: [LyricSegment] = []
        let count = segments.count
        
        for i in 0..<count {
            var segment = segments[i]
            if i + 1 < count {
                segment.endTime = max(segment.time, segments[i + 1].time)
            } else if let explicitEnd = segment.nextLineStart {
                let clippedEnd = nextLineStart.map { explicitEnd > $0 ? $0 : explicitEnd } ?? explicitEnd
                segment.endTime = max(segment.time, clippedEnd)
            } else {
                let textLen = segment.text.count
                let duration = max(defaultDuration, Double(textLen) * 0.2)
                let inferredEnd = segment.time + duration
                if let nextLineStart, inferredEnd > nextLineStart {
                    segment.endTime = max(segment.time, nextLineStart)
                } else {
                    segment.endTime = inferredEnd
                }
            }
            result.append(segment)
        }
        
        return result
    }
    
    // MARK: - Role Inference (Background & Duet)

    private struct SpeakerPrefixMatch {
        let key: String
        let isChorus: Bool
        let isStandalone: Bool
    }

    private func isCreditSpeakerLabel(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if matchesInfoFieldLine("\(trimmed):") || isStrictSongInfoLine("\(trimmed):", allowShortSymbolOnly: false) {
            return true
        }

        let lower = trimmed.lowercased()
        let creditSubstrings = [
            "词", "曲", "编", "录", "混", "母带", "监制", "制作", "发行", "出品",
            "和声", "合声", "和音", "伴唱", "吉他", "钢琴", "贝斯", "贝司", "鼓", "弦乐",
            "键盘", "合成器", "翻译", "版权", "鸣谢", "统筹", "企划", "宣传", "封面",
            "studio", "record", "mix", "master", "vocal", "guitar", "bass", "drum",
            "piano", "synth", "prod", "arrang", "lyric", "music", "compos", "engineer",
            "program", "credit", "copyright", "label", "publish", "chorus", "artist"
        ]
        if creditSubstrings.contains(where: { lower.contains($0) }) {
            return true
        }

        let proseVerbs: Set<Character> = ["说", "问", "唱", "想", "道", "喊", "叫", "叹"]
        if trimmed.count >= 2, let last = trimmed.last, proseVerbs.contains(last) {
            return true
        }

        return false
    }

    private func parseSpeakerPrefix(from lineData: LyricLine) -> SpeakerPrefixMatch? {
        let fullText = reconstructedLineText(lineData)
        guard let colonIndex = fullText.firstIndex(where: { $0 == ":" || $0 == "：" }) else {
            return nil
        }

        let rawLabel = String(fullText[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...12).contains(rawLabel.count) else { return nil }

        let invalidLabelChars = CharacterSet(charactersIn: ",，。?？!！、/@()（）[]【】「」『』《》\"'")
        guard rawLabel.rangeOfCharacter(from: invalidLabelChars) == nil else { return nil }
        guard !rawLabel.allSatisfy({ $0.isNumber }) else { return nil }
        guard !isCreditSpeakerLabel(rawLabel) else { return nil }

        let afterColon = fullText[fullText.index(after: colonIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let key = rawLabel.lowercased()
        let chorusLabels: Set<String> = ["合", "合唱", "齐唱", "众", "all", "both", "chorus", "together"]

        return SpeakerPrefixMatch(
            key: key,
            isChorus: chorusLabels.contains(key),
            isStandalone: afterColon.isEmpty
        )
    }

    private func strippingSpeakerPrefix(from segments: [LyricSegment]) -> [LyricSegment] {
        var result: [LyricSegment] = []
        var foundColon = false

        for segment in segments {
            if !foundColon {
                if let colonIndex = segment.text.firstIndex(where: { $0 == ":" || $0 == "：" }) {
                    foundColon = true
                    let remainder = String(segment.text[segment.text.index(after: colonIndex)...])
                        .trimmingCharacters(in: .whitespaces)
                    if !remainder.isEmpty {
                        var updated = segment
                        updated.text = remainder
                        updated.leadingSpace = ""
                        result.append(updated)
                    }
                }
            } else {
                var updated = segment
                if result.isEmpty {
                    updated.leadingSpace = ""
                }
                result.append(updated)
            }
        }

        return result
    }

    /// Detects multi-speaker duet annotations (`男：/女：/合：`, `Jay：/aMEI：`) and maps them to `v1`/`v2`.
    /// Requires at least 2 distinct valid speaker labels across the song so credits or lone colons never false-trigger.
    private func applySpeakerRoleInference(_ lyricsData: [LyricLine]) -> [LyricLine] {
        let matches = lyricsData.map { parseSpeakerPrefix(from: $0) }
        let distinctKeys = Set(matches.compactMap { $0?.key })
        guard distinctKeys.count >= 2 else { return lyricsData }

        var soloSpeakerOrder: [String] = []
        var currentIsDuet = false
        var output: [LyricLine] = []

        for (index, line) in lyricsData.enumerated() {
            if let match = matches[index] {
                if match.isChorus {
                    currentIsDuet = false
                } else {
                    if let existingIndex = soloSpeakerOrder.firstIndex(of: match.key) {
                        currentIsDuet = (existingIndex % 2 == 1)
                    } else {
                        let newIndex = soloSpeakerOrder.count
                        soloSpeakerOrder.append(match.key)
                        currentIsDuet = (newIndex % 2 == 1)
                    }
                }

                if match.isStandalone {
                    continue
                }

                let stripped = strippingSpeakerPrefix(from: line.segments)
                guard !stripped.isEmpty else { continue }
                var updated = line
                updated.segments = stripped
                updated.isDuet = currentIsDuet
                output.append(updated)
            } else {
                var updated = line
                updated.isDuet = currentIsDuet
                output.append(updated)
            }
        }

        return output.isEmpty ? lyricsData : output
    }

    private func isOpeningRoundBracket(_ ch: Character) -> Bool {
        ch == "(" || ch == "（"
    }

    private func isClosingRoundBracket(_ ch: Character) -> Bool {
        ch == ")" || ch == "）"
    }

    private func isWholeLineRoundBracketed(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3,
              let first = trimmed.first, isOpeningRoundBracket(first),
              let last = trimmed.last, isClosingRoundBracket(last) else {
            return false
        }

        var depth = 0
        for (offset, ch) in trimmed.enumerated() {
            if isOpeningRoundBracket(ch) {
                depth += 1
            } else if isClosingRoundBracket(ch) {
                depth -= 1
                if depth == 0 && offset < trimmed.count - 1 {
                    return false
                }
                if depth < 0 {
                    return false
                }
            }
        }
        return depth == 0
    }

    private func isNonVocalBracketNote(_ innerText: String) -> Bool {
        let normalized = innerText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nonVocalNotes: Set<String> = [
            "间奏", "前奏", "尾奏", "过门", "音乐", "纯音乐",
            "music", "instrumental", "interlude", "intro", "outro", "solo"
        ]
        return nonVocalNotes.contains(normalized)
    }

    private func isSingleCJKCharacter(_ text: String) -> Bool {
        guard text.count == 1, let scalar = text.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x3040...0x30FF).contains(v)
    }

    private func strippingOuterRoundBrackets(from segments: [LyricSegment]) -> [LyricSegment] {
        var result = segments
        // Strip first opening bracket
        for index in result.indices {
            let trimmed = result[index].text.trimmingCharacters(in: .whitespaces)
            if let first = trimmed.first, isOpeningRoundBracket(first) {
                let remaining = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                if remaining.isEmpty {
                    result.remove(at: index)
                } else {
                    result[index].text = remaining
                    result[index].leadingSpace = ""
                }
                break
            }
        }
        // Strip last closing bracket
        for index in result.indices.reversed() {
            let trimmed = result[index].text.trimmingCharacters(in: .whitespaces)
            if let last = trimmed.last, isClosingRoundBracket(last) {
                let remaining = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                if remaining.isEmpty {
                    result.remove(at: index)
                } else {
                    result[index].text = remaining
                    result[index].trailingSpace = ""
                }
                break
            }
        }
        if !result.isEmpty {
            result[0].leadingSpace = ""
            result[result.count - 1].trailingSpace = ""
        }
        return result
    }

    private enum BracketToken {
        case open(LyricSegment, Character)
        case close(LyricSegment, Character)
        case text(LyricSegment)
    }

    private func tokenizeBrackets(in segments: [LyricSegment]) -> [BracketToken] {
        var tokens: [BracketToken] = []
        for segment in segments {
            var buffer = ""
            var isFirstPiece = true

            func flushBuffer(hasFollowing: Bool) {
                guard !buffer.isEmpty else { return }
                let trimmed = buffer.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    var piece = segment
                    piece.text = trimmed
                    piece.leadingSpace = isFirstPiece
                        ? (segment.leadingSpace.isEmpty ? leadingWhitespace(in: buffer) : segment.leadingSpace)
                        : leadingWhitespace(in: buffer)
                    piece.trailingSpace = hasFollowing
                        ? trailingWhitespace(in: buffer)
                        : (segment.trailingSpace.isEmpty ? trailingWhitespace(in: buffer) : segment.trailingSpace)
                    tokens.append(.text(piece))
                }
                buffer = ""
                isFirstPiece = false
            }

            for ch in segment.text {
                if isOpeningRoundBracket(ch) {
                    flushBuffer(hasFollowing: true)
                    tokens.append(.open(segment, ch))
                    isFirstPiece = false
                } else if isClosingRoundBracket(ch) {
                    flushBuffer(hasFollowing: true)
                    tokens.append(.close(segment, ch))
                    isFirstPiece = false
                } else {
                    buffer.append(ch)
                }
            }
            flushBuffer(hasFollowing: false)
        }
        return tokens
    }

    private func normalizeBoundarySpaces(_ segments: [LyricSegment]) -> [LyricSegment] {
        var result = segments.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !result.isEmpty else { return [] }
        result[0].leadingSpace = ""
        result[result.count - 1].trailingSpace = ""
        for i in 0..<(result.count - 1) {
            if !result[i].trailingSpace.isEmpty && !result[i + 1].leadingSpace.isEmpty {
                result[i + 1].leadingSpace = ""
            }
        }
        return result
    }

    private func applyBracketRoleInference(
        _ lyricsData: [LyricLine],
        inferBackgroundVocals: Bool,
        inferDuetVocals: Bool
    ) -> [LyricLine] {
        lyricsData.map { line in
            let fullText = reconstructedLineText(line)
            guard !fullText.isEmpty else { return line }

            // 1. Whole-line round brackets -> duet (v2)
            if isWholeLineRoundBracketed(fullText) {
                guard inferDuetVocals else { return line }
                let inner = String(fullText.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !inner.isEmpty, !isNonVocalBracketNote(inner) else { return line }

                let stripped = strippingOuterRoundBrackets(from: line.segments)
                guard !stripped.isEmpty else { return line }
                var updated = line
                updated.segments = stripped
                updated.isDuet = true
                return updated
            }

            // 2. Inline round brackets -> background vocals (x-bg)
            guard inferBackgroundVocals,
                  fullText.contains(where: isOpeningRoundBracket),
                  fullText.contains(where: isClosingRoundBracket) else {
                return line
            }

            let tokens = tokenizeBrackets(in: line.segments)
            var mainSegments: [LyricSegment] = []
            var bgGroups: [[LyricSegment]] = []
            var pendingOpen: (segment: LyricSegment, char: Character)?
            var pendingInner: [LyricSegment] = []

            func restorePendingToMain() {
                if let open = pendingOpen {
                    var openSeg = open.segment
                    openSeg.text = String(open.char)
                    mainSegments.append(openSeg)
                }
                mainSegments.append(contentsOf: pendingInner)
                pendingOpen = nil
                pendingInner = []
            }

            for token in tokens {
                switch token {
                case .open(let seg, let ch):
                    if pendingOpen != nil {
                        restorePendingToMain()
                    }
                    pendingOpen = (seg, ch)
                    pendingInner = []
                case .close(let seg, let ch):
                    guard let open = pendingOpen else {
                        var closeSeg = seg
                        closeSeg.text = String(ch)
                        mainSegments.append(closeSeg)
                        continue
                    }
                    let innerText = pendingInner.map(\.text).joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if innerText.isEmpty || isSingleCJKCharacter(innerText) || isNonVocalBracketNote(innerText) {
                        var openSeg = open.segment
                        openSeg.text = String(open.char)
                        var closeSeg = seg
                        closeSeg.text = String(ch)
                        mainSegments.append(openSeg)
                        mainSegments.append(contentsOf: pendingInner)
                        mainSegments.append(closeSeg)
                    } else {
                        bgGroups.append(normalizeBoundarySpaces(pendingInner))
                        // Preserve word separation if surrounding text was separated by the removed parenthetical
                        if !mainSegments.isEmpty && mainSegments[mainSegments.count - 1].trailingSpace.isEmpty {
                            mainSegments[mainSegments.count - 1].trailingSpace = " "
                        }
                    }
                    pendingOpen = nil
                    pendingInner = []
                case .text(let seg):
                    if pendingOpen != nil {
                        pendingInner.append(seg)
                    } else {
                        mainSegments.append(seg)
                    }
                }
            }

            if pendingOpen != nil {
                restorePendingToMain()
            }

            let cleanedMain = normalizeBoundarySpaces(mainSegments)
            guard !cleanedMain.isEmpty, !bgGroups.isEmpty else { return line }

            var flattenedBG: [LyricSegment] = []
            for (groupIndex, group) in bgGroups.enumerated() {
                var groupCopy = group
                if groupIndex > 0, !groupCopy.isEmpty {
                    groupCopy[0].leadingSpace = " "
                }
                flattenedBG.append(contentsOf: groupCopy)
            }

            var updated = line
            updated.segments = cleanedMain
            updated.backgroundSegments = normalizeBoundarySpaces(flattenedBG)
            return updated
        }
    }

    private func splitTrailingParentheticalTranslation(_ translation: String) -> (main: String, background: String?) {
        let trimmed = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, isClosingRoundBracket(last) else {
            return (trimmed, nil)
        }

        var depth = 0
        var openIndex: String.Index?
        for idx in trimmed.indices.reversed() {
            let ch = trimmed[idx]
            if isClosingRoundBracket(ch) {
                depth += 1
            } else if isOpeningRoundBracket(ch) {
                depth -= 1
                if depth == 0 {
                    openIndex = idx
                    break
                }
            }
        }

        guard let openIndex, openIndex > trimmed.startIndex else {
            return (trimmed, nil)
        }

        let mainPart = String(trimmed[..<openIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let bgStart = trimmed.index(after: openIndex)
        let bgEnd = trimmed.index(before: trimmed.endIndex)
        let bgPart = String(trimmed[bgStart..<bgEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mainPart.isEmpty, !bgPart.isEmpty else {
            return (trimmed, nil)
        }
        return (mainPart, bgPart)
    }

    private func renderSegmentsXML(_ segments: [LyricSegment]) -> String {
        var xml = ""
        for (segIndex, segment) in segments.enumerated() {
            let begin = formatTimeForTTML(segment.time)
            let end = formatTimeForTTML(segment.endTime ?? segment.time + 0.5)
            let text = escapeXML(segment.text)

            if segIndex > 0 && !segment.leadingSpace.isEmpty {
                xml += escapeXML(segment.leadingSpace)
            }
            xml += "<span begin=\"\(begin)\" end=\"\(end)\">\(text)</span>"
            if segIndex < segments.count - 1 && !segment.trailingSpace.isEmpty {
                xml += escapeXML(segment.trailingSpace)
            }
        }
        return xml
    }

    private func lineTimeRange(for lineData: LyricLine) -> (start: Double, end: Double) {
        let all = lineData.segments + lineData.backgroundSegments
        let start = all.map(\.time).min() ?? lineData.segments[0].time
        let end = all.map { $0.endTime ?? ($0.time + 1.0) }.max() ?? (start + 1.0)
        return (start, max(start, end))
    }

    private func createTTMLStructure(metadata: [String: String], lyricsData: [LyricLine]) -> String {
        var xmlParts: [String] = []
        
        xmlParts.append("<tt xmlns=\"http://www.w3.org/ns/ttml\" xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\" xmlns:amll=\"http://www.example.com/ns/amll\" xmlns:itunes=\"http://music.apple.com/lyric-ttml-internal\">")
        
        xmlParts.append("<head>")
        xmlParts.append("<metadata>")
        xmlParts.append("<ttm:agent type=\"person\" xml:id=\"v1\" />")
        xmlParts.append("<ttm:agent type=\"other\" xml:id=\"v2\" />")
        xmlParts.append("</metadata>")
        xmlParts.append("</head>")
        
        var bodyAttrs: [String] = []
        let allSegments = lyricsData.flatMap { $0.segments + $0.backgroundSegments }
        if let maxEnd = allSegments.map({ $0.endTime ?? $0.time }).max() {
            bodyAttrs.append("dur=\"" + formatTimeForTTML(maxEnd) + "\"")
        }
        
        xmlParts.append("<body" + (bodyAttrs.isEmpty ? "" : " " + bodyAttrs.joined(separator: " ")) + ">")
        
        var divAttrs: [String] = []
        if !allSegments.isEmpty {
            let firstTime = allSegments.map { $0.time }.filter { $0 > 0 }.min() ?? 0
            let lastTime = allSegments.compactMap { $0.endTime ?? $0.time }.max() ?? 0
            divAttrs.append("begin=\"" + formatTimeForTTML(firstTime) + "\"")
            divAttrs.append("end=\"" + formatTimeForTTML(lastTime) + "\"")
        }
        xmlParts.append("<div" + (divAttrs.isEmpty ? "" : " " + divAttrs.joined(separator: " ")) + ">")
        
        for (i, lineData) in lyricsData.enumerated() {
            guard !lineData.segments.isEmpty else { continue }
            
            let range = lineTimeRange(for: lineData)
            let agent = lineData.isDuet ? "v2" : "v1"
            
            xmlParts.append("<p ttm:agent=\"\(agent)\" itunes:key=\"L\(i + 1)\" begin=\"" + formatTimeForTTML(range.start) + "\" end=\"" + formatTimeForTTML(range.end) + "\">")
            xmlParts.append(renderSegmentsXML(lineData.segments))
            
            if !lineData.backgroundSegments.isEmpty {
                xmlParts.append("<span ttm:role=\"x-bg\">")
                xmlParts.append(renderSegmentsXML(lineData.backgroundSegments))
                xmlParts.append("</span>")
            }
            
            xmlParts.append("</p>")
        }
        
        xmlParts.append("</div>")
        xmlParts.append("</body>")
        xmlParts.append("</tt>")
        
        return xmlParts.joined()
    }
    
    private func createTTMLStructureWithTranslation(
        metadata: [String: String],
        lyricsData: [LyricLine],
        translations: [TranslationLine]
    ) -> String {
        var xmlParts: [String] = []
        
        xmlParts.append("<tt xmlns=\"http://www.w3.org/ns/ttml\" xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\" xmlns:amll=\"http://www.example.com/ns/amll\" xmlns:itunes=\"http://music.apple.com/lyric-ttml-internal\">")
        
        xmlParts.append("<head>")
        xmlParts.append("<metadata>")
        xmlParts.append("<ttm:agent type=\"person\" xml:id=\"v1\" />")
        xmlParts.append("<ttm:agent type=\"other\" xml:id=\"v2\" />")
        xmlParts.append("</metadata>")
        xmlParts.append("</head>")
        
        var bodyAttrs: [String] = []
        let allSegments = lyricsData.flatMap { $0.segments + $0.backgroundSegments }
        if let maxEnd = allSegments.map({ $0.endTime ?? $0.time }).max() {
            bodyAttrs.append("dur=\"" + formatTimeForTTML(maxEnd) + "\"")
        }
        
        xmlParts.append("<body" + (bodyAttrs.isEmpty ? "" : " " + bodyAttrs.joined(separator: " ")) + ">")
        
        var divAttrs: [String] = []
        if !allSegments.isEmpty {
            let firstTime = allSegments.map { $0.time }.filter { $0 > 0 }.min() ?? 0
            let lastTime = allSegments.compactMap { $0.endTime ?? $0.time }.max() ?? 0
            divAttrs.append("begin=\"" + formatTimeForTTML(firstTime) + "\"")
            divAttrs.append("end=\"" + formatTimeForTTML(lastTime) + "\"")
        }
        xmlParts.append("<div" + (divAttrs.isEmpty ? "" : " " + divAttrs.joined(separator: " ")) + ">")

        let matchedTranslations = matchTranslationsToLines(lyricsData: lyricsData, translations: translations)
        
        for (i, lineData) in lyricsData.enumerated() {
            guard !lineData.segments.isEmpty else { continue }
            
            let range = lineTimeRange(for: lineData)
            let agent = lineData.isDuet ? "v2" : "v1"
            
            xmlParts.append("<p begin=\"" + formatTimeForTTML(range.start) + "\" end=\"" + formatTimeForTTML(range.end) + "\" ttm:agent=\"\(agent)\" itunes:key=\"L\(i + 1)\">")
            xmlParts.append(renderSegmentsXML(lineData.segments))

            let splitTranslation: (main: String, background: String?)? = matchedTranslations[i].map { trans in
                if !lineData.backgroundSegments.isEmpty {
                    return splitTrailingParentheticalTranslation(trans)
                }
                return (trans, nil)
            }

            if !lineData.backgroundSegments.isEmpty {
                xmlParts.append("<span ttm:role=\"x-bg\">")
                xmlParts.append(renderSegmentsXML(lineData.backgroundSegments))
                if let bgTrans = splitTranslation?.background {
                    xmlParts.append("<span ttm:role=\"x-translation\" xml:lang=\"zh-CN\">\(escapeXML(bgTrans))</span>")
                }
                xmlParts.append("</span>")
            }
            
            if let mainTrans = splitTranslation?.main, !mainTrans.isEmpty {
                let transSpan = "<span ttm:role=\"x-translation\" xml:lang=\"zh-CN\">\(escapeXML(mainTrans))</span>"
                xmlParts.append(transSpan)
            }
            
            xmlParts.append("</p>")
        }
        
        xmlParts.append("</div>")
        xmlParts.append("</body>")
        xmlParts.append("</tt>")
        
        return xmlParts.joined()
    }
    
    private func escapeXML(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "&", with: "&amp;")
        result = result.replacingOccurrences(of: "<", with: "&lt;")
        result = result.replacingOccurrences(of: ">", with: "&gt;")
        result = result.replacingOccurrences(of: "\"", with: "&quot;")
        result = result.replacingOccurrences(of: "'", with: "&apos;")
        return result
    }

    private func leadingWhitespace(in text: String) -> String {
        let prefix = text.prefix { $0 == " " || $0 == "\t" }
        return prefix.isEmpty ? "" : " "
    }

    private func trailingWhitespace(in text: String) -> String {
        let suffix = text.reversed().prefix { $0 == " " || $0 == "\t" }
        return suffix.isEmpty ? "" : " "
    }
}
