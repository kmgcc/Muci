import Foundation

/// The lines a listener reads, without tags or times in them.
public struct LyricsText: Sendable, Equatable {
    public var lines: [String]
    /// Seconds, one per line; nil for a line without a time.
    public var times: [Double?]

    public var text: String { lines.joined(separator: "\n") }
    public static let empty = LyricsText(lines: [], times: [])

    public init(lines: [String], times: [Double?]) {
        self.lines = lines
        self.times = times
    }

    public init(_ text: String, format: LyricsFormat) {
        switch format {
        case .ttml: self = Self.ttml(text)
        case .lrc, .text: self = Self.lrc(text) ?? Self(lines: Self.plainLines(text), times: [])
        }
    }

    // MARK: TTML

    private static func ttml(_ text: String) -> LyricsText {
        let reader = TTMLReader()
        let parser = XMLParser(data: Data(text.utf8))
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        if parser.parse() {
            if !reader.lines.isEmpty { return LyricsText(lines: reader.lines.map(\.0), times: reader.lines.map(\.1)) }
            let body = plainLines(reader.body)
            if !body.isEmpty { return LyricsText(lines: body, times: []) }
        }
        // Broken markup: whatever is left once the tags are gone.
        var stripped = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")] {
            stripped = stripped.replacingOccurrences(of: entity, with: character)
        }
        return LyricsText(lines: plainLines(stripped), times: [])
    }

    private final class TTMLReader: NSObject, XMLParserDelegate {
        var lines: [(String, Double?)] = []
        var body = ""
        private var inBody = false
        private var depth = 0
        private var line = ""
        private var start: Double?

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            switch Self.local(element) {
            case "body": inBody = true
            case "p" where inBody:
                if depth == 0 {
                    line = ""
                    start = ["begin", "time", "start"].lazy.compactMap { attributes[$0].flatMap(LyricsText.seconds) }.first
                        ?? attributes.first { Self.local($0.key) == "begin" }.flatMap { LyricsText.seconds($0.value) }
                }
                depth += 1
            case "br" where depth > 0: line.append("\n")
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            switch Self.local(element) {
            case "body": inBody = false
            case "p" where depth > 0:
                depth -= 1
                if depth == 0 { lines += LyricsText.plainLines(line).map { ($0, start) } }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard inBody else { return }
            body += text
            if depth > 0 { line += text }
        }

        private static func local(_ name: String) -> String { String(name.split(separator: ":").last ?? Substring(name)).lowercased() }
    }

    // MARK: LRC and plain text

    /// nil: no line carries a time.
    private static func lrc(_ text: String) -> LyricsText? {
        var lines: [(String, Double?)] = []
        var timed = false
        for raw in text.components(separatedBy: .newlines) {
            var rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var times: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]"), let time = seconds(String(rest[rest.index(after: rest.startIndex)..<close])) {
                times.append(time)
                rest = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            rest = oneLine(rest)
            guard !rest.isEmpty else { continue }
            timed = timed || !times.isEmpty
            lines += times.isEmpty ? [(rest, nil)] : times.map { (rest, $0) }
        }
        guard timed else { return nil }
        let sorted = lines.enumerated().sorted { a, b in
            let (x, y) = (a.element.1 ?? .infinity, b.element.1 ?? .infinity)
            return x == y ? a.offset < b.offset : x < y
        }
        return LyricsText(lines: sorted.map(\.element.0), times: sorted.map(\.element.1))
    }

    private static func plainLines(_ text: String) -> [String] { text.components(separatedBy: .newlines).map(oneLine).filter { !$0.isEmpty } }

    private static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// `12.5s`, `900ms`, `1:02.3`, `0:01:02.3`.
    private static func seconds(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasSuffix("ms"), let number = Double(value.dropLast(2)) { return max(0, number / 1000) }
        if value.hasSuffix("s"), let number = Double(value.dropLast()) { return max(0, number) }
        let parts = value.split(separator: ":")
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var total = 0.0
        for part in parts {
            guard let number = Double(part) else { return nil }
            total = total * 60 + number
        }
        return max(0, total)
    }
}
