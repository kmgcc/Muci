//
//  UpdateReleaseNotesDocument.swift
//  kmgccc_player
//
//  The Markdown of a release, as blocks to lay out.
//

import Foundation

struct UpdateReleaseNotesDocument: Equatable, Sendable {
    enum Block: Equatable, Sendable {
        case heading(String)
        /// `level` counts from 0 for an outer list.
        case bullet(String, level: Int)
        case numbered(Int, String)
        case paragraph(String)
    }

    let blocks: [Block]

    /// Reads headings, lists and paragraphs; emphasis, code and links stay in
    /// the text for the view. The release's own title is left out, since the
    /// window already names the version, and so is the section about the
    /// download files.
    init(markdown: String) {
        var blocks: [Block] = []
        var skipsSection = false
        var continuesParagraph = false

        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else {
                continuesParagraph = false
                continue
            }
            if let heading = line.wholeMatch(of: #/(#{1,6})\s+(.+?)\s*#*/#) {
                continuesParagraph = false
                let title = String(heading.output.2)
                skipsSection = title.caseInsensitiveCompare("Files") == .orderedSame
                let namesRelease = heading.output.1.count <= 2 && title.contains(#/\d+\.\d+/#)
                if !skipsSection, !namesRelease { blocks.append(.heading(title)) }
                continue
            }
            guard !skipsSection else { continue }
            if let item = line.wholeMatch(of: #/[-*+•]\s+(.+)/#) {
                continuesParagraph = false
                let indent = rawLine.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                blocks.append(.bullet(String(item.output.1), level: min(2, indent / 2)))
            } else if let item = line.wholeMatch(of: #/(\d{1,3})[.)]\s+(.+)/#), let number = Int(item.output.1) {
                continuesParagraph = false
                blocks.append(.numbered(number, String(item.output.2)))
            } else if line.wholeMatch(of: #/[-*_]{3,}/#) != nil {
                continuesParagraph = false
            } else if continuesParagraph, case .paragraph(let text) = blocks.last {
                blocks[blocks.count - 1] = .paragraph(text + "\n" + line)
            } else {
                blocks.append(.paragraph(line))
                continuesParagraph = true
            }
        }
        self.blocks = blocks
    }
}
