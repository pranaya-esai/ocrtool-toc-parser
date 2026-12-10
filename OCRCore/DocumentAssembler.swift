import Foundation

struct DocumentAssemblyOptions: Sendable, Equatable {
    var stripOuterCodeFences: Bool = true
    var deduplicateRunningHeadersFooters: Bool = true
    var stitchSplitParagraphs: Bool = true
    var mergeSplitTables: Bool = true
    var includePageAnchors: Bool = true

    init(
        stripOuterCodeFences: Bool = true,
        deduplicateRunningHeadersFooters: Bool = true,
        stitchSplitParagraphs: Bool = true,
        mergeSplitTables: Bool = true,
        includePageAnchors: Bool = true
    ) {
        self.stripOuterCodeFences = stripOuterCodeFences
        self.deduplicateRunningHeadersFooters = deduplicateRunningHeadersFooters
        self.stitchSplitParagraphs = stitchSplitParagraphs
        self.mergeSplitTables = mergeSplitTables
        self.includePageAnchors = includePageAnchors
    }
}

struct AssembledInputPage: Sendable {
    let pageNumber: Int
    let markdown: String
    let printedPageLabel: String?

    init(pageNumber: Int, markdown: String, printedPageLabel: String? = nil) {
        self.pageNumber = pageNumber
        self.markdown = markdown
        self.printedPageLabel = printedPageLabel
    }
}

/// Deterministic post-processor that cleans page artifacts and stitches cross-page prose and tables.
enum DocumentAssembler {
    private struct PreparedPage {
        let pageNumber: Int
        var lines: [String]
        var printedPageLabel: String?
    }

