import CoreGraphics
import Foundation
import ImageIO
import Vision

struct PageContinuityContext: Sendable, Codable, Equatable {
    let sourcePageNumber: Int
    let activeHeading: String?
    let trailingExcerpt: String?
    let openTableHeader: String?

    var isEmpty: Bool {
        activeHeading == nil && trailingExcerpt == nil && openTableHeader == nil
    }

    nonisolated func withoutOpenTableHeader() -> PageContinuityContext {
        PageContinuityContext(
            sourcePageNumber: sourcePageNumber,
            activeHeading: activeHeading,
            trailingExcerpt: trailingExcerpt,
            openTableHeader: nil
        )
    }

    /// Formats a compact (~100-180 token) continuity hint to prepend to the next page's prompt.
    nonisolated func formatPromptContext() -> String? {
        guard !isEmpty else { return nil }

        var bullets: [String] = []
        if let activeHeading {
            bullets.append("- Previous active section: \(activeHeading) (do not repeat or invent this heading unless printed on this page)")
        }
        if let trailingExcerpt {
            bullets.append("- Previous page ended mid-sentence with: \"\(trailingExcerpt)\" (continue smoothly if the top of this page continues that clause/sentence)")
        }
        if let openTableHeader {
            bullets.append("- Previous page ended inside a Markdown table with header: `\(openTableHeader)` (the top of this page appears to continue that table without a repeated header; use the same columns for those leading rows only)")
        }

        return """
        Previous page context (page \(sourcePageNumber); apply only where this page visibly continues from it):
        \(bullets.joined(separator: "\n"))
        """
    }
}

/// Pure-Swift deterministic extractor that summarizes structural continuity from page `k - 1` without extra LLM calls.
enum PageContinuityExtractor {
    struct VisualTextLine: Sendable, Equatable {
        let text: String
        /// Normalized `[0, 1]` coordinates with origin at bottom-left (Vision convention).
        let boundingBox: CGRect
    }

    nonisolated static func extract(from markdown: String, pageNumber: Int) -> PageContinuityContext {
        let fenceStripped = DocumentAssembler.stripStrayCodeFences(in: markdown)
        let rawLines = fenceStripped
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        let contentLines = stripTrailingFooters(from: rawLines.filter { !$0.isEmpty })

        let activeHeading = findLastHeading(in: contentLines)
        let openTableHeader = findTrailingOpenTableHeader(in: contentLines)
        let trailingExcerpt = (openTableHeader == nil) ? findTrailingMidSentenceExcerpt(in: contentLines) : nil

        return PageContinuityContext(
            sourcePageNumber: pageNumber,
            activeHeading: activeHeading,
            trailingExcerpt: trailingExcerpt,
            openTableHeader: openTableHeader
        )
    }

