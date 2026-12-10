import AppKit
import Foundation
import FoundationModels
import Observation
import UniformTypeIdentifiers
import Vision

struct ModelDiagnostics: Sendable {
    let variantName: String
    let isCore3: Bool
    let isCoreAdvanced3: Bool
    let contextSize: Int
    let supportsVision: Bool
    let supportsToolCalling: Bool
    let supportsGuidedGeneration: Bool
    let supportsReasoning: Bool
    let availabilityDescription: String
    let isAvailable: Bool

    static func current() -> ModelDiagnostics {
        let model = SystemLanguageModel.default
        let availabilityDescription: String
        let isAvailable: Bool

        switch model.availability {
        case .available:
            availabilityDescription = "Available"
            isAvailable = true
        case .unavailable(let reason):
            availabilityDescription = "Unavailable (\(reason))"
            isAvailable = false
        }

        return ModelDiagnostics(
            variantName: model.variant.displayName,
            isCore3: model.variant == .core3,
            isCoreAdvanced3: model.variant == .coreAdvanced3,
            contextSize: model.contextSize,
            supportsVision: model.capabilities.contains(.vision),
            supportsToolCalling: model.capabilities.contains(.toolCalling),
            supportsGuidedGeneration: model.capabilities.contains(.guidedGeneration),
            supportsReasoning: model.capabilities.contains(.reasoning),
            availabilityDescription: availabilityDescription,
            isAvailable: isAvailable
        )
    }
}

struct OCRRunResult: Sendable {
    let extraction: SavedOCRExtraction
    let elapsedDescription: String
    let savedMarkdownURL: URL?
    let savedJSONURL: URL?
}

@Observable
@MainActor
final class OCRDiagnosticsViewModel {
    var diagnostics: ModelDiagnostics = .current()
    var systemPromptTokenCount: Int?
    var selectedImageURL: URL?
    var selectedImage: NSImage?
    var previewImage: NSImage?
    var imageDimensions: String?
    var processedImageDimensions: String?
    var preprocessingMode: ImagePreprocessingMode = .none {
        didSet {
            if preprocessingMode != .none {
                lastActivePreprocessingMode = preprocessingMode
            }
            if oldValue != preprocessingMode {
                if preprocessingMode != .none {
                    showPreprocessedPreview = true
                }
                schedulePreviewRefresh()
            }
        }
    }
    var stampSuppressionStrength: Double = 0.90 {
        didSet {
            if abs(oldValue - stampSuppressionStrength) > 0.001,
               preprocessingMode.usesInkSuppression {
                showPreprocessedPreview = true
                schedulePreviewRefresh()
            }
        }
    }
    var showPreprocessedPreview: Bool = true
    var isPreprocessing = false
    var pageReference: String = ""
    var optionalCustomPrompt: String = ""
    var autoSaveEnabled: Bool = true
    var customOutputFolderURL: URL? = OCRExtractionStore.resolveSavedOutputFolder()
    var isRunning = false
    var result: OCRRunResult?
    var errorMessage: String?
    var saveStatusMessage: String?

    @ObservationIgnored
    private var lastActivePreprocessingMode: ImagePreprocessingMode = .clarity
    @ObservationIgnored
    private var previewTask: Task<Void, Never>?
    @ObservationIgnored
    private var previewNeedsRefresh = false
    @ObservationIgnored
    private var ocrTask: Task<Void, Never>?
    @ObservationIgnored
    private var activeRunID: UUID?

    var isPreprocessingEnabled: Bool {
        get { preprocessingMode != .none }
        set {
            if newValue {
                if preprocessingMode == .none {
                    preprocessingMode = lastActivePreprocessingMode
                }
            } else {
                preprocessingMode = .none
            }
        }
    }

    var activeFilterPreset: ImagePreprocessingMode {
        get { preprocessingMode == .none ? lastActivePreprocessingMode : preprocessingMode }
        set {
            lastActivePreprocessingMode = newValue
            preprocessingMode = newValue
        }
    }

    var displayedImage: NSImage? {
        if preprocessingMode != .none, showPreprocessedPreview, let previewImage {
            return previewImage
        }
        return selectedImage
    }

    var effectiveOutputFolderURL: URL? {
        customOutputFolderURL ?? (try? OCRExtractionStore.defaultContainerOutputFolder())
    }

    var effectiveOutputFolderLabel: String {
        if let custom = customOutputFolderURL {
            return custom.path
        }
        return "App Documents/OCRExtractions"
    }

    func refreshDiagnostics() {
        diagnostics = .current()
        Task {
            let instructions = Instructions(OCRPromptDefaults.systemPrompt)
            systemPromptTokenCount = try? await SystemLanguageModel.default.tokenCount(for: instructions)
        }
    }

