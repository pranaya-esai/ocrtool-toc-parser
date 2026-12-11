import CoreGraphics
import Foundation
import ImageIO

struct TileBand: Sendable, Equatable {
    let tileIndex: Int
    let totalTiles: Int
    let yOffset: Int
    let height: Int
    let width: Int
}

struct MaterializedTileSlice: Sendable {
    let tileIndex: Int
    let totalTiles: Int
    let imageURL: URL
    let dimensionsDescription: String

    nonisolated func cleanup() {
        try? FileManager.default.removeItem(at: imageURL)
    }
}

enum PageTilerError: LocalizedError, Sendable {
    case unreadableImage(URL)
    case invalidTileCount(Int)
    case cropFailed(tileIndex: Int)

    var errorDescription: String? {
        switch self {
        case .unreadableImage(let url):
            "Could not load image for tiling at \(url.path)."
        case .invalidTileCount(let count):
            "Tile count must be at least 2 (got \(count))."
        case .cropFailed(let tileIndex):
            "Failed to crop image tile #\(tileIndex)."
        }
    }
}

/// Slices oversized or context-overflowing pages into overlapping horizontal bands and merges tile Markdown outputs.
enum PageTiler {
    static let defaultOverlapRatio: Double = 0.08

    /// Computes horizontal band geometries (top-down `CGImage.cropping(to:)` coordinates) with vertical overlap.
    nonisolated static func computeBands(
        imageWidth: Int,
        imageHeight: Int,
        tileCount: Int,
        overlapRatio: Double = defaultOverlapRatio
    ) -> [TileBand] {
        guard imageWidth > 0, imageHeight > 0, tileCount >= 2 else { return [] }

        let baseHeight = Double(imageHeight) / Double(tileCount)
        let overlapPx = max(8, Int((baseHeight * max(0.0, min(0.25, overlapRatio))).rounded()))

        var bands: [TileBand] = []
        for idx in 0..<tileCount {
            let nominalStart = Int((Double(idx) * baseHeight).rounded())
            let nominalEnd = (idx == tileCount - 1) ? imageHeight : Int((Double(idx + 1) * baseHeight).rounded())

            let yStart = (idx == 0) ? 0 : max(0, nominalStart - overlapPx)
            let yEnd = (idx == tileCount - 1) ? imageHeight : min(imageHeight, nominalEnd + overlapPx)
            let bandHeight = max(1, yEnd - yStart)

            bands.append(
                TileBand(
                    tileIndex: idx + 1,
                    totalTiles: tileCount,
                    yOffset: yStart,
                    height: bandHeight,
                    width: imageWidth
                )
            )
        }
        return bands
    }

    /// Slices the image at `url` into `tileCount` temporary PNG files. Caller must clean up returned files.
    nonisolated static func sliceImageToTemporaryPNGs(
        at url: URL,
        tileCount: Int,
        overlapRatio: Double = defaultOverlapRatio,
        pageNumber: Int
    ) throws -> [MaterializedTileSlice] {
        guard tileCount >= 2 else {
            throw PageTilerError.invalidTileCount(tileCount)
        }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw PageTilerError.unreadableImage(url)
        }

        let bands = computeBands(
            imageWidth: cgImage.width,
            imageHeight: cgImage.height,
            tileCount: tileCount,
            overlapRatio: overlapRatio
        )

