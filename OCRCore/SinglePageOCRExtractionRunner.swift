import Foundation
import FoundationModels
import Vision

struct SinglePageOCRRequest: Sendable {
    let imageURL: URL
    let imageDimensions: String?
    let pageReference: String?
    let customPrompt: String?
    let preprocessingMode: ImagePreprocessingMode
    let stampSuppressionStrength: Double
    let outputFolderURL: URL?
    let skipPreprocessing: Bool
    let reportedProcessedDimensions: String?
    let documentRunID: UUID?
    let pageNumber: Int?
    let totalPages: Int?
    let tileIndex: Int?
    let reportedImageName: String?
    let reportedImagePath: String?

    init(
        imageURL: URL,
        imageDimensions: String? = nil,
        pageReference: String? = nil,
        customPrompt: String? = nil,
        preprocessingMode: ImagePreprocessingMode = .none,
        stampSuppressionStrength: Double = 0.90,
        outputFolderURL: URL? = nil,
        skipPreprocessing: Bool = false,
        reportedProcessedDimensions: String? = nil,
        documentRunID: UUID? = nil,
        pageNumber: Int? = nil,
        totalPages: Int? = nil,
        tileIndex: Int? = nil,
        reportedImageName: String? = nil,
        reportedImagePath: String? = nil
    ) {
        self.imageURL = imageURL
        self.imageDimensions = imageDimensions
        self.pageReference = pageReference
        self.customPrompt = customPrompt
        self.preprocessingMode = preprocessingMode
        self.stampSuppressionStrength = stampSuppressionStrength
        self.outputFolderURL = outputFolderURL
        self.skipPreprocessing = skipPreprocessing
        self.reportedProcessedDimensions = reportedProcessedDimensions
        self.documentRunID = documentRunID
        self.pageNumber = pageNumber
        self.totalPages = totalPages
        self.tileIndex = tileIndex
        self.reportedImageName = reportedImageName
        self.reportedImagePath = reportedImagePath
    }
}

enum SinglePageOCRExtractionError: LocalizedError, Sendable {
    case imageNotFound(URL)
    case modelUnavailable(String)
    case visionUnsupported(String)

    var errorDescription: String? {
        switch self {
        case .imageNotFound(let url):
            "Image file not found at \(url.path)."
        case .modelUnavailable(let description):
            "SystemLanguageModel is not available: \(description)"
        case .visionUnsupported(let variantName):
            "Active model (\(variantName)) does not support .vision."
        }
    }
}

