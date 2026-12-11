import Foundation

/// Compact, structured system prompt and user-prompt builder tailored for AFM + `OCRTool`.
enum OCRPromptDefaults {
    /// Kept concise (~145 words) so `AFM 3 Core` reliably invokes `getText` within the 8,192-token window.
    static let systemPrompt = """
    You are a precise legal document OCR and layout extractor.

    Rules:
    1. Always call `getText` on the attached image first to read all printed text accurately.
    2. Visually inspect the attached image alongside `getText`: fix clear character or line-break glitches, read multi-column pages column-by-column, and re-attach detached clause numbers to their paragraphs without renumbering or numbering bold definitions.
    3. Tables: format true grid tables as Markdown tables (`| col |`) matching visual row and column borders; keep lists as lists and headers/footers outside tables.
    4. Visuals & Fidelity: note `[Signature]` or `[Stamp]` only when clearly visible (never invent tags, missing numbers, or cut-off text; mark unreadable spans `[illegible]`). Preserve strikethroughs (`~~text~~`).
    5. Output raw Markdown only—no summary, commentary, or code fences.
    """

    static let defaultUserTrigger = "Call `getText` on the attached image first, then extract all content as Markdown."

    /// Combines the default trigger with an optional user instruction.
    static func buildUserPrompt(optionalCustomPrompt: String) -> String {
        let trimmed = optionalCustomPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return defaultUserTrigger
        }
        return "\(defaultUserTrigger)\n\nAdditional instruction: \(trimmed)"
    }
}

struct SavedUsage: Codable, Sendable {
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningTokens: Int
    let totalTokens: Int
}

struct SavedToolCall: Codable, Identifiable, Sendable {
    let id: String
    let toolName: String
    let argumentsJSON: String
}

struct SavedOCRExtraction: Codable, Identifiable, Sendable {
    let id: UUID
    let createdAt: Date
    let pageReference: String?
    let imageName: String
    let imagePath: String
    let imageDimensions: String?
    let preprocessingMode: String?
    let processedImageDimensions: String?
    let stampSuppressionStrength: Double?
    let modelVariant: String
    let contextSize: Int
    let systemPrompt: String
    let customPrompt: String?
    let elapsedSeconds: Double
    let usage: SavedUsage
    let toolCalls: [SavedToolCall]
    let rawToolOutputs: [String]
    let finalResponse: String
    let documentRunID: UUID?
    let pageNumber: Int?
    let totalPages: Int?
    let tileIndex: Int?
    let printedPageLabel: String?
    let completenessWarning: String?

    init(
        id: UUID,
        createdAt: Date,
        pageReference: String?,
        imageName: String,
        imagePath: String,
        imageDimensions: String?,
        preprocessingMode: String?,
        processedImageDimensions: String?,
        stampSuppressionStrength: Double?,
        modelVariant: String,
        contextSize: Int,
        systemPrompt: String,
        customPrompt: String?,
        elapsedSeconds: Double,
        usage: SavedUsage,
        toolCalls: [SavedToolCall],
        rawToolOutputs: [String],
        finalResponse: String,
        documentRunID: UUID? = nil,
        pageNumber: Int? = nil,
        totalPages: Int? = nil,
        tileIndex: Int? = nil,
        printedPageLabel: String? = nil,
        completenessWarning: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.pageReference = pageReference
        self.imageName = imageName
        self.imagePath = imagePath
        self.imageDimensions = imageDimensions
        self.preprocessingMode = preprocessingMode
        self.processedImageDimensions = processedImageDimensions
        self.stampSuppressionStrength = stampSuppressionStrength
        self.modelVariant = modelVariant
        self.contextSize = contextSize
        self.systemPrompt = systemPrompt
        self.customPrompt = customPrompt
        self.elapsedSeconds = elapsedSeconds
        self.usage = usage
        self.toolCalls = toolCalls
        self.rawToolOutputs = rawToolOutputs
        self.finalResponse = finalResponse
        self.documentRunID = documentRunID
        self.pageNumber = pageNumber
        self.totalPages = totalPages
        self.tileIndex = tileIndex
        self.printedPageLabel = printedPageLabel
        self.completenessWarning = completenessWarning
    }

