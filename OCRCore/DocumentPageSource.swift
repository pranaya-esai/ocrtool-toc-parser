import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum DocumentPageSourceError: LocalizedError, Sendable {
    case noInputProvided
    case fileNotFound(URL)
    case emptyDirectory(URL)
    case unsupportedFileType(URL)
    case unreadablePDF(URL)
    case pdfLocked(URL)
    case emptyPDF(URL)
    case unreadableImageSource(URL)
    case invalidPageRange(String)
    case pageOutOfBounds(page: Int, totalPages: Int)

    var errorDescription: String? {
        switch self {
        case .noInputProvided:
            "No input files or folders were provided."
        case .fileNotFound(let url):
            "Input path does not exist: \(url.path)."
        case .emptyDirectory(let url):
            "No supported image files found in folder \(url.lastPathComponent)."
        case .unsupportedFileType(let url):
            "Unsupported input file type: \(url.lastPathComponent)."
        case .unreadablePDF(let url):
            "Could not open PDF document at \(url.lastPathComponent)."
        case .pdfLocked(let url):
            "PDF '\(url.lastPathComponent)' is password-protected. Provide a password to unlock it."
        case .emptyPDF(let url):
            "PDF '\(url.lastPathComponent)' contains 0 pages."
        case .unreadableImageSource(let url):
            "Could not inspect image frames in \(url.lastPathComponent)."
        case .invalidPageRange(let raw):
            "Invalid page range '\(raw)'. Use formats like '1-3, 5, 8-10' or 'all'."
        case .pageOutOfBounds(let page, let totalPages):
            "Requested page \(page) is out of bounds (document has \(totalPages) page\(totalPages == 1 ? "" : "s"))."
        }
    }
}

