// Adapted from Leser (https://github.com/stefanradermacher/leser), PageReferences.swift,
// Copyright 2026 Stefan Radermacher, licensed under the Apache License, Version 2.0.
// Changes: references into other documents are left out; Korean "12쪽" / "12페이지" added.

import AppKit
import PDFKit

/// Page references in the text of a document that are not links, like "(page 359)",
/// "see page 12", "(p. 7)" or "12쪽 참조", so that they can be previewed and followed like links.
///
/// Only references to the document itself count, and better one missed than one leading to a
/// wrong page: a reference after another work's title, as in "(Smith, Physics, p. 284)", is
/// left alone, and so is a number no page of the document carries. Page numbers are the page
/// labels the PDF sets; a PDF without them counts by the numbers printed on its pages
/// (`PageNumbering`), and a reference is only taken if the page shows the number.
@MainActor
final class PageReferences {
    struct Reference {
        /// Where the reference is on its page, one rectangle per line, in page coordinates.
        let bounds: [CGRect]
        /// The index of the page it names.
        let target: Int
        /// Position in the page's text, identifying the reference on its page.
        let location: Int
    }

    let document: PDFDocument
    let numbering: PageNumbering
    /// The numbering of the pages when the references were found.
    let numberingRevision: Int
    private let ownTitles: [String]
    private var cache: [Int: [Reference]] = [:]

    init(document: PDFDocument) {
        self.document = document
        numbering = PageNumbering.of(document)
        numbering.detect()
        numberingRevision = numbering.revision
        var titles: [String] = []
        if let title = document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String {
            titles.append(title)
        }
        if let url = document.documentURL { titles.append(url.deletingPathExtension().lastPathComponent) }
        ownTitles = titles.map(Self.key(for:)).filter { $0.count >= 3 }
    }

    /// The index of the page with a number, as a reference gives it.
    func pageIndex(forNumber number: Int) -> Int? { numbering.index(ofNumber: number) }

    /// The reference at a point of a page, in page coordinates.
    func reference(at point: CGPoint, on page: PDFPage) -> Reference? {
        references(on: page).first { $0.bounds.contains { $0.insetBy(dx: -1, dy: -1).contains(point) } }
    }

    func references(on page: PDFPage) -> [Reference] {
        let index = document.index(for: page)
        if let cached = cache[index] { return cached }
        let found = find(on: page, index: index)
        cache[index] = found
        return found
    }