    nonisolated static func assemble(
        pages: [AssembledInputPage],
        options: DocumentAssemblyOptions = DocumentAssemblyOptions()
    ) -> String {
        guard !pages.isEmpty else { return "" }

        let sorted = pages.sorted { $0.pageNumber < $1.pageNumber }
        var prepared: [PreparedPage] = sorted.map { page in
            var raw = page.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if options.stripOuterCodeFences {
                raw = stripStrayCodeFences(in: raw)
            }
            var lines = raw.components(separatedBy: .newlines)
            lines = trimBlankEdgeLines(lines)
            let detectedLabel = page.printedPageLabel ?? detectPrintedPageLabel(in: lines)
            return PreparedPage(pageNumber: page.pageNumber, lines: lines, printedPageLabel: detectedLabel)
        }

        if options.deduplicateRunningHeadersFooters {
            let repeatedEdgeKeys = detectRepeatedEdgeLines(in: prepared)
            for idx in prepared.indices {
                prepared[idx].lines = stripEdgeBoilerplate(
                    from: prepared[idx].lines,
                    repeatedEdgeKeys: repeatedEdgeKeys
                )
            }
        }

        // Assemble blocks sequentially across pages.
        var outputChunks: [String] = []
        var previousPageNumber: Int?

        for page in prepared {
            let isAdjacent = previousPageNumber.map { page.pageNumber == $0 + 1 } ?? false
            let anchor = makeAnchor(pageNumber: page.pageNumber, printedPageLabel: page.printedPageLabel)

            var currentLines = trimBlankEdgeLines(page.lines)
            guard !currentLines.isEmpty else {
                if options.includePageAnchors {
                    outputChunks.append(anchor)
                }
                previousPageNumber = page.pageNumber
                continue
            }

            // 1. Check cross-page Markdown table merge.
            if isAdjacent,
               options.mergeSplitTables,
               !outputChunks.isEmpty,
               canMergeTables(previousChunk: outputChunks[outputChunks.count - 1], nextLines: currentLines) {
                var prevLines = outputChunks[outputChunks.count - 1].components(separatedBy: .newlines)
                if let prevHeader = findTrailingTableHeader(in: prevLines),
                   currentLines.count >= 2,
                   normalizeWhitespace(currentLines[0]) == normalizeWhitespace(prevHeader),
                   isTableSeparatorRow(currentLines[1]) {
                    currentLines.removeFirst(2)
                }

                // Consume contiguous leading table rows from currentLines and append directly to prevLines.
                var mergedRowCount = 0
                while mergedRowCount < currentLines.count && isTableRow(currentLines[mergedRowCount]) {
                    mergedRowCount += 1
                }
                if mergedRowCount > 0 {
                    prevLines.append(contentsOf: currentLines.prefix(mergedRowCount))
                    outputChunks[outputChunks.count - 1] = prevLines.joined(separator: "\n")
                    currentLines.removeFirst(mergedRowCount)
                    currentLines = trimBlankEdgeLines(currentLines)

                    if options.includePageAnchors {
                        let tableNote = makeAnchor(
                            pageNumber: page.pageNumber,
                            printedPageLabel: page.printedPageLabel,
                            note: "continued table above"
                        )
                        if currentLines.isEmpty {
                            outputChunks.append(tableNote)
                        } else {
                            outputChunks.append(tableNote + "\n\n" + currentLines.joined(separator: "\n"))
                        }
                    } else if !currentLines.isEmpty {
                        outputChunks.append(currentLines.joined(separator: "\n"))
                    }
                    previousPageNumber = page.pageNumber
                    continue
                }
            }

            // 2. Check cross-page mid-sentence / hyphenation paragraph stitch.
            if isAdjacent,
               options.stitchSplitParagraphs,
               !outputChunks.isEmpty,
               canStitchParagraph(previousChunk: outputChunks[outputChunks.count - 1], nextLines: currentLines) {
                var prevLines = outputChunks[outputChunks.count - 1].components(separatedBy: .newlines)
                let lastPrevIdx = prevLines.count - 1
                let tailLine = prevLines[lastPrevIdx].trimmingCharacters(in: .whitespaces)
                let firstNextLine = currentLines[0].trimmingCharacters(in: .whitespaces)

                let inlineAnchor = options.includePageAnchors ? " \(anchor) " : " "

                if tailLine.hasSuffix("-"),
                   let firstChar = firstNextLine.first,
                   firstChar.isLowercase {
                    // Rejoin hyphenated word split across page boundary.
                    let stem = String(tailLine.dropLast())
                    let split = firstNextLine.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                    let secondHalf = String(split[0])
                    let remainder = split.count > 1 ? " " + String(split[1]) : ""
                    prevLines[lastPrevIdx] = stem + secondHalf + (options.includePageAnchors ? " \(anchor)" : "") + remainder
                } else {
                    prevLines[lastPrevIdx] = tailLine + inlineAnchor + firstNextLine
                }

                // Append remaining lines of the first paragraph until a blank line or block boundary.
                currentLines.removeFirst()
                while let next = currentLines.first {
                    let trimmed = next.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || startsNewMarkdownBlock(trimmed) {
                        break
                    }
                    prevLines.append(next)
                    currentLines.removeFirst()
                }

                outputChunks[outputChunks.count - 1] = prevLines.joined(separator: "\n")
                currentLines = trimBlankEdgeLines(currentLines)
                if !currentLines.isEmpty {
                    outputChunks.append(currentLines.joined(separator: "\n"))
                }
                previousPageNumber = page.pageNumber
                continue
            }

            // 3. Normal page separator / anchor.
            let body = currentLines.joined(separator: "\n")
            if options.includePageAnchors {
                outputChunks.append(anchor + "\n\n" + body)
            } else {
                outputChunks.append(body)
            }
            previousPageNumber = page.pageNumber
        }

        return outputChunks.joined(separator: "\n\n---\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Code Fences & Printed Page Labels

    nonisolated static func stripStrayCodeFences(in markdown: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        let filtered = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "```" { return false }
            if trimmed.range(of: #"^```(markdown|md|text)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                return false
            }
            return true
        }
        return filtered.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func detectPrintedPageLabel(in lines: [String]) -> String? {
        let nonEmpty = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return nil }

        let edgeCandidates = Array(nonEmpty.prefix(3)) + Array(nonEmpty.suffix(3))
        for raw in edgeCandidates.reversed() {
            let stripped = stripHeadingMarkers(raw)
            if isPrintedPageNumberLine(stripped) {
                return stripped
            }
        }
        return nil
    }

    // MARK: - Running Header / Footer Deduplication

    private nonisolated static func detectRepeatedEdgeLines(in pages: [PreparedPage]) -> Set<String> {
        guard pages.count >= 3 else { return [] }
        let threshold = max(3, Int(ceil(Double(pages.count) * 0.60)))
        var pageCounts: [String: Int] = [:]

        for page in pages {
            let nonEmpty = page.lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let edgeLines = Array(nonEmpty.prefix(3)) + Array(nonEmpty.suffix(3))
            var seenOnThisPage = Set<String>()
            for line in edgeLines {
                let key = normalizeEdgeKey(line)
                if !key.isEmpty && key.count <= 90 && !isTableRow(line) {
                    seenOnThisPage.insert(key)
                }
            }
            for key in seenOnThisPage {
                pageCounts[key, default: 0] += 1
            }
        }

        return Set(pageCounts.filter { $0.value >= threshold }.map(\.key))
    }

    private nonisolated static func stripEdgeBoilerplate(
        from lines: [String],
        repeatedEdgeKeys: Set<String>
    ) -> [String] {
        var result = trimBlankEdgeLines(lines)
        guard !result.isEmpty else { return result }

        // Remove explicit printed page-number lines anywhere within the top 3 or bottom 3 non-empty lines,
        // even if a logo/header line sits above or below them.
        let topLimit = min(3, result.count)
        var topIndicesToRemove = Set<Int>()
        var nonEmptySeen = 0
        for idx in result.indices where nonEmptySeen < topLimit {
            let trimmed = result[idx].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            nonEmptySeen += 1
            if isPrintedPageNumberLine(stripHeadingMarkers(trimmed)) {
                topIndicesToRemove.insert(idx)
            }
        }

        var bottomIndicesToRemove = Set<Int>()
        nonEmptySeen = 0
        for idx in result.indices.reversed() where nonEmptySeen < 3 {
            let trimmed = result[idx].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            nonEmptySeen += 1
            if isPrintedPageNumberLine(stripHeadingMarkers(trimmed)) {
                bottomIndicesToRemove.insert(idx)
            }
        }

        let allPageNumRemovals = topIndicesToRemove.union(bottomIndicesToRemove)
        if !allPageNumRemovals.isEmpty {
            result = result.enumerated()
                .filter { !allPageNumRemovals.contains($0.offset) }
                .map(\.element)
        }

        // Strip up to 3 leading repeated-header boilerplate lines.
        for _ in 0..<3 {
            result = trimBlankEdgeLines(result)
            guard let first = result.first else { break }
            if isRemovableEdgeLine(first, repeatedEdgeKeys: repeatedEdgeKeys) {
                result.removeFirst()
            } else {
                break
            }
        }

        // Strip up to 3 trailing repeated-footer boilerplate lines.
        for _ in 0..<3 {
            result = trimBlankEdgeLines(result)
            guard let last = result.last else { break }
            if isRemovableEdgeLine(last, repeatedEdgeKeys: repeatedEdgeKeys) {
                result.removeLast()
            } else {
                break
            }
        }

        return trimBlankEdgeLines(result)
    }

    private nonisolated static func isRemovableEdgeLine(
        _ line: String,
        repeatedEdgeKeys: Set<String>
    ) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "---" else { return false }
        let stripped = stripHeadingMarkers(trimmed)
        if isPrintedPageNumberLine(stripped) || PageContinuityExtractor.isLikelyPageFooterLine(stripped) {
            return true
        }
        return repeatedEdgeKeys.contains(normalizeEdgeKey(trimmed))
    }