    func selectOutputFolder(url: URL) {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            errorMessage = nil
            try OCRExtractionStore.saveOutputFolderBookmark(for: url)
            customOutputFolderURL = OCRExtractionStore.resolveSavedOutputFolder() ?? url
            saveStatusMessage = "Auto-save folder set to \(url.lastPathComponent)."
        } catch {
            errorMessage = "Could not save folder permission: \(error.localizedDescription)"
        }
    }

    func resetOutputFolderToDefault() {
        OCRExtractionStore.clearSavedOutputFolder()
        customOutputFolderURL = nil
        saveStatusMessage = "Auto-save folder reset to App Documents/OCRExtractions."
    }

    func selectImage(url: URL) {
        previewTask?.cancel()
        previewTask = nil
        previewNeedsRefresh = false
        errorMessage = nil
        saveStatusMessage = nil
        result = nil
        previewImage = nil
        processedImageDimensions = nil

        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard let image = NSImage(contentsOf: url) else {
            errorMessage = "Could not load image at \(url.path)."
            return
        }

        selectedImageURL = url
        selectedImage = image
        if let rep = image.representations.first {
            imageDimensions = "\(rep.pixelsWide) × \(rep.pixelsHigh) px"
        } else {
            imageDimensions = "\(Int(image.size.width)) × \(Int(image.size.height)) pt"
        }

        schedulePreviewRefresh()
    }

    private func schedulePreviewRefresh() {
        guard selectedImageURL != nil, preprocessingMode != .none else {
            previewTask?.cancel()
            previewTask = nil
            previewNeedsRefresh = false
            isPreprocessing = false
            previewImage = nil
            processedImageDimensions = nil
            return
        }

        if previewTask != nil {
            previewNeedsRefresh = true
            return
        }

        previewTask = Task {
            await runPreviewLoop()
        }
    }

    private func runPreviewLoop() async {
        defer {
            previewTask = nil
            isPreprocessing = false
        }

        repeat {
            previewNeedsRefresh = false
            guard let imageURL = selectedImageURL, preprocessingMode != .none else {
                previewImage = nil
                processedImageDimensions = nil
                return
            }

            let mode = preprocessingMode
            let strength = stampSuppressionStrength
            isPreprocessing = true

            await renderPreviewOnce(url: imageURL, mode: mode, strength: strength)
        } while previewNeedsRefresh && !Task.isCancelled
    }

    private func renderPreviewOnce(url imageURL: URL, mode: ImagePreprocessingMode, strength: Double) async {
        let didAccess = imageURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                imageURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let processed = try await ImagePreprocessor.processImage(
                at: imageURL,
                mode: mode,
                stampSuppressionStrength: strength
            )
            guard !Task.isCancelled else { return }

            let size = NSSize(width: processed.pixelWidth, height: processed.pixelHeight)
            previewImage = NSImage(cgImage: processed.cgImage, size: size)
            processedImageDimensions = processed.dimensionsDescription
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            previewImage = nil
            processedImageDimensions = nil
            errorMessage = "Pre-processing preview failed: \(error.localizedDescription)"
        }
    }

    func startOCR() {
        guard !isRunning else { return }
        ocrTask?.cancel()
        ocrTask = Task {
            await runOCR()
        }
    }

    func stopOCR() {
        guard isRunning else { return }
        activeRunID = nil
        ocrTask?.cancel()
        ocrTask = nil
        isRunning = false
        saveStatusMessage = nil
        errorMessage = "OCR extraction stopped."
    }

    func runOCR() async {
        guard let imageURL = selectedImageURL else {
            errorMessage = "Select an image first."
            return
        }

        refreshDiagnostics()
        guard diagnostics.isAvailable else {
            errorMessage = "SystemLanguageModel is not available: \(diagnostics.availabilityDescription)"
            return
        }
        guard diagnostics.supportsVision else {
            errorMessage = "Active model (\(diagnostics.variantName)) does not support .vision."
            return
        }

        let runID = UUID()
        activeRunID = runID
        isRunning = true
        errorMessage = nil
        saveStatusMessage = nil
        result = nil
        defer {
            if activeRunID == runID {
                isRunning = false
                ocrTask = nil
                activeRunID = nil
            }
        }

        let trimmedCustomPrompt = optionalCustomPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrompt = OCRPromptDefaults.buildUserPrompt(optionalCustomPrompt: trimmedCustomPrompt)
        let trimmedPageRef = pageReference.trimmingCharacters(in: .whitespacesAndNewlines)

        let didAccess = imageURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                imageURL.stopAccessingSecurityScopedResource()
            }
        }

        var temporaryPreprocessedURL: URL?
        defer {
            if let temporaryPreprocessedURL {
                try? FileManager.default.removeItem(at: temporaryPreprocessedURL)
            }
        }

        do {
            let activeMode = preprocessingMode
            let activeStrength = stampSuppressionStrength
            let effectiveImageURL: URL
            let effectiveProcessedDimensions: String?

            if activeMode == .none {
                effectiveImageURL = imageURL
                effectiveProcessedDimensions = imageDimensions
            } else {
                let processed = try await ImagePreprocessor.processImage(
                    at: imageURL,
                    mode: activeMode,
                    stampSuppressionStrength: activeStrength
                )
                try Task.checkCancellation()
                guard activeRunID == runID else { return }

                let tempURL = try ImagePreprocessor.writeTemporaryPNG(from: processed.cgImage)
                temporaryPreprocessedURL = tempURL
                effectiveImageURL = tempURL
                effectiveProcessedDimensions = processed.dimensionsDescription

                let size = NSSize(width: processed.pixelWidth, height: processed.pixelHeight)
                previewImage = NSImage(cgImage: processed.cgImage, size: size)
                processedImageDimensions = processed.dimensionsDescription
            }

            try Task.checkCancellation()
            guard activeRunID == runID else { return }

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
            guard activeRunID == runID else { return }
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
                    let combined = output.segments.map(Self.formatSegment).joined(separator: "\n")
                    rawToolOutputs.append(combined)
                default:
                    break
                }
            }

            let extraction = SavedOCRExtraction(
                id: UUID(),
                createdAt: Date(),
                pageReference: trimmedPageRef.isEmpty ? nil : trimmedPageRef,
                imageName: imageURL.lastPathComponent,
                imagePath: imageURL.path,
                imageDimensions: imageDimensions,
                preprocessingMode: activeMode.rawValue,
                processedImageDimensions: effectiveProcessedDimensions,
                stampSuppressionStrength: activeMode.usesInkSuppression ? activeStrength : nil,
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
                finalResponse: response.content
            )

            var savedMarkdownURL: URL?
            var savedJSONURL: URL?
            if autoSaveEnabled, let outputFolder = effectiveOutputFolderURL {
                do {
                    let saved = try OCRExtractionStore.writeExtraction(extraction, toFolder: outputFolder)
                    savedMarkdownURL = saved.markdownURL
                    savedJSONURL = saved.jsonURL
                    saveStatusMessage = "Auto-saved \(saved.markdownURL.lastPathComponent) (+ .json)"
                } catch {
                    saveStatusMessage = "Auto-save failed: \(error.localizedDescription)"
                }
            }

            result = OCRRunResult(
                extraction: extraction,
                elapsedDescription: elapsed.formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated)),
                savedMarkdownURL: savedMarkdownURL,
                savedJSONURL: savedJSONURL
            )
        } catch is CancellationError {
            if activeRunID == runID {
                errorMessage = "OCR extraction stopped."
            }
        } catch let error as LanguageModelSession.ToolCallError {
            guard activeRunID == runID else { return }
            errorMessage = Task.isCancelled
                ? "OCR extraction stopped."
                : "ToolCallError (\(error.tool.name)): \(error.localizedDescription)"
        } catch let error as LanguageModelError {
            guard activeRunID == runID else { return }
            errorMessage = Task.isCancelled
                ? "OCR extraction stopped."
                : "LanguageModelError: \(error.localizedDescription)"
        } catch {
            guard activeRunID == runID else { return }
            errorMessage = Task.isCancelled
                ? "OCR extraction stopped."
                : error.localizedDescription
        }
    }

    enum ExportFormat {
        case markdown
        case json
    }

    func exportSingleFile(format: ExportFormat) {
        guard let extraction = result?.extraction else { return }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let imageURL = URL(fileURLWithPath: extraction.imagePath)
        let modeTag = extraction.preprocessingMode
            .flatMap { ImagePreprocessingMode.fromStored($0)?.filenameTag }
        let base = OCRExtractionStore.baseFilename(
            imageURL: imageURL,
            pageReference: extraction.pageReference,
            preprocessingTag: modeTag,
            date: extraction.createdAt
        )

        switch format {
        case .markdown:
            panel.title = "Export OCR Markdown"
            let mdType = UTType(filenameExtension: "md") ?? .plainText
            panel.allowedContentTypes = [mdType]
            panel.nameFieldStringValue = "\(base).md"
        case .json:
            panel.title = "Export OCR JSON"
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "\(base).json"
        }

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return
        }

        do {
            errorMessage = nil
            switch format {
            case .markdown:
                try OCRExtractionStore.renderMarkdown(for: extraction)
                    .write(to: destinationURL, atomically: true, encoding: .utf8)
            case .json:
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(extraction)
                try data.write(to: destinationURL, options: .atomic)
            }
            saveStatusMessage = "Exported \(destinationURL.lastPathComponent)"
        } catch {
            errorMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    func exportPairToFolder() {
        guard let extraction = result?.extraction else { return }

        let panel = NSOpenPanel()
        panel.title = "Choose Export Folder"
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let folderURL = panel.url else {
            return
        }

        do {
            errorMessage = nil
            let saved = try OCRExtractionStore.writeExtraction(extraction, toFolder: folderURL)
            saveStatusMessage = "Exported \(saved.markdownURL.lastPathComponent) (+ .json)"
        } catch {
            errorMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    func revealSavedFile() {
        if let mdURL = result?.savedMarkdownURL {
            NSWorkspace.shared.activateFileViewerSelecting([mdURL])
        } else if let folder = effectiveOutputFolderURL {
            NSWorkspace.shared.open(folder)
        }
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