    // MARK: - Finding references

    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\d])(pages?|pp?\.|Seiten?|S\.)\s*(\d{1,4})(?:\s*(?:[–-]|and|und|bis|to)\s*(\d{1,4}))?(?![\p{L}\d])"#)

    /// "12쪽", "12-14쪽", "12페이지".
    private static let koreanPattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\d.,])(\d{1,4})(?:\s*[–~-]\s*(\d{1,4}))?\s*(쪽|페이지)"#)

    /// Words before a Korean count that make it a length rather than a reference: "총 300쪽".
    private static let koreanCounts: Set<String> = ["총", "전체", "약", "모두", "전", "분량"]

    /// Brackets and quotes that can open a reference, as in "(see page 12)".
    private static let openings = CharacterSet(charactersIn: "([„“\"'‚‘»«")

    /// Words after which a page reference points into the document itself.
    private static let leadIns: Set<String> = [
        "see", "also", "on", "at", "in", "to", "from", "cf.",
        "siehe", "vgl.", "auf", "ab", "von", "s.a.",
        "den", "dem", "der", "die",
    ]

    private func find(on page: PDFPage, index: Int) -> [Reference] {
        guard let text = page.string, !text.isEmpty else { return [] }
        let string = text as NSString
        let links = page.annotations.filter { $0.type == "Link" }.map(\.bounds)
        var references: [Reference] = []
        var taken: [NSRange] = []

        func add(_ range: NSRange, _ target: Int) {
            guard !taken.contains(where: { NSIntersectionRange($0, range).length > 0 }),
                  let selection = page.selection(for: range)
            else { return }
            let bounds = selection.selectionsByLine().map { $0.bounds(for: page) }.filter { !$0.isEmpty }
            // A reference that is a link already is previewed as a link.
            guard !bounds.isEmpty, !bounds.contains(where: { rect in links.contains { $0.intersects(rect) } })
            else { return }
            taken.append(range)
            references.append(Reference(bounds: bounds, target: target, location: range.location))
        }

        let whole = NSRange(location: 0, length: string.length)
        for match in Self.pattern.matches(in: text, range: whole) {
            let before = string.substring(to: match.range.location)
            let after = string.substring(from: NSMaxRange(match.range))
            let abbreviated = string.substring(with: match.range(at: 1)).hasSuffix(".")
            guard pointsIntoDocument(after: before, abbreviated: abbreviated),
                  !namesAnotherDocument(after: after)
            else { continue }
            // The first number together with the word before it, a second one on its own.
            var parts = [NSRange(location: match.range.location,
                                 length: NSMaxRange(match.range(at: 2)) - match.range.location)]
            if match.range(at: 3).location != NSNotFound { parts.append(match.range(at: 3)) }
            for (number, range) in zip([match.range(at: 2), match.range(at: 3)], parts) {
                guard number.location != NSNotFound,
                      let digits = Int(string.substring(with: number)),
                      let target = pageIndex(forNumber: digits), target != index
                else { continue }
                add(range, target)
            }
        }

        for match in Self.koreanPattern.matches(in: text, range: whole) {
            let before = Self.joined(String(string.substring(to: match.range.location).suffix(20)))
            if let word = before.split(separator: " ").last, Self.koreanCounts.contains(String(word)) { continue }
            guard let first = Int(string.substring(with: match.range(at: 1))),
                  let target = pageIndex(forNumber: first), target != index
            else { continue }
            add(match.range, target)
        }
        return references.sorted { $0.location < $1.location }
    }

    /// Whether the text before a page reference makes it one into this document. A bracket
    /// alone is enough for "(page 12)", not for an abbreviation: "(p. 147)" usually follows
    /// the title of another work, as in "Atlas of the Stars (p. 147)".
    private func pointsIntoDocument(after text: String, abbreviated: Bool) -> Bool {
        let tail = String(text.suffix(120))
        let context = Self.joined(tail)
        let trimmed = context.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last else { return true }

        if "([".contains(last) {
            if !abbreviated { return true }
            // "(p. 12)" at the start of a bracket, with nothing like a title right before it.
            let beforeBracket = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
            guard let word = beforeBracket.split(separator: " ").last else { return true }
            return !(word.first?.isUppercase ?? false) || Self.leadIns.contains(word.lowercased())
        }
        if endsWithOwnTitle(trimmed) { return true }
        if ",:;".contains(last) {
            // "(see section B2, page 61)", but not "(Handbook: Technique, p. 284)".
            let segment = Self.segment(before: String(trimmed.dropLast()))
            if let first = segment.split(separator: " ").first,
               Self.leadIns.contains(first.lowercased()) { return true }
            return endsWithOwnTitle(segment)
        }
        // "see page 12", also right after a bracket or quote: "(see page 12)".
        if let word = trimmed.split(separator: " ").last,
           Self.leadIns.contains(word.trimmingCharacters(in: Self.openings).lowercased()) { return true }
        // At the start of a line after a number or the end of a sentence, as in a heading.
        let line = tail.replacingOccurrences(of: "\r", with: "\n")
        if let lastBreak = line.lastIndex(of: "\n"),
           line[line.index(after: lastBreak)...].allSatisfy(\.isWhitespace),
           !last.isLetter { return true }
        return false
    }

    /// Whether a title follows the reference, as in "page 8 of Field Guide" – a capitalized
    /// title after "of", "in" and the like, unless it is the document's own title.
    private func namesAnotherDocument(after text: String) -> Bool {
        let context = Self.joined(String(text.prefix(80)))
        guard let match = Self.titleAfter.firstMatch(
            in: context, range: NSRange(location: 0, length: (context as NSString).length))
        else { return false }
        let rest = (context as NSString).substring(from: match.range(at: 1).location)
        let words = rest.split(separator: " ").prefix(6).map(String.init)
        // Two capitalized words or a subtitle: rather a title than a section of this document.
        let capitalized = words.prefix { $0.first?.isUppercase == true || ["of", "the", "and"].contains($0) }
        let title = capitalized.joined(separator: " ")
        guard title.contains(":") || capitalized.filter({ $0.first?.isUppercase == true }).count >= 2 else { return false }
        return !isOwnTitle(title)
    }

    private static let titleAfter = try! NSRegularExpression(
        pattern: #"^\s*,?\s*(?:of|from|in|im|aus|der|des)\s+(\p{Lu})"#)

    private func isOwnTitle(_ title: String) -> Bool {
        let key = Self.key(for: title)
        return !key.isEmpty && ownTitles.contains { key == $0 || key.hasSuffix(" " + $0) }
    }

    private func endsWithOwnTitle(_ text: String) -> Bool {
        let normalized = Self.key(for: text)
        return ownTitles.contains { normalized.hasSuffix($0) }
    }

    /// The text from the last opening bracket or sentence end on.
    private static func segment(before text: String) -> String {
        var start = text.startIndex
        if let bracket = text.lastIndex(where: { "([".contains($0) }) {
            start = text.index(after: bracket)
        }
        if let period = text.range(of: ". ", options: .backwards), period.upperBound > start {
            start = period.upperBound
        }
        return text[start...].trimmingCharacters(in: .whitespaces)
    }

    /// A title compared without case, punctuation and line breaks.
    nonisolated static func key(for title: String) -> String {
        joined(title).lowercased()
            .replacingOccurrences(of: #"[^\p{L}\d]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Text over line breaks as one line, with words hyphenated at a break put together again.
    nonisolated static func joined(_ text: String) -> String {
        text.replacingOccurrences(of: #"[-‐­]\s*\n\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }
}
