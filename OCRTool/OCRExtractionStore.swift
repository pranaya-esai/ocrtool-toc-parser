import Foundation

/// Compact, structured system prompt and user-prompt builder tailored for AFM + `OCRTool`.
enum OCRPromptDefaults {
    /// Kept concise (~130 words) to preserve headroom in the 8,192-token context window.
    static let systemPrompt = """
    You are a precise document OCR and layout extractor.

    Rules:
    1. Always call the OCR tool (`getText`) on the attached image first to read all printed text accurately.
    2. Visually inspect the attached image alongside the OCR text to preserve true reading order (headings, columns, numbered lists) and fix obvious OCR line-break or character glitches without inventing text.
    3. Tables: reconstruct tabular data as clean Markdown tables with aligned columns.
    4. Visual elements: for logos, stamps, seals, signatures, or badges, extract any visible text and note them concisely inline (e.g., `[Logo: ...]`, `[Stamp: ...]`, `[Signature]`).
    5. Fidelity: do not summarize, omit sections, or add commentary. Output only the extracted Markdown content.
    """

    static let defaultUserTrigger = "Extract all content from the attached image."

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
    let modelVariant: String
    let contextSize: Int
    let systemPrompt: String
    let customPrompt: String?
    let elapsedSeconds: Double
    let usage: SavedUsage
    let toolCalls: [SavedToolCall]
    let rawToolOutputs: [String]
    let finalResponse: String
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

    static func baseFilename(imageURL: URL, pageReference: String?, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = formatter.string(from: date)

        let rawStem = imageURL.deletingPathExtension().lastPathComponent
        let cleanStem = sanitizeFilenameComponent(rawStem).ifEmpty("image")

        if let page = pageReference?.trimmingCharacters(in: .whitespacesAndNewlines), !page.isEmpty {
            let cleanPage = sanitizeFilenameComponent(page)
            if !cleanPage.isEmpty {
                return "\(timestamp)_\(cleanStem)_p\(cleanPage)"
            }
        }
        return "\(timestamp)_\(cleanStem)"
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
        let base = baseFilename(
            imageURL: imageURL,
            pageReference: extraction.pageReference,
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
        let customLine = extraction.customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptLine = (customLine?.isEmpty == false) ? customLine! : "(none)"

        let rawText = extraction.rawToolOutputs.isEmpty
            ? "(No OCRTool output recorded)"
            : extraction.rawToolOutputs.joined(separator: "\n\n---\n\n")

        return """
        ---
        id: \(extraction.id.uuidString)
        created_at: \(iso)
        page_reference: "\(escapeYAML(pageLine))"
        image_name: "\(escapeYAML(extraction.imageName))"
        image_path: "\(escapeYAML(extraction.imagePath))"
        image_dimensions: "\(escapeYAML(dimsLine))"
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
        - **Page / Reference:** `\(pageLine)`
        - **Model:** `\(extraction.modelVariant)` (\(extraction.usage.totalTokens) / \(extraction.contextSize) tokens, \(String(format: "%.2f", extraction.elapsedSeconds))s)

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