    nonisolated func withCompletenessWarning(_ warning: String?) -> SavedOCRExtraction {
        SavedOCRExtraction(
            id: id,
            createdAt: createdAt,
            pageReference: pageReference,
            imageName: imageName,
            imagePath: imagePath,
            imageDimensions: imageDimensions,
            preprocessingMode: preprocessingMode,
            processedImageDimensions: processedImageDimensions,
            stampSuppressionStrength: stampSuppressionStrength,
            modelVariant: modelVariant,
            contextSize: contextSize,
            systemPrompt: systemPrompt,
            customPrompt: customPrompt,
            elapsedSeconds: elapsedSeconds,
            usage: usage,
            toolCalls: toolCalls,
            rawToolOutputs: rawToolOutputs,
            finalResponse: finalResponse,
            documentRunID: documentRunID,
            pageNumber: pageNumber,
            totalPages: totalPages,
            tileIndex: tileIndex,
            printedPageLabel: printedPageLabel,
            completenessWarning: warning
        )
    }
}

enum OCRExtractionStore {
    private static let outputBookmarkKey = "ocr.outputFolderBookmark"

    static func defaultContainerOutputFolder() throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = docs.appendingPathComponent("OCRExtractions", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func saveOutputFolderBookmark(for url: URL) throws {
        let bookmark = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmark, forKey: outputBookmarkKey)
    }

