import Foundation

enum PageRunStatus: String, Codable, Sendable {
    case pending
    case running
    case completed
    case failed
}

struct PageRunRecord: Codable, Identifiable, Sendable {
    let pageNumber: Int
    let displayLabel: String
    var status: PageRunStatus
    var attempts: Int
    var markdownFilename: String?
    var jsonFilename: String?
    var elapsedSeconds: Double?
    var inputTokens: Int?
    var outputTokens: Int?
    var totalTokens: Int?
    var toolCallCount: Int?
    var errorMessage: String?
    var completenessWarning: String?
    var updatedAt: Date?

    var id: Int { pageNumber }

    init(pageNumber: Int, displayLabel: String) {
        self.pageNumber = pageNumber
        self.displayLabel = displayLabel
        self.status = .pending
        self.attempts = 0
        self.markdownFilename = nil
        self.jsonFilename = nil
        self.elapsedSeconds = nil
        self.inputTokens = nil
        self.outputTokens = nil
        self.totalTokens = nil
        self.toolCallCount = nil
        self.errorMessage = nil
        self.completenessWarning = nil
        self.updatedAt = nil
    }
}

struct DocumentRunManifest: Codable, Sendable {
    let runID: UUID
    let createdAt: Date
    var updatedAt: Date
    let sourceKind: String
    let sourceName: String
    let sourcePath: String
    let totalSourcePages: Int
    let selectedPageNumbers: [Int]
    let pageRangeExpression: String?
    let pdfScale: Double
    let preprocessingMode: String
    let stampSuppressionStrength: Double?
    let customPrompt: String?
    let modelVariant: String
    let contextSize: Int
    let continuityEnabled: Bool?
    let autoTileEnabled: Bool?
    var pages: [PageRunRecord]

    var completedCount: Int {
        pages.count(where: { $0.status == .completed })
    }

    var failedCount: Int {
        pages.count(where: { $0.status == .failed })
    }

    var pendingCount: Int {
        pages.count(where: { $0.status == .pending || $0.status == .running })
    }

    var totalElapsedSeconds: Double {
        pages.compactMap(\.elapsedSeconds).reduce(0, +)
    }

    var totalTokensUsed: Int {
        pages.compactMap(\.totalTokens).reduce(0, +)
    }

    func pageNumbersToRun(retryFailed: Bool) -> [Int] {
        pages.compactMap { record in
            switch record.status {
            case .pending, .running:
                return record.pageNumber
            case .failed:
                return retryFailed ? record.pageNumber : nil
            case .completed:
                return nil
            }
        }
    }

    mutating func updateRecord(for pageNumber: Int, _ update: (inout PageRunRecord) -> Void) {
        guard let idx = pages.firstIndex(where: { $0.pageNumber == pageNumber }) else { return }
        update(&pages[idx])
        pages[idx].updatedAt = Date()
        updatedAt = Date()
    }
}

enum DocumentRunStoreError: LocalizedError, Sendable {
    case manifestNotFound(URL)
    case unreadableManifest(URL, String)

    var errorDescription: String? {
        switch self {
        case .manifestNotFound(let url):
            "No manifest.json found in bundle directory: \(url.path)."
        case .unreadableManifest(let url, let details):
            "Failed to read manifest at \(url.path): \(details)"
        }
    }
}

/// Manages checkpointed multipage extraction bundles (`manifest.json`, `pages/`, and `document.md`).
enum DocumentRunStore {
    static let manifestFilename = "manifest.json"
    static let pagesDirectoryName = "pages"
    static let combinedMarkdownFilename = "document.md"

    nonisolated static func bundleFolderName(sourceURL: URL, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = formatter.string(from: date)

        let rawStem = sourceURL.deletingPathExtension().lastPathComponent
        let cleanStem = sanitizeComponent(rawStem)
        let stem = cleanStem.isEmpty ? "document" : cleanStem
        return "\(timestamp)_\(stem)"
    }