/// UI-free single-page OCR extraction engine backed by `SystemLanguageModel` + `OCRTool` (`getText`).
enum SinglePageOCRExtractionRunner {
    nonisolated static func run(
        _ request: SinglePageOCRRequest,
        onPreprocessed: (@Sendable (PreprocessedImageResult) async -> Void)? = nil
    ) async throws -> OCRRunResult {
        guard FileManager.default.fileExists(atPath: request.imageURL.path) else {
            throw SinglePageOCRExtractionError.imageNotFound(request.imageURL)
        }

        let diagnostics = ModelDiagnostics.current()
        guard diagnostics.isAvailable else {
            throw SinglePageOCRExtractionError.modelUnavailable(diagnostics.availabilityDescription)
        }
        guard diagnostics.supportsVision else {
            throw SinglePageOCRExtractionError.visionUnsupported(diagnostics.variantName)
        }

        let trimmedCustomPrompt = (request.customPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrompt = OCRPromptDefaults.buildUserPrompt(optionalCustomPrompt: trimmedCustomPrompt)
        let trimmedPageRef = (request.pageReference ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceDimensions = request.imageDimensions ?? ImageMetadata.pixelDimensionsDescription(at: request.imageURL)

        var temporaryPreprocessedURL: URL?
        defer {
            if let temporaryPreprocessedURL {
                try? FileManager.default.removeItem(at: temporaryPreprocessedURL)
            }
        }

        let effectiveImageURL: URL
        let effectiveProcessedDimensions: String?

        if request.preprocessingMode == .none || request.skipPreprocessing {
            effectiveImageURL = request.imageURL
            effectiveProcessedDimensions = request.reportedProcessedDimensions ?? sourceDimensions
        } else {
            let processed = try await ImagePreprocessor.processImage(
                at: request.imageURL,
                mode: request.preprocessingMode,
                stampSuppressionStrength: request.stampSuppressionStrength
            )
            try Task.checkCancellation()

            let tempURL = try ImagePreprocessor.writeTemporaryPNG(from: processed.cgImage)
            temporaryPreprocessedURL = tempURL
            effectiveImageURL = tempURL
            effectiveProcessedDimensions = processed.dimensionsDescription

            if let onPreprocessed {
                await onPreprocessed(processed)
            }
        }

        try Task.checkCancellation()

        let ocrTool = OCRTool()
        let session = LanguageModelSession(
            model: .default,
            tools: [ocrTool],
            instructions: OCRPromptDefaults.systemPrompt
        )

        let clock = ContinuousClock()
        let start = clock.now
        let options = GenerationOptions(temperature: 0.0)
        let response = try await session.respond(options: options) {
            effectivePrompt
            Attachment(imageURL: effectiveImageURL).label("document")
        }
        try Task.checkCancellation()

        let elapsed = start.duration(to: clock.now)
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        var toolCalls: [SavedToolCall] = []
        var rawToolOutputs: [String] = []

        for entry in response.transcriptEntries {
            switch entry {
            case .toolCalls(let calls):
                for call in calls {
                    toolCalls.append(
                        SavedToolCall(
                            id: call.id,
                            toolName: call.toolName,
                            argumentsJSON: call.arguments.jsonString
                        )
                    )
                }
            case .toolOutput(let output):
                let combined = output.segments.map(formatSegment).joined(separator: "\n")
                rawToolOutputs.append(combined)
            default:
                break
            }
        }

        let extraction = SavedOCRExtraction(
            id: UUID(),
            createdAt: Date(),
            pageReference: trimmedPageRef.isEmpty ? nil : trimmedPageRef,
            imageName: request.reportedImageName ?? request.imageURL.lastPathComponent,
            imagePath: request.reportedImagePath ?? request.imageURL.path,
            imageDimensions: sourceDimensions,
            preprocessingMode: request.preprocessingMode.rawValue,
            processedImageDimensions: effectiveProcessedDimensions,
            stampSuppressionStrength: request.preprocessingMode.usesInkSuppression ? request.stampSuppressionStrength : nil,
            modelVariant: diagnostics.variantName,
            contextSize: diagnostics.contextSize,
            systemPrompt: OCRPromptDefaults.systemPrompt,
            customPrompt: trimmedCustomPrompt.isEmpty ? nil : trimmedCustomPrompt,
            elapsedSeconds: elapsedSeconds,
            usage: SavedUsage(
                inputTokens: response.usage.input.totalTokenCount,
                cachedInputTokens: response.usage.input.cachedTokenCount,
                outputTokens: response.usage.output.totalTokenCount,
                reasoningTokens: response.usage.output.reasoningTokenCount,
                totalTokens: response.usage.totalTokenCount
            ),
            toolCalls: toolCalls,
            rawToolOutputs: rawToolOutputs,
            finalResponse: response.content,
            documentRunID: request.documentRunID,
            pageNumber: request.pageNumber,
            totalPages: request.totalPages,
            tileIndex: request.tileIndex
        )

        var savedMarkdownURL: URL?
        var savedJSONURL: URL?
        var saveErrorDescription: String?

        if let outputFolder = request.outputFolderURL {
            do {
                let saved = try OCRExtractionStore.writeExtraction(extraction, toFolder: outputFolder)
                savedMarkdownURL = saved.markdownURL
                savedJSONURL = saved.jsonURL
            } catch {
                saveErrorDescription = error.localizedDescription
            }
        }

        return OCRRunResult(
            extraction: extraction,
            elapsedDescription: elapsed.formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated)),
            savedMarkdownURL: savedMarkdownURL,
            savedJSONURL: savedJSONURL,
            saveErrorDescription: saveErrorDescription
        )
    }

    private nonisolated static func formatSegment(_ segment: Transcript.Segment) -> String {
        switch segment {
        case .text(let textSegment):
            return textSegment.content
        case .structure(let structuredSegment):
            return structuredSegment.content.jsonString
        case .attachment(let attachmentSegment):
            return "[Attachment id=\(attachmentSegment.id), label=\(attachmentSegment.label ?? "nil")]"
        @unknown default:
            return "[Unknown segment]"
        }
    }
}
