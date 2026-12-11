import Foundation

struct CompletenessCheckResult: Sendable, Equatable {
    let isComplete: Bool
    let rawWordCount: Int
    let outputWordCount: Int
    let retentionRatio: Double
    let reason: String?
}

/// Checks whether a model's Markdown `finalResponse` retained the text extracted by `getText` (`rawToolOutputs`).
enum ExtractionCompletenessGuard {
    static let defaultMinimumRetentionRatio: Double = 0.85
    static let defaultMinimumRawWordCount: Int = 40
    static let defaultMinimumWordDropCount: Int = 12
    static let defaultIllegibleWordDropThreshold: Int = 40

    /// Evaluates word retention between `rawToolOutputs` and `finalResponse`.
    ///
    /// Triggers when:
    /// 1. `rawWordCount >= minimumRawWordCount`, `retentionRatio < minimumRetentionRatio`, and at least
    ///    `defaultMinimumWordDropCount` words are missing (avoids false positives on sparse cover/divider pages).
    /// 2. `finalResponse` introduces `[illegible]` while dropping at least `defaultIllegibleWordDropThreshold` words
    ///    that `getText` read without `[illegible]`.
    nonisolated static func check(
        rawToolOutputs: [String],
        finalResponse: String,
        minimumRetentionRatio: Double = defaultMinimumRetentionRatio,
        minimumRawWordCount: Int = defaultMinimumRawWordCount
    ) -> CompletenessCheckResult {
        let clampedRatio = max(0.1, min(1.0, minimumRetentionRatio))
        let combinedRaw = rawToolOutputs.joined(separator: "\n")
        let rawWords = countContentWords(in: combinedRaw)
        let outputWords = countContentWords(in: finalResponse)

        guard rawWords > 0 else {
            return CompletenessCheckResult(
                isComplete: true,
                rawWordCount: 0,
                outputWordCount: outputWords,
                retentionRatio: 1.0,
                reason: nil
            )
        }

        let ratio = Double(outputWords) / Double(rawWords)
        let droppedWords = rawWords - outputWords

        if rawWords >= minimumRawWordCount,
           ratio < clampedRatio,
           droppedWords >= defaultMinimumWordDropCount {
            let pct = Int((ratio * 100).rounded())
            return CompletenessCheckResult(
                isComplete: false,
                rawWordCount: rawWords,
                outputWordCount: outputWords,
                retentionRatio: ratio,
                reason: "Low word retention (\(pct)%: \(outputWords)/\(rawWords) words vs getText)"
            )
        }

        let outputHasIllegible = finalResponse.range(of: "[illegible]", options: .caseInsensitive) != nil
        let rawHasIllegible = combinedRaw.range(of: "[illegible]", options: .caseInsensitive) != nil
        if outputHasIllegible && !rawHasIllegible && droppedWords >= defaultIllegibleWordDropThreshold {
            let pct = Int((ratio * 100).rounded())
            return CompletenessCheckResult(
                isComplete: false,
                rawWordCount: rawWords,
                outputWordCount: outputWords,
                retentionRatio: ratio,
                reason: "Introduced [illegible] while omitting \(droppedWords) getText words (\(pct)% retained)"
            )
        }

        return CompletenessCheckResult(
            isComplete: true,
            rawWordCount: rawWords,
            outputWordCount: outputWords,
            retentionRatio: ratio,
            reason: nil
        )
    }

    /// Counts alphanumeric word tokens after stripping Markdown code fences and structural punctuation.
    nonisolated static func countContentWords(in text: String) -> Int {
        let cleaned = DocumentAssembler.stripStrayCodeFences(in: text)
        var count = 0
        var inWord = false

        for scalar in cleaned.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if !inWord {
                    count += 1
                    inWord = true
                }
            } else {
                inWord = false
            }
        }
        return count
    }
}