        var slices: [MaterializedTileSlice] = []
        do {
            for band in bands {
                let rect = CGRect(x: 0, y: band.yOffset, width: band.width, height: band.height)
                guard let cropped = cgImage.cropping(to: rect) else {
                    throw PageTilerError.cropFailed(tileIndex: band.tileIndex)
                }
                let tempURL = try PDFPageRasterizer.writeTemporaryPNG(
                    from: cropped,
                    prefix: "ocr_p\(pageNumber)_tile\(band.tileIndex)of\(tileCount)"
                )
                slices.append(
                    MaterializedTileSlice(
                        tileIndex: band.tileIndex,
                        totalTiles: band.totalTiles,
                        imageURL: tempURL,
                        dimensionsDescription: "\(cropped.width) × \(cropped.height) px"
                    )
                )
            }
            return slices
        } catch {
            for slice in slices {
                slice.cleanup()
            }
            throw error
        }
    }

    /// Merges Markdown outputs across consecutive overlapping tiles, removing overlap duplicates and repeated table headers.
    nonisolated static func mergeTileMarkdowns(_ segments: [String]) -> String {
        let nonEmpty = segments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return "" }
        if nonEmpty.count == 1 { return nonEmpty[0] }

        var accumulatedLines = nonEmpty[0].components(separatedBy: .newlines)

        for nextSegment in nonEmpty.dropFirst() {
            var nextLines = nextSegment.components(separatedBy: .newlines)
            nextLines = dropLeadingBlankLines(nextLines)

            // 1. If accumulated ends in a Markdown table and nextSegment starts with matching table header + separator, drop the duplicate header.
            if let trailingTableHeader = findTrailingTableHeader(in: accumulatedLines),
               nextLines.count >= 2,
               normalizeLine(nextLines[0]) == normalizeLine(trailingTableHeader),
               isMarkdownTableSeparator(nextLines[1]) {
                nextLines.removeFirst(2)
            }

            // 2. Deduplicate overlapping boundary lines (check k = 8 down to 1).
            let overlapCount = findLineOverlapCount(tailOf: accumulatedLines, headOf: nextLines, maxWindow: 8)
            if overlapCount > 0 {
                nextLines.removeFirst(overlapCount)
            }

            nextLines = dropLeadingBlankLines(nextLines)
            if !nextLines.isEmpty {
                let endsInTable = accumulatedLines.last.map(isTableRow) ?? false
                let startsInTable = nextLines.first.map(isTableRow) ?? false
                if endsInTable && startsInTable {
                    accumulatedLines.append(contentsOf: nextLines)
                } else {
                    if let last = accumulatedLines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                        accumulatedLines.append("")
                    }
                    accumulatedLines.append(contentsOf: nextLines)
                }
            }
        }

        return accumulatedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func mergeTileExtractions(
        _ tileExtractions: [SavedOCRExtraction],
        documentRunID: UUID,
        pageNumber: Int,
        totalPages: Int,
        sourceImageName: String,
        sourceImagePath: String,
        sourceDimensions: String,
        preprocessingMode: ImagePreprocessingMode,
        stampSuppressionStrength: Double,
        customPrompt: String?
    ) -> SavedOCRExtraction {
        let first = tileExtractions[0]
        let mergedMarkdown = mergeTileMarkdowns(tileExtractions.map(\.finalResponse))

        let totalInput = tileExtractions.reduce(0) { $0 + $1.usage.inputTokens }
        let totalCached = tileExtractions.reduce(0) { $0 + $1.usage.cachedInputTokens }
        let totalOutput = tileExtractions.reduce(0) { $0 + $1.usage.outputTokens }
        let totalReasoning = tileExtractions.reduce(0) { $0 + $1.usage.reasoningTokens }
        let totalTokens = tileExtractions.reduce(0) { $0 + $1.usage.totalTokens }
        let totalElapsed = tileExtractions.reduce(0.0) { $0 + $1.elapsedSeconds }
        let tileWarnings = tileExtractions.compactMap(\.completenessWarning)
        let mergedWarning = tileWarnings.isEmpty ? nil : tileWarnings.joined(separator: "; ")

        return SavedOCRExtraction(
            id: UUID(),
            createdAt: Date(),
            pageReference: "\(pageNumber)",
            imageName: sourceImageName,
            imagePath: sourceImagePath,
            imageDimensions: sourceDimensions,
            preprocessingMode: preprocessingMode.rawValue,
            processedImageDimensions: "\(sourceDimensions) (\(tileExtractions.count) tiles)",
            stampSuppressionStrength: preprocessingMode.usesInkSuppression ? stampSuppressionStrength : nil,
            modelVariant: first.modelVariant,
            contextSize: first.contextSize,
            systemPrompt: OCRPromptDefaults.systemPrompt,
            customPrompt: customPrompt,
            elapsedSeconds: totalElapsed,
            usage: SavedUsage(
                inputTokens: totalInput,
                cachedInputTokens: totalCached,
                outputTokens: totalOutput,
                reasoningTokens: totalReasoning,
                totalTokens: totalTokens
            ),
            toolCalls: tileExtractions.flatMap(\.toolCalls),
            rawToolOutputs: tileExtractions.flatMap(\.rawToolOutputs),
            finalResponse: mergedMarkdown,
            documentRunID: documentRunID,
            pageNumber: pageNumber,
            totalPages: totalPages,
            tileIndex: nil,
            completenessWarning: mergedWarning
        )
    }

    private nonisolated static func dropLeadingBlankLines(_ lines: [String]) -> [String] {
        var result = lines
        while let first = result.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            result.removeFirst()
        }
        return result
    }

    private nonisolated static func normalizeLine(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private nonisolated static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("|") && trimmed.contains("|") && trimmed.count >= 3
    }

    private nonisolated static func isMarkdownTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.range(of: #"^\|(\s*:?-{2,}:?\s*\|)+\s*$"#, options: .regularExpression) != nil
    }

    private nonisolated static func findTrailingTableHeader(in lines: [String]) -> String? {
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let last = nonEmpty.last, isTableRow(last) else { return nil }
        var idx = nonEmpty.count - 1
        while idx > 0 && isTableRow(nonEmpty[idx - 1]) {
            idx -= 1
        }
        guard idx + 1 < nonEmpty.count, isMarkdownTableSeparator(nonEmpty[idx + 1]) else {
            return nil
        }
        return nonEmpty[idx]
    }

    private nonisolated static func findLineOverlapCount(
        tailOf first: [String],
        headOf second: [String],
        maxWindow: Int
    ) -> Int {
        let firstNonEmpty = first.map(normalizeLine).filter { !$0.isEmpty }
        let secondNonEmpty = second.map(normalizeLine).filter { !$0.isEmpty }
        let limit = min(maxWindow, min(firstNonEmpty.count, secondNonEmpty.count))
        guard limit > 0 else { return 0 }

        for k in stride(from: limit, through: 1, by: -1) {
            let tailSlice = Array(firstNonEmpty.suffix(k))
            let headSlice = Array(secondNonEmpty.prefix(k))
            if tailSlice == headSlice {
                // Only collapse single-line overlap if the line is meaningful (avoid collapsing short generic lines like "| |").
                if k == 1 && tailSlice[0].count < 18 {
                    continue
                }
                // Map k non-empty lines back to raw index count in `second`.
                var seen = 0
                for (rawIdx, rawLine) in second.enumerated() {
                    if !normalizeLine(rawLine).isEmpty {
                        seen += 1
                        if seen == k {
                            return rawIdx + 1
                        }
                    }
                }
            }
        }
        return 0
    }
}