    nonisolated static func createBundle(
        for source: DocumentPageSource,
        pageRangeExpression: String?,
        pdfScale: Double,
        preprocessingMode: ImagePreprocessingMode,
        stampSuppressionStrength: Double,
        customPrompt: String?,
        continuityEnabled: Bool = false,
        autoTileEnabled: Bool = true,
        diagnostics: ModelDiagnostics,
        in rootFolder: URL
    ) throws -> (bundleURL: URL, manifest: DocumentRunManifest) {
        let didAccess = rootFolder.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                rootFolder.stopAccessingSecurityScopedResource()
            }
        }

        let now = Date()
        let folderName = bundleFolderName(sourceURL: source.primaryURL, date: now)
        let bundleURL = rootFolder.appendingPathComponent(folderName, isDirectory: true)
        let pagesDir = bundleURL.appendingPathComponent(pagesDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: pagesDir, withIntermediateDirectories: true)

        let records = source.pages.map { item in
            PageRunRecord(pageNumber: item.pageNumber, displayLabel: item.displayLabel)
        }

        let trimmedPrompt = customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRange = pageRangeExpression?.trimmingCharacters(in: .whitespacesAndNewlines)

        let manifest = DocumentRunManifest(
            runID: UUID(),
            createdAt: now,
            updatedAt: now,
            sourceKind: source.sourceKind.rawValue,
            sourceName: source.displayName,
            sourcePath: source.primaryURL.path,
            totalSourcePages: source.totalSourcePages,
            selectedPageNumbers: source.pages.map(\.pageNumber),
            pageRangeExpression: (trimmedRange?.isEmpty == false) ? trimmedRange : nil,
            pdfScale: pdfScale,
            preprocessingMode: preprocessingMode.rawValue,
            stampSuppressionStrength: preprocessingMode.usesInkSuppression ? stampSuppressionStrength : nil,
            customPrompt: (trimmedPrompt?.isEmpty == false) ? trimmedPrompt : nil,
            modelVariant: diagnostics.variantName,
            contextSize: diagnostics.contextSize,
            continuityEnabled: continuityEnabled,
            autoTileEnabled: autoTileEnabled,
            pages: records
        )

        try saveManifest(manifest, to: bundleURL)
        return (bundleURL, manifest)
    }

    nonisolated static func loadManifest(from bundleURL: URL) throws -> DocumentRunManifest {
        let didAccess = bundleURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                bundleURL.stopAccessingSecurityScopedResource()
            }
        }

        let manifestURL = bundleURL.appendingPathComponent(manifestFilename)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw DocumentRunStoreError.manifestNotFound(bundleURL)
        }

        do {
            let data = try Data(contentsOf: manifestURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(DocumentRunManifest.self, from: data)
        } catch {
            throw DocumentRunStoreError.unreadableManifest(manifestURL, error.localizedDescription)
        }
    }

    nonisolated static func saveManifest(_ manifest: DocumentRunManifest, to bundleURL: URL) throws {
        let didAccess = bundleURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                bundleURL.stopAccessingSecurityScopedResource()
            }
        }

        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let manifestURL = bundleURL.appendingPathComponent(manifestFilename)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
    }

    nonisolated static func pageBaseFilename(pageNumber: Int, totalSourcePages: Int) -> String {
        let width = max(4, String(max(1, totalSourcePages)).count)
        let padded = String(format: "%0\(width)d", pageNumber)
        return "page_\(padded)"
    }

    nonisolated static func savePageExtraction(
        _ extraction: SavedOCRExtraction,
        pageNumber: Int,
        totalSourcePages: Int,
        to bundleURL: URL
    ) throws -> (markdownRelativePath: String, jsonRelativePath: String) {
        let didAccess = bundleURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                bundleURL.stopAccessingSecurityScopedResource()
            }
        }

        let pagesDir = bundleURL.appendingPathComponent(pagesDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: pagesDir, withIntermediateDirectories: true)

        let base = pageBaseFilename(pageNumber: pageNumber, totalSourcePages: totalSourcePages)
        let mdRelative = "\(pagesDirectoryName)/\(base).md"
        let jsonRelative = "\(pagesDirectoryName)/\(base).json"

        let mdURL = bundleURL.appendingPathComponent(mdRelative)
        let jsonURL = bundleURL.appendingPathComponent(jsonRelative)

        try OCRExtractionStore.renderMarkdown(for: extraction).write(to: mdURL, atomically: true, encoding: .utf8)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let jsonData = try encoder.encode(extraction)
        try jsonData.write(to: jsonURL, options: .atomic)

        return (mdRelative, jsonRelative)
    }

    /// Rebuilds `document.md` incrementally from all completed pages in `manifest` using `DocumentAssembler`.
    @discardableResult
    nonisolated static func rebuildCombinedMarkdown(
        manifest: DocumentRunManifest,
        in bundleURL: URL,
        options: DocumentAssemblyOptions = DocumentAssemblyOptions()
    ) throws -> URL {
        let didAccess = bundleURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                bundleURL.stopAccessingSecurityScopedResource()
            }
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var inputPages: [AssembledInputPage] = []
        for record in manifest.pages where record.status == .completed {
            guard let jsonRel = record.jsonFilename else { continue }
            let jsonURL = bundleURL.appendingPathComponent(jsonRel)
            guard let data = try? Data(contentsOf: jsonURL),
                  let extraction = try? decoder.decode(SavedOCRExtraction.self, from: data) else {
                continue
            }
            inputPages.append(
                AssembledInputPage(
                    pageNumber: record.pageNumber,
                    markdown: extraction.finalResponse,
                    printedPageLabel: extraction.printedPageLabel
                )
            )
        }

        let assembledBody = DocumentAssembler.assemble(pages: inputPages, options: options)

        let iso = ISO8601DateFormatter().string(from: manifest.updatedAt)
        let header = """
        ---
        run_id: \(manifest.runID.uuidString)
        updated_at: \(iso)
        source_name: "\(escapeYAML(manifest.sourceName))"
        source_path: "\(escapeYAML(manifest.sourcePath))"
        total_source_pages: \(manifest.totalSourcePages)
        pages_completed: \(manifest.completedCount)
        pages_failed: \(manifest.failedCount)
        model_variant: "\(escapeYAML(manifest.modelVariant))"
        pdf_scale: \(String(format: "%.2f", manifest.pdfScale))
        total_tokens: \(manifest.totalTokensUsed)
        total_elapsed_seconds: \(String(format: "%.2f", manifest.totalElapsedSeconds))
        ---

        # \(manifest.sourceName)
        """

        let combined: String
        if assembledBody.isEmpty {
            combined = header + "\n\n_(No completed pages yet.)_\n"
        } else {
            combined = header + "\n\n" + assembledBody + "\n"
        }

        let outputURL = bundleURL.appendingPathComponent(combinedMarkdownFilename)
        try combined.write(to: outputURL, atomically: true, encoding: .utf8)
        return outputURL
    }

    private nonisolated static func sanitizeComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(mapped)
            .replacingOccurrences(of: "__+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    private nonisolated static func escapeYAML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