/// Parses page selection expressions such as `"1-3, 5, 8-10"` or `"all"` into sorted 1-based page numbers.
enum PageRangeParser {
    nonisolated static func parse(_ expression: String?, totalPages: Int) throws -> [Int] {
        guard totalPages > 0 else { return [] }

        let trimmed = (expression ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("all") == .orderedSame {
            return Array(1...totalPages)
        }

        var selected = Set<Int>()
        let tokens = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        guard !tokens.isEmpty else {
            throw DocumentPageSourceError.invalidPageRange(trimmed)
        }

        for rawToken in tokens {
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                throw DocumentPageSourceError.invalidPageRange(trimmed)
            }

            if token.contains("-") {
                let bounds = token.split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count == 2,
                      let start = Int(bounds[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                      let end = Int(bounds[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                      start <= end else {
                    throw DocumentPageSourceError.invalidPageRange(trimmed)
                }
                guard start >= 1 else {
                    throw DocumentPageSourceError.pageOutOfBounds(page: start, totalPages: totalPages)
                }
                guard end <= totalPages else {
                    throw DocumentPageSourceError.pageOutOfBounds(page: end, totalPages: totalPages)
                }
                for page in start...end {
                    selected.insert(page)
                }
            } else {
                guard let page = Int(token) else {
                    throw DocumentPageSourceError.invalidPageRange(trimmed)
                }
                guard page >= 1 && page <= totalPages else {
                    throw DocumentPageSourceError.pageOutOfBounds(page: page, totalPages: totalPages)
                }
                selected.insert(page)
            }
        }

        return selected.sorted()
    }
}

/// A single unit of work inside a single-page or multipage extraction run.
struct DocumentPageItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case imageFile(url: URL)
        case imageFrame(url: URL, frameIndex: Int)
        case pdfPage(url: URL, pageIndex0: Int)
    }

    /// 1-based page number in the source document or batch.
    let pageNumber: Int
    /// Total pages in the source document or batch (before page-range filtering).
    let totalSourcePages: Int
    /// Human-readable label for logs and UI.
    let displayLabel: String
    /// Underlying source reference.
    let kind: Kind

    var id: Int { pageNumber }

    var sourceURL: URL {
        switch kind {
        case .imageFile(let url), .imageFrame(let url, _), .pdfPage(let url, _):
            url
        }
    }
}

/// Normalized multipage input description ready for rendering and extraction.
struct DocumentPageSource: Sendable {
    enum SourceKind: String, Sendable {
        case singleImage
        case imageBatch
        case multiFrameImage
        case pdf
    }

    let sourceKind: SourceKind
    let primaryURL: URL
    let displayName: String
    let totalSourcePages: Int
    let pages: [DocumentPageItem]

    var isMultipage: Bool {
        totalSourcePages > 1 || pages.count > 1
    }

    /// Resolves one or more URLs (PDF, multi-frame TIFF, folder of images, or image files) into an ordered page list.
    nonisolated static func load(
        urls: [URL],
        pageRangeExpression: String? = nil,
        pdfPassword: String? = nil
    ) throws -> DocumentPageSource {
        guard let first = urls.first else {
            throw DocumentPageSourceError.noInputProvided
        }

        let fm = FileManager.default
        for url in urls {
            guard fm.fileExists(atPath: url.path) else {
                throw DocumentPageSourceError.fileNotFound(url)
            }
        }

        if urls.count == 1 {
            var isDir: ObjCBool = false
            fm.fileExists(atPath: first.path, isDirectory: &isDir)

            if isDir.boolValue {
                let imageURLs = try listImagesInDirectory(first)
                return try buildImageBatchSource(
                    urls: imageURLs,
                    displayName: first.lastPathComponent,
                    primaryURL: first,
                    pageRangeExpression: pageRangeExpression
                )
            }

            if isPDF(first) {
                return try buildPDFSource(
                    url: first,
                    pageRangeExpression: pageRangeExpression,
                    pdfPassword: pdfPassword
                )
            }

            if isSupportedImage(first) {
                return try buildSingleOrMultiFrameImageSource(
                    url: first,
                    pageRangeExpression: pageRangeExpression
                )
            }

            throw DocumentPageSourceError.unsupportedFileType(first)
        }

        // Multiple selected files: validate all are supported images and sort naturally.
        for url in urls where !isSupportedImage(url) {
            throw DocumentPageSourceError.unsupportedFileType(url)
        }
        let sorted = sortURLsNaturally(urls)
        return try buildImageBatchSource(
            urls: sorted,
            displayName: "\(sorted.count) images",
            primaryURL: sorted[0],
            pageRangeExpression: pageRangeExpression
        )
    }

    /// Natural numeric sort (`page2.png` before `page10.png`).
    nonisolated static func sortURLsNaturally(_ urls: [URL]) -> [URL] {
        urls.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    private nonisolated static func listImagesInDirectory(_ folderURL: URL) throws -> [URL] {
        let contents = try FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        let images = contents.filter { url in
            let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            return isRegular && isSupportedImage(url)
        }
        guard !images.isEmpty else {
            throw DocumentPageSourceError.emptyDirectory(folderURL)
        }
        return sortURLsNaturally(images)
    }

    private nonisolated static func buildImageBatchSource(
        urls: [URL],
        displayName: String,
        primaryURL: URL,
        pageRangeExpression: String?
    ) throws -> DocumentPageSource {
        let total = urls.count
        let selectedNumbers = try PageRangeParser.parse(pageRangeExpression, totalPages: total)
        let items = selectedNumbers.map { num in
            let url = urls[num - 1]
            return DocumentPageItem(
                pageNumber: num,
                totalSourcePages: total,
                displayLabel: url.lastPathComponent,
                kind: .imageFile(url: url)
            )
        }
        return DocumentPageSource(
            sourceKind: urls.count == 1 ? .singleImage : .imageBatch,
            primaryURL: primaryURL,
            displayName: displayName,
            totalSourcePages: total,
            pages: items
        )
    }

    private nonisolated static func buildSingleOrMultiFrameImageSource(
        url: URL,
        pageRangeExpression: String?
    ) throws -> DocumentPageSource {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw DocumentPageSourceError.unreadableImageSource(url)
        }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else {
            throw DocumentPageSourceError.unreadableImageSource(url)
        }

        if frameCount == 1 {
            let selectedNumbers = try PageRangeParser.parse(pageRangeExpression, totalPages: 1)
            let items = selectedNumbers.map { num in
                DocumentPageItem(
                    pageNumber: num,
                    totalSourcePages: 1,
                    displayLabel: url.lastPathComponent,
                    kind: .imageFile(url: url)
                )
            }
            return DocumentPageSource(
                sourceKind: .singleImage,
                primaryURL: url,
                displayName: url.lastPathComponent,
                totalSourcePages: 1,
                pages: items
            )
        }

        let selectedNumbers = try PageRangeParser.parse(pageRangeExpression, totalPages: frameCount)
        let items = selectedNumbers.map { num in
            DocumentPageItem(
                pageNumber: num,
                totalSourcePages: frameCount,
                displayLabel: "\(url.lastPathComponent) (frame \(num)/\(frameCount))",
                kind: .imageFrame(url: url, frameIndex: num - 1)
            )
        }
        return DocumentPageSource(
            sourceKind: .multiFrameImage,
            primaryURL: url,
            displayName: url.lastPathComponent,
            totalSourcePages: frameCount,
            pages: items
        )
    }

    private nonisolated static func buildPDFSource(
        url: URL,
        pageRangeExpression: String?,
        pdfPassword: String?
    ) throws -> DocumentPageSource {
        guard let document = PDFDocument(url: url) else {
            throw DocumentPageSourceError.unreadablePDF(url)
        }

        if document.isLocked {
            _ = document.unlock(withPassword: "")
            if document.isLocked, let pdfPassword, !pdfPassword.isEmpty {
                _ = document.unlock(withPassword: pdfPassword)
            }
            if document.isLocked {
                throw DocumentPageSourceError.pdfLocked(url)
            }
        }

        let pageCount = document.pageCount
        guard pageCount > 0 else {
            throw DocumentPageSourceError.emptyPDF(url)
        }

        let selectedNumbers = try PageRangeParser.parse(pageRangeExpression, totalPages: pageCount)
        let items = selectedNumbers.map { num in
            DocumentPageItem(
                pageNumber: num,
                totalSourcePages: pageCount,
                displayLabel: "Page \(num) of \(pageCount)",
                kind: .pdfPage(url: url, pageIndex0: num - 1)
            )
        }

        return DocumentPageSource(
            sourceKind: .pdf,
            primaryURL: url,
            displayName: url.lastPathComponent,
            totalSourcePages: pageCount,
            pages: items
        )
    }

    private nonisolated static func isPDF(_ url: URL) -> Bool {
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .pdf) {
            return true
        }
        return url.pathExtension.lowercased() == "pdf"
    }

    private nonisolated static func isSupportedImage(_ url: URL) -> Bool {
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) {
            return true
        }
        return false
    }
}
