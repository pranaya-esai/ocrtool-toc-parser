import Foundation

enum RepetitionLoopKind: String, Sendable, Equatable {
    case runawayEmptyTableRows
    case repeatedBlock
}

struct RepetitionLoopDetection: Sendable, Equatable {
    let kind: RepetitionLoopKind
    let startLineIndex: Int
    let reason: String
}

/// Detects degenerative LLM repetition loops (verbatim block repeats or runaway empty numbered table rows).
enum RepetitionLoopDetector {
    nonisolated static func detect(in markdown: String) -> RepetitionLoopDetection? {
        let lines = markdown.components(separatedBy: .newlines)

        if let tableLoop = detectRunawayEmptyTableRows(in: lines) {
            return tableLoop
        }
        if let blockLoop = detectRepeatedBlock(in: lines) {
            return blockLoop
        }
        return nil
    }

    /// Trims degenerative loop tail if a retry still reproduces a loop.
    nonisolated static func trimDetectedLoop(in markdown: String) -> String {
        guard let detection = detect(in: markdown) else {
            return markdown
        }
        let lines = markdown.components(separatedBy: .newlines)
        let safePrefix = lines.prefix(max(0, detection.startLineIndex))
        return safePrefix.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func detectRunawayEmptyTableRows(in lines: [String]) -> RepetitionLoopDetection? {
        var streakCount = 0
        var streakStart = 0

        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if isSparseNumericOrEmptyTableRow(trimmed) {
                if streakCount == 0 {
                    streakStart = index
                }
                streakCount += 1
                if streakCount >= 10 {
                    return RepetitionLoopDetection(
                        kind: .runawayEmptyTableRows,
                        startLineIndex: streakStart,
                        reason: "Detected \(streakCount)+ consecutive empty/numbered table rows"
                    )
                }
            } else {
                streakCount = 0
            }
        }
        return nil
    }

    private nonisolated static func isSparseNumericOrEmptyTableRow(_ line: String) -> Bool {
        guard line.hasPrefix("|"), line.contains("|") else { return false }
        // Ignore separator rows like `| --- | --- |`.
        if line.range(of: #"^\|(\s*:?-{2,}:?\s*\|)+\s*$"#, options: .regularExpression) != nil {
            return false
        }
        let cells = line
            .split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if cells.isEmpty {
            return true
        }
        if cells.count == 1, let num = Int(cells[0]), (0...999).contains(num) {
            return true
        }
        return false
    }

    private nonisolated static func detectRepeatedBlock(in lines: [String]) -> RepetitionLoopDetection? {
        var seenLineCounts: [String: Int] = [:]
        var consecutiveRepeatRun = 0
        var runStartIndex = 0

        for (index, rawLine) in lines.enumerated() {
            let normalized = normalizeForRepeatCheck(rawLine)
            guard normalized.count >= 24 else {
                consecutiveRepeatRun = 0
                continue
            }

            let priorCount = seenLineCounts[normalized, default: 0]
            seenLineCounts[normalized] = priorCount + 1

            if priorCount >= 1 {
                if consecutiveRepeatRun == 0 {
                    runStartIndex = index
                }
                consecutiveRepeatRun += 1

                if consecutiveRepeatRun >= 4 {
                    return RepetitionLoopDetection(
                        kind: .repeatedBlock,
                        startLineIndex: runStartIndex,
                        reason: "Detected repeated block of \(consecutiveRepeatRun)+ lines"
                    )
                }
                if priorCount + 1 >= 4 && normalized.count >= 32 {
                    return RepetitionLoopDetection(
                        kind: .repeatedBlock,
                        startLineIndex: index,
                        reason: "Detected line repeated \(priorCount + 1) times"
                    )
                }
            } else {
                consecutiveRepeatRun = 0
            }
        }
        return nil
    }

    private nonisolated static func normalizeForRepeatCheck(_ rawLine: String) -> String {
        var stripped = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        while stripped.hasPrefix("#") {
            stripped.removeFirst()
        }
        return stripped
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }
}