    static func resolveSavedOutputFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: outputBookmarkKey) else {
            return nil
        }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        if isStale, let refreshed = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(refreshed, forKey: outputBookmarkKey)
        }
        return url
    }

    static func clearSavedOutputFolder() {
        UserDefaults.standard.removeObject(forKey: outputBookmarkKey)
    }

    static func baseFilename(
        imageURL: URL,
        pageReference: String?,
        preprocessingTag: String? = nil,
        date: Date
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = formatter.string(from: date)

        let rawStem = imageURL.deletingPathExtension().lastPathComponent
        let cleanStem = sanitizeFilenameComponent(rawStem).ifEmpty("image")

        var parts = [timestamp, cleanStem]
        if let page = pageReference?.trimmingCharacters(in: .whitespacesAndNewlines), !page.isEmpty {
            let cleanPage = sanitizeFilenameComponent(page)
            if !cleanPage.isEmpty {
                parts.append("p\(cleanPage)")
            }
        }
        if let tag = preprocessingTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
            let cleanTag = sanitizeFilenameComponent(tag)
            if !cleanTag.isEmpty {
                parts.append(cleanTag)
            }
        }
        return parts.joined(separator: "_")
    }

    /// Saves both `<base>.md` and `<base>.json` inside `folderURL` and returns their URLs.
    @discardableResult
    static func writeExtraction(
        _ extraction: SavedOCRExtraction,
        toFolder folderURL: URL
    ) throws -> (markdownURL: URL, jsonURL: URL) {
        let didAccess = folderURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }

        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let imageURL = URL(fileURLWithPath: extraction.imagePath)
        let modeTag = extraction.preprocessingMode
            .flatMap { ImagePreprocessingMode.fromStored($0)?.filenameTag }
        let base = baseFilename(
            imageURL: imageURL,
            pageReference: extraction.pageReference,
            preprocessingTag: modeTag,
            date: extraction.createdAt
        )
        let markdownURL = folderURL.appendingPathComponent("\(base).md")
        let jsonURL = folderURL.appendingPathComponent("\(base).json")

        try renderMarkdown(for: extraction).write(to: markdownURL, atomically: true, encoding: .utf8)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let jsonData = try encoder.encode(extraction)
        try jsonData.write(to: jsonURL, options: .atomic)

        return (markdownURL, jsonURL)
    }

    static func renderMarkdown(for extraction: SavedOCRExtraction) -> String {
        let iso = ISO8601DateFormatter().string(from: extraction.createdAt)
        let imageURL = URL(fileURLWithPath: extraction.imagePath)
        let pageValue = extraction.pageReference?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageLine = (pageValue?.isEmpty == false) ? pageValue! : "n/a"
        let dimsLine = extraction.imageDimensions ?? "unknown"
        let resolvedMode = extraction.preprocessingMode.flatMap { ImagePreprocessingMode.fromStored($0) }
        let preprocessingLine: String = {
            guard let resolvedMode else {
                return extraction.preprocessingMode ?? ImagePreprocessingMode.none.displayName
            }
            if resolvedMode.usesInkSuppression, let strength = extraction.stampSuppressionStrength {
                return "\(resolvedMode.displayName) (\(Int((strength * 100).rounded()))%)"
            }
            return resolvedMode.displayName
        }()
        let processedDimsLine = extraction.processedImageDimensions ?? dimsLine
        let customLine = extraction.customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptLine = (customLine?.isEmpty == false) ? customLine! : "(none)"

        let rawText = extraction.rawToolOutputs.isEmpty
            ? "(No OCRTool output recorded)"
            : extraction.rawToolOutputs.joined(separator: "\n\n---\n\n")

        var optionalFrontmatter = ""
        if let runID = extraction.documentRunID {
            optionalFrontmatter += "\ndocument_run_id: \(runID.uuidString)"
        }
        if let pageNumber = extraction.pageNumber {
            optionalFrontmatter += "\npage_number: \(pageNumber)"
        }
        if let totalPages = extraction.totalPages {
            optionalFrontmatter += "\ntotal_pages: \(totalPages)"
        }
        if let warning = extraction.completenessWarning, !warning.isEmpty {
            optionalFrontmatter += "\ncompleteness_warning: \"\(escapeYAML(warning))\""
        }
        let warningLine = extraction.completenessWarning.flatMap {
            $0.isEmpty ? nil : "\n- **Completeness Warning:** \($0)"
        } ?? ""

        return """
        ---
        id: \(extraction.id.uuidString)\(optionalFrontmatter)
        created_at: \(iso)
        page_reference: "\(escapeYAML(pageLine))"
        image_name: "\(escapeYAML(extraction.imageName))"
        image_path: "\(escapeYAML(extraction.imagePath))"
        image_dimensions: "\(escapeYAML(dimsLine))"
        preprocessing_mode: "\(escapeYAML(preprocessingLine))"
        processed_dimensions: "\(escapeYAML(processedDimsLine))"
        model_variant: "\(escapeYAML(extraction.modelVariant))"
        context_size: \(extraction.contextSize)
        elapsed_seconds: \(String(format: "%.2f", extraction.elapsedSeconds))
        tokens_input: \(extraction.usage.inputTokens)
        tokens_output: \(extraction.usage.outputTokens)
        tokens_total: \(extraction.usage.totalTokens)
        custom_prompt: "\(escapeYAML(promptLine))"
        ---

        # OCR Extraction — \(extraction.imageName) (Page: \(pageLine))

        - **Source Image:** [\(extraction.imageName)](\(imageURL.absoluteString)) (`\(dimsLine)`)
        - **Pre-processing:** `\(preprocessingLine)` (`\(processedDimsLine)`)
        - **Page / Reference:** `\(pageLine)`
        - **Model:** `\(extraction.modelVariant)` (\(extraction.usage.totalTokens) / \(extraction.contextSize) tokens, \(String(format: "%.2f", extraction.elapsedSeconds))s)\(warningLine)

        ## Extracted Content

        \(extraction.finalResponse)

        ---

        ## Raw OCRTool Output (`getText`)

        ```text
        \(rawText)
        ```
        """
    }

    private static func sanitizeFilenameComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(mapped)
            .replacingOccurrences(of: "__+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    private static func escapeYAML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
