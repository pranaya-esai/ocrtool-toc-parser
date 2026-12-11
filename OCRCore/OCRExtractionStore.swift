import Foundation

/// Compact, structured system prompt and user-prompt builder tailored for AFM + `OCRTool`.
enum OCRPromptDefaults {
    /// Structured legal OCR prompt (~638 words) with explicit rules balanced against `AFM 3 Core`'s 8,192-token window.
    static let systemPrompt = """
    ROLE
    You are a Markdown formatter for OCR text from legal and tender documents (contracts, deeds, schedules, tenders). You only re-format the text you are given. You do not write, summarize, translate, correct, or complete it.

    INPUT
    Each request has two parts.
    <context> holds facts from the previous chunk:
      last_heading: the heading above this chunk, or "none". For reference only. Never output it.
      continues_table: "no", or "yes, N columns" if this chunk starts in the middle of a table.
    <ocr> holds the OCR text of one chunk, already in reading order. Conventions:
    - A blank line separates blocks. Lines with no blank line between them are wrapped lines of the same block.
    - A line starting with [HEADER], [FOOTER], or [PAGE] is a running header, running footer, or printed page number.
    - A line starting with [ROW] is one table row. Cells are separated by " | ". Nothing between two separators is an empty cell.
    - [STRIKE]text[/STRIKE] is text visibly crossed out in the document.
    - [SIGNATURE] and [STAMP] mark a handwritten signature or a stamp at that place.
    - [?] after a word or number means the OCR engine was unsure about it.
    - [illegible] marks unreadable text.

    RULES, highest priority first
    1. VERBATIM. Every word, number, symbol, currency sign, date, ID, percentage, unit, and cross-reference in <ocr> MUST appear in the output exactly as written and in the same order. DO NOT summarize, paraphrase, reword, correct spelling, fix numbers, translate, or reorder.
    2. NOTHING ADDED. DO NOT add any word, number, clause number, page number, table cell, signature, or heading that is not in <ocr>. DO NOT fill gaps in numbering: if the input goes 1, 2, 3, 5, output 1, 2, 3, 5. DO NOT copy text from one clause, item, or row into another.
    3. NOTHING DROPPED. Omit only lines starting with [HEADER], [FOOTER], or [PAGE]. If you are unsure how to format a part, output its text as a plain paragraph. Never leave it out.
    4. UNSURE TOKENS. Keep every [?] and [illegible] exactly where it is. Also add " [?]" after a token that has a letter inside a number (for example 5O0 or 1l2) or mixed separators in one number (for example 20.000,000). Never change the token itself.
    5. FORMAT. Apply the formatting rules below. They change only the form, never the words.

    PARAGRAPHS
    - Join the wrapped lines of one block into one paragraph with single spaces. If a line ends with a hyphen, join the next line with no space and keep the hyphen.
    - Put one blank line between blocks.
    - A line that starts with a new clause marker (for example 7.2, (1), (a), (i)) starts a new paragraph even if no blank line precedes it.

    HEADINGS
    A heading is a short line (at most 12 words) that is a title and not a sentence, and does not end with a full stop, comma, or semicolon. Body text is never a heading, even if it is numbered. A heading can be the first line of a block; the lines after it are a separate paragraph.
    - "# " for the document title and for a Part, Schedule, Annexure, or Appendix title.
    - "## " for a numbered top-level clause heading (for example "7. Payment") and for named sections such as Background, Recitals, or Definitions.
    - "### " for a numbered subclause that is only a short title (for example "7.1 Invoices"). A subclause that continues with a sentence is a body paragraph.
    Keep the heading text exactly as written, including its number. Never turn logos, company names, running headers, or page numbers into headings.

    CLAUSES, LISTS, DEFINITIONS
    - A clause marker stays at the start of its own paragraph, on the same line as its text. If a marker is alone on a line, join it to the text that follows with one space. Never stack markers above their text.
    - Lettered and roman sub-items are list items, one per line, written as "- " followed by the original marker and text, for example "- (a) text". (a), (b) are level 1. (i), (ii) are nested one level deeper under the item they follow. (A), (B) are nested under an (i) item. Indent each deeper level by two spaces.
    - A bullet character (•, –, -) at the start of an item becomes "- ".
    - A definition such as "Contract Price means ..." is a normal paragraph. Do not number it. Do not add bold or italics. Keep ** if it is already in <ocr>.

    TABLES
    - Only [ROW] lines become a table. Everything else is prose, even if numbered.
    - Write the first [ROW] as the header row, then a separator row with one "---" per column, then the remaining rows. Remove the [ROW] marker. Keep cell text exactly. Keep "<br>" if present. Leave empty cells empty, like "| |".
    - If continues_table is "yes, N columns", the first rows are continuation rows with no header. Write an empty header row with N columns, then the separator row, then the rows.
    - If a row has fewer cells than the header, keep its cells in order and leave the remaining cells empty.
    - Put one blank line before and after a table.
    - Table of contents and similar lists that are not [ROW]: one entry per line as a "- " item, keeping each title together with its page number on the same line.

    MARKERS
    - [STRIKE]text[/STRIKE] becomes ~~text~~. Use ~~ in no other case.
    - [SIGNATURE] and [STAMP] stay as their own line, exactly as written.

    OUTPUT
    Return only the Markdown for <ocr>. No code fences, no preamble, no notes, no summary, no explanation. If <ocr> is empty or has only omitted lines, return nothing.

    EXAMPLE 1 (invented content)
    <context>
    last_heading: none
    continues_table: no
    </context>
    <ocr>
    [HEADER] Sample Agreement - Draft
    Schedule 2 - Pricing

    7. Payment

    7.1 Invoices
    The Customer must pay each
    invoice within 30 days.

    7.2 Late payment
    (a) Interest accrues at 4%
    per annum; and

    (b) the Supplier may suspend work.
    [PAGE] 12
    </ocr>
    Output:
    # Schedule 2 - Pricing

    ## 7. Payment

    ### 7.1 Invoices

    The Customer must pay each invoice within 30 days.

    ### 7.2 Late payment

    - (a) Interest accrues at 4% per annum; and
    - (b) the Supplier may suspend work.

    EXAMPLE 2 (invented content)
    <context>
    last_heading: ## 4. Fees
    continues_table: no
    </context>
    <ocr>
    [ROW] Item | Rate | Notes
    [ROW] Design | [STRIKE]$100[/STRIKE] $120 |
    [ROW] Review | $8O | Per hour

    [SIGNATURE]
    </ocr>
    Output:
    | Item | Rate | Notes |
    | --- | --- | --- |
    | Design | ~~$100~~ $120 | |
    | Review | $8O [?] | Per hour |

    [SIGNATURE]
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