    nonisolated static func isLikelyPageFooterLine(_ line: String) -> Bool {
        let cleaned = stripMarkdownDecorations(line)
        guard !cleaned.isEmpty else { return false }

        // Matches running footers/headers such as:
        // "Page | 7", "P a g e | 80", "Page 12", "Page 170ł", "Page |", "Page 1 of 2",
        // "- 1 -", "[ARMADA]", "ARMADA", "BUILT", "٨RMADA", "Armada Built Pty Ltd",
        // "Major Works Subcontract (QLD)", "Version 1.4 Mar 2021"
        let footerRegexes = [
            #"(?i)^p\s*a\s*g\s*e\s*[\|\:\-]?\s*\d{1,4}(\s+of\s+\d{1,4})?[\p{L}\p{S}]{0,3}$"#,
            #"(?i)^p\s*a\s*g\s*e\s*[\|\:\-]$"#,
            #"^-\s*\d+\s*-$"#,
            #"^\[[A-Z0-9 _-]{2,24}\]$"#,
            #"(?i)^(armada(\s+built(\s+pty\.?\s*ltd\.?)?)?|built|[٨ʌa]rm[a٨ʌ]d[a٨ʌ]|[٨ʌa]ry[٨ʌa]d[٨ʌa])$"#,
            #"(?i)^major\s+works\s+subcontract(\s*\([a-z]{2,4}\))?$"#,
            #"(?i)^version\s+\d+(\.\d+)*\s+[a-z]{3,9}\s+\d{4}$"#
        ]
        for pattern in footerRegexes {
            if cleaned.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    /// Inspects the top region of `imageURL` using Vision to check whether the page visually starts with
    /// headerless continuation table rows rather than a new heading, prose block, or self-headered table.
    nonisolated static func visuallyBeginsWithContinuationTableRow(
        imageURL: URL,
        openTableHeader: String
    ) -> Bool {
        guard tableColumnCount(openTableHeader) >= 2 else {
            return false
        }
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              cgImage.width > 0, cgImage.height > 0 else {
            return false
        }

        let cropHeight = max(1, Int((Double(cgImage.height) * 0.42).rounded()))
        let topRect = CGRect(x: 0, y: 0, width: cgImage.width, height: cropHeight)
        guard let cropped = cgImage.cropping(to: topRect) else {
            return false
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return false
        }

        let observations = request.results ?? []
        let lines: [VisualTextLine] = observations.compactMap { obs in
            guard let text = obs.topCandidates(1).first?.string else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return VisualTextLine(text: trimmed, boundingBox: obs.boundingBox)
        }

        return topRegionLooksLikeContinuationTableRow(lines: lines, openTableHeader: openTableHeader)
    }

    /// Pure-geometry classifier used by `visuallyBeginsWithContinuationTableRow` and unit tests.
    nonisolated static func topRegionLooksLikeContinuationTableRow(
        lines: [VisualTextLine],
        openTableHeader: String
    ) -> Bool {
        let expectedColumns = tableColumnCount(openTableHeader)
        guard expectedColumns >= 2 else { return false }

        // Drop running header lines sitting near the very top edge of the crop.
        let contentLines = lines.filter { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return false }
            if line.boundingBox.midY >= 0.84 && isLikelyPageFooterLine(text) {
                return false
            }
            if line.boundingBox.midY >= 0.88 && text.count <= 60 {
                // Single-line running header such as "Formal Instrument of Agreement".
                return false
            }
            return true
        }
        guard !contentLines.isEmpty else { return false }

        let rows = groupIntoVisualRows(contentLines)
        guard let firstRow = rows.first, !firstRow.isEmpty else { return false }

        let rowJoinedText = firstRow.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        // If the first row already repeats the table header columns, it is not headerless.
        if rowMatchesOpenTableHeader(rowJoinedText, openTableHeader: openTableHeader) {
            return false
        }

        let cells = mergeHorizontalCells(in: firstRow)
        if cells.count == 1 {
            let single = cells[0]
            if startsWithSectionOrAppendixHeading(single.text) {
                return false
            }
            // Allow single-cell continuation only if visibly indented into a right-hand column (e.g. wrapped detail cell).
            return single.boundingBox.minX >= 0.35
        }
        if cells.count >= 3 {
            return true
        }
        if cells.count == 2 {
            let left = cells[0]
            let right = cells[1]
            let gap = right.boundingBox.minX - left.boundingBox.maxX
            // Reject list/clause markers like "(a)   warrants that it has informed itself..."
            if isClauseOrListMarker(left.text) && gap < 0.12 && expectedColumns >= 3 {
                return false
            }
            if isClauseOrListMarker(left.text) && right.boundingBox.maxX > 0.72 && gap < 0.10 {
                return false
            }
            return gap >= 0.03 || right.boundingBox.minX >= 0.38
        }

        return false
    }

    private nonisolated static func stripTrailingFooters(from lines: [String]) -> [String] {
        var result = lines
        // Check up to the last 5 non-empty lines for running footer boilerplate, logos, and rules.
        for _ in 0..<5 {
            guard let last = result.last else { break }
            let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "---" || trimmed == "***" || isLikelyPageFooterLine(trimmed) {
                result.removeLast()
            } else {
                break
            }
        }
        return result
    }

    private nonisolated static func stripMarkdownDecorations(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("#") || s.hasPrefix(">") {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        if (s.hasPrefix("**") && s.hasSuffix("**") && s.count >= 4)
            || (s.hasPrefix("__") && s.hasSuffix("__") && s.count >= 4) {
            s = String(s.dropFirst(2).dropLast(2))
        } else if (s.hasPrefix("*") && s.hasSuffix("*") && s.count >= 2)
            || (s.hasPrefix("_") && s.hasSuffix("_") && s.count >= 2)
            || (s.hasPrefix("`") && s.hasSuffix("`") && s.count >= 2) {
            s = String(s.dropFirst().dropLast())
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func findLastHeading(in lines: [String]) -> String? {
        for line in lines.reversed() {
            if line.hasPrefix("#") {
                let cleaned = line.drop(while: { $0 == "#" || $0 == " " })
                let heading = String(cleaned).trimmingCharacters(in: .whitespaces)
                if !heading.isEmpty && heading.count <= 140 && !isLikelyPageFooterLine(heading) {
                    return String(heading.prefix(120))
                }
            } else if line.range(of: #"^(\d+(\.\d+){0,3}|[a-z]{1,2}\.)\s+[A-Z][A-Za-z0-9 ,&/\-\(\)]{2,80}$"#, options: .regularExpression) != nil {
                return String(line.prefix(120))
            }
        }
        return nil
    }

    private nonisolated static func findTrailingOpenTableHeader(in lines: [String]) -> String? {
        guard let last = lines.last, isTableRow(last) else {
            return nil
        }

        // Walk backward to the start of this trailing table block.
        var idx = lines.count - 1
        while idx > 0 && isTableRow(lines[idx - 1]) {
            idx -= 1
        }

        // A Markdown table has header at `idx` and separator `| --- |` at `idx + 1`.
        guard idx + 1 < lines.count,
              isTableSeparatorRow(lines[idx + 1]),
              tableColumnCount(lines[idx]) >= 2 else {
            return nil
        }
        return String(lines[idx].prefix(180))
    }

    private nonisolated static func findTrailingMidSentenceExcerpt(in lines: [String]) -> String? {
        guard let last = lines.last,
              !isTableRow(last),
              !last.hasPrefix("#") else {
            return nil
        }

        let terminalChars = CharacterSet(charactersIn: ".!?:;)]\"”’'")
        if let lastScalar = last.unicodeScalars.last, terminalChars.contains(lastScalar) {
            return nil
        }

        // Keep last 1-2 lines capped to ~200 characters.
        let tail = lines.suffix(2).joined(separator: " ")
        let normalized = tail.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        if normalized.count <= 200 {
            return normalized
        }
        return "…" + String(normalized.suffix(195))
    }

    private nonisolated static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("|") && trimmed.contains("|") && trimmed.count >= 3
    }

    private nonisolated static func isTableSeparatorRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("|") else { return false }
        return trimmed.range(of: #"^\|(\s*:?-{2,}:?\s*\|)+\s*$"#, options: .regularExpression) != nil
    }

    private nonisolated static func tableColumnCount(_ line: String) -> Int {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("|") else { return 0 }
        let parts = trimmed.split(separator: "|", omittingEmptySubsequences: false)
        return max(0, parts.count - 2)
    }

    private nonisolated static func groupIntoVisualRows(_ lines: [VisualTextLine]) -> [[VisualTextLine]] {
        let sorted = lines.sorted {
            if abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.02 {
                return $0.boundingBox.midY > $1.boundingBox.midY
            }
            return $0.boundingBox.minX < $1.boundingBox.minX
        }

        var rows: [[VisualTextLine]] = []
        for line in sorted {
            if var lastRow = rows.last,
               let anchor = lastRow.first,
               abs(line.boundingBox.midY - anchor.boundingBox.midY) <= 0.025 {
                lastRow.append(line)
                lastRow.sort { $0.boundingBox.minX < $1.boundingBox.minX }
                rows[rows.count - 1] = lastRow
            } else {
                rows.append([line])
            }
        }
        return rows
    }

    private nonisolated static func mergeHorizontalCells(in row: [VisualTextLine]) -> [VisualTextLine] {
        let sorted = row.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
        var cells: [VisualTextLine] = []
        for item in sorted {
            if let prev = cells.last, (item.boundingBox.minX - prev.boundingBox.maxX) < 0.025 {
                let mergedBox = prev.boundingBox.union(item.boundingBox)
                cells[cells.count - 1] = VisualTextLine(text: "\(prev.text) \(item.text)", boundingBox: mergedBox)
            } else {
                cells.append(item)
            }
        }
        return cells
    }

    private nonisolated static func startsWithSectionOrAppendixHeading(_ text: String) -> Bool {
        let cleaned = stripMarkdownDecorations(text)
        let patterns = [
            #"(?i)^(appendix|schedule|part|annexure|section)\s+[a-z0-9]+"#,
            #"(?i)^(formal\s+instrument|general\s+conditions|special\s+conditions|contents|definitions)"#
        ]
        return patterns.contains { cleaned.range(of: $0, options: .regularExpression) != nil }
    }

    private nonisolated static func rowMatchesOpenTableHeader(_ rowText: String, openTableHeader: String) -> Bool {
        let headerCells = openTableHeader
            .split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { $0.count >= 3 }
        guard headerCells.count >= 2 else { return false }
        let normalizedRow = rowText.lowercased()
        let matches = headerCells.filter { normalizedRow.contains($0) }.count
        return matches >= 2
    }

    private nonisolated static func isClauseOrListMarker(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 8 else { return false }
        let patterns = [
            #"^\([a-zA-Z0-9ivxIVX]{1,4}\)$"#,
            #"^[a-zA-Z]{1,3}[\.\)]$"#,
            #"^[•\-\*]$"#
        ]
        return patterns.contains { trimmed.range(of: $0, options: .regularExpression) != nil }
    }
}
