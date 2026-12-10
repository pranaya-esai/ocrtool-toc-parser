import Foundation

struct PageContinuityContext: Sendable, Codable, Equatable {
    let sourcePageNumber: Int
    let activeHeading: String?
    let trailingExcerpt: String?
    let openTableHeader: String?

    var isEmpty: Bool {
        activeHeading == nil && trailingExcerpt == nil && openTableHeader == nil
    }

    /// Formats a compact (~100-180 token) continuity hint to prepend to the next page's prompt.
    nonisolated func formatPromptContext() -> String? {
        guard !isEmpty else { return nil }

        var bullets: [String] = []
        if let activeHeading {
            bullets.append("- Previous active section: \(activeHeading)")
        }
        if let trailingExcerpt {
            bullets.append("- Previous page ended mid-sentence with: \"\(trailingExcerpt)\" (continue smoothly if the top of this page continues that clause/sentence)")
        }
        if let openTableHeader {
            bullets.append("- Previous page ended inside a Markdown table with header: `\(openTableHeader)` (if this page starts with continuation table rows, use the same columns)")
        }

        return """
        Previous page context (page \(sourcePageNumber); apply only where this page visibly continues from it):
        \(bullets.joined(separator: "\n"))
        """
    }
}

/// Pure-Swift deterministic extractor that summarizes structural continuity from page `k - 1` without extra LLM calls.
enum PageContinuityExtractor {
    nonisolated static func extract(from markdown: String, pageNumber: Int) -> PageContinuityContext {
        let rawLines = markdown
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
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Matches patterns like "Page | 7", "P a g e | 80", "Page 12 of 95", "- 1 -", "[ARMADA]"
        let footerRegexes = [
            #"(?i)^p\s*a\s*g\s*e\s*[\|\:\-]?\s*\d+(\s+of\s+\d+)?$"#,
            #"^-\s*\d+\s*-$"#,
            #"^\[[A-Z0-9 _-]{2,24}\]$"#
        ]
        for pattern in footerRegexes {
            if trimmed.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private nonisolated static func stripTrailingFooters(from lines: [String]) -> [String] {
        var result = lines
        // Check at most the last 3 non-empty lines for running footer boilerplate.
        for _ in 0..<3 {
            guard let last = result.last else { break }
            if isLikelyPageFooterLine(last) || last == "---" {
                result.removeLast()
            } else {
                break
            }
        }
        return result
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
              isTableSeparatorRow(lines[idx + 1]) else {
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
}