    private nonisolated static func isPrintedPageNumberLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let patterns = [
            #"(?i)^p\s*a\s*g\s*e\s*[\|\:\-]?\s*\d+(\s+of\s+\d+)?$"#,
            #"^-\s*\d+\s*-$"#,
            #"^(?i)page\s+\d+\s+of\s+\d+$"#
        ]
        return patterns.contains { trimmed.range(of: $0, options: .regularExpression) != nil }
    }

    private nonisolated static func normalizeEdgeKey(_ line: String) -> String {
        let stripped = stripHeadingMarkers(line)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.lowercased()
    }

    private nonisolated static func stripHeadingMarkers(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix("#") {
            s.removeFirst()
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Table Merging & Paragraph Stitching

    private nonisolated static func canMergeTables(previousChunk: String, nextLines: [String]) -> Bool {
        let prevLines = trimBlankEdgeLines(previousChunk.components(separatedBy: .newlines))
        guard let lastPrev = prevLines.last, isTableRow(lastPrev),
              let firstNext = nextLines.first, isTableRow(firstNext) else {
            return false
        }
        return tableColumnCount(lastPrev) == tableColumnCount(firstNext) && tableColumnCount(lastPrev) > 0
    }

    private nonisolated static func canStitchParagraph(previousChunk: String, nextLines: [String]) -> Bool {
        let prevLines = trimBlankEdgeLines(previousChunk.components(separatedBy: .newlines))
        guard let lastPrev = prevLines.last?.trimmingCharacters(in: .whitespaces),
              let firstNext = nextLines.first?.trimmingCharacters(in: .whitespaces),
              !lastPrev.isEmpty, !firstNext.isEmpty else {
            return false
        }

        if lastPrev == "---" || lastPrev.hasPrefix("#") || isTableRow(lastPrev) || lastPrev.hasPrefix("<!--") {
            return false
        }
        if startsNewMarkdownBlock(firstNext) {
            return false
        }

        let terminalChars = CharacterSet(charactersIn: ".!?:;)]\"”’'")
        if let lastScalar = lastPrev.unicodeScalars.last, terminalChars.contains(lastScalar) {
            return false
        }

        return true
    }

    private nonisolated static func startsNewMarkdownBlock(_ line: String) -> Bool {
        if line.hasPrefix("#") || line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") || line.hasPrefix(">") || line.hasPrefix("|") || line == "---" {
            return true
        }
        if line.hasPrefix("[Signature") || line.hasPrefix("[Stamp") || line.hasPrefix("<!--") {
            return true
        }
        // Numbered/lettered clauses or sub-items: "1.", "1.2", "(a)", "a.", "(ii)"
        let blockStartPatterns = [
            #"^\d+(\.\d+)*[\.\)]?\s+"#,
            #"^\([a-zA-Z0-9ivxIVX]{1,4}\)\s+"#,
            #"^[a-zA-Z]{1,2}\.\s+"#
        ]
        return blockStartPatterns.contains { line.range(of: $0, options: .regularExpression) != nil }
    }

    private nonisolated static func makeAnchor(
        pageNumber: Int,
        printedPageLabel: String?,
        note: String? = nil
    ) -> String {
        var parts = ["pdf_page: \(pageNumber)"]
        if let printedPageLabel, !printedPageLabel.isEmpty {
            let escaped = printedPageLabel.replacingOccurrences(of: "\"", with: "\\\"")
            parts.append("printed_page: \"\(escaped)\"")
        }
        if let note, !note.isEmpty {
            parts.append("note: \"\(note)\"")
        }
        return "<!-- \(parts.joined(separator: " | ")) -->"
    }

    private nonisolated static func trimBlankEdgeLines(_ lines: [String]) -> [String] {
        var result = lines
        while let first = result.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            result.removeFirst()
        }
        while let last = result.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            result.removeLast()
        }
        return result
    }

    private nonisolated static func normalizeWhitespace(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private nonisolated static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("|") && trimmed.contains("|") && trimmed.count >= 3
    }

    private nonisolated static func isTableSeparatorRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.range(of: #"^\|(\s*:?-{2,}:?\s*\|)+\s*$"#, options: .regularExpression) != nil
    }

    private nonisolated static func tableColumnCount(_ line: String) -> Int {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("|") else { return 0 }
        let parts = trimmed.split(separator: "|", omittingEmptySubsequences: false)
        // A row like "| a | b |" has leading and trailing empty elements around "|".
        return max(0, parts.count - 2)
    }

    private nonisolated static func findTrailingTableHeader(in lines: [String]) -> String? {
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let last = nonEmpty.last, isTableRow(last) else { return nil }
        var idx = nonEmpty.count - 1
        while idx > 0 && isTableRow(nonEmpty[idx - 1]) {
            idx -= 1
        }
        guard idx + 1 < nonEmpty.count, isTableSeparatorRow(nonEmpty[idx + 1]) else {
            return nil
        }
        return nonEmpty[idx]
    }
}
