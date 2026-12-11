import AppKit
import Foundation
import FoundationModels
import Observation
import UniformTypeIdentifiers

struct PageQueueItemState: Identifiable, Sendable {
    let pageNumber: Int
    let displayLabel: String
    var status: PageRunStatus
    var elapsedSeconds: Double?
    var totalTokens: Int?
    var toolCallCount: Int?
    var errorMessage: String?

    var id: Int { pageNumber }
}

@Observable
@MainActor
final class OCRDiagnosticsViewModel {
    var diagnostics: ModelDiagnostics = .current()
    var systemPromptTokenCount: Int?

    // Single-image & active preview state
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

    // Shared prompt & output settings
    var pageReference: String = ""
    var optionalCustomPrompt: String = ""
    var autoSaveEnabled: Bool = true
    var customOutputFolderURL: URL? = OCRExtractionStore.resolveSavedOutputFolder()

    // Multipage document state
    var selectedInputURLs: [URL] = []
    var documentSource: DocumentPageSource?
    var pageRangeInput: String = ""
    var pdfRenderScale: Double = PDFPageRasterizer.defaultScale {
        didSet {
            if abs(oldValue - pdfRenderScale) > 0.001, isMultipageMode {
                reloadPagePreviewForSelection()
            }
        }
    }
    var enableContinuityBridge: Bool = true
    var enableAutoTiling: Bool = true
    var guardRepetitionLoops: Bool = true
    var deduplicateHeadersFooters: Bool = true
    var stitchCrossPageContent: Bool = true

    var pageStates: [PageQueueItemState] = []
    var selectedQueuePageNumber: Int?
    var currentRunningPageNumber: Int?
    var followRunningPage: Bool = true
    var activeBundleURL: URL?
    var activeManifest: DocumentRunManifest?
    var combinedMarkdownURL: URL?
    var combinedMarkdownText: String = ""
    var activityDetailMessage: String?

    // Locked PDF prompt state
    var isPromptingPDFPassword = false
    var pdfPasswordInput: String = ""
    var pendingLockedPDFName: String = ""

    // Run & result state
    var isRunning = false
    var result: OCRRunResult?
    var errorMessage: String?
    var saveStatusMessage: String?

    @ObservationIgnored
    private var extractionsByPage: [Int: SavedOCRExtraction] = [:]
    @ObservationIgnored
    private var lastActivePreprocessingMode: ImagePreprocessingMode = .clarity
    @ObservationIgnored
    private var previewTask: Task<Void, Never>?
    @ObservationIgnored
    private var previewNeedsRefresh = false
    @ObservationIgnored
    private var pageMaterializeTask: Task<Void, Never>?
    @ObservationIgnored
    private var ocrTask: Task<Void, Never>?
    @ObservationIgnored
    private var activeRunID: UUID?
    @ObservationIgnored
    private var activeSourceSecurityURLs: [URL] = []
    @ObservationIgnored
    private var pendingLockedURLs: [URL] = []
    @ObservationIgnored
    private var currentPDFPassword: String?

    private static let sourceBookmarkPrefix = "ocr.sourceBookmark."

    var isMultipageMode: Bool {
        documentSource?.isMultipage == true || !pageStates.isEmpty && (documentSource?.totalSourcePages ?? 0) > 1
    }

    var hasInputLoaded: Bool {
        selectedImageURL != nil || documentSource != nil
    }

    var completedPagesCount: Int {
        pageStates.count(where: { $0.status == .completed })
    }

    var failedPagesCount: Int {
        pageStates.count(where: { $0.status == .failed })
    }

    var pendingPagesCount: Int {
        pageStates.count(where: { $0.status == .pending || $0.status == .running })
    }

    var canResumeActiveBundle: Bool {
        !isRunning && activeBundleURL != nil && pendingPagesCount > 0 && completedPagesCount > 0
    }

    var cumulativeTokensUsed: Int {
        if let manifest = activeManifest {
            return manifest.totalTokensUsed
        }
        return extractionsByPage.values.reduce(0) { $0 + $1.usage.totalTokens }
    }

    var cumulativeElapsedSeconds: Double {
        if let manifest = activeManifest {
            return manifest.totalElapsedSeconds
        }
        return extractionsByPage.values.reduce(0.0) { $0 + $1.elapsedSeconds }
    }

    var estimatedRemainingDescription: String? {
        let done = completedPagesCount
        let remaining = pendingPagesCount
        guard isRunning, done > 0, remaining > 0 else { return nil }
        let avgSeconds = cumulativeElapsedSeconds / Double(done)
        let etaSeconds = avgSeconds * Double(remaining)
        let duration = Duration.seconds(etaSeconds)
        return duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }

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
            systemPromptTokenCount = await ModelDiagnostics.systemPromptTokenCount()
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

    // MARK: - Input Selection

    func selectImage(url: URL) {
        selectInputs(urls: [url])
    }

    func selectInputs(urls: [URL], pdfPassword: String? = nil) {
        guard !urls.isEmpty else { return }
        if isRunning {
            stopOCR()
        }

        cancelPreviewTasks()
        releaseActiveSourceSecurityURLs()
        retainSecurityScopedURLs(urls)

        errorMessage = nil
        saveStatusMessage = nil
        activityDetailMessage = nil
        result = nil
        previewImage = nil
        processedImageDimensions = nil
        extractionsByPage = [:]
        activeBundleURL = nil
        activeManifest = nil
        combinedMarkdownURL = nil
        combinedMarkdownText = ""
        currentRunningPageNumber = nil
        currentPDFPassword = pdfPassword

        do {
            let trimmedRange = pageRangeInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let source = try DocumentPageSource.load(
                urls: urls,
                pageRangeExpression: trimmedRange.isEmpty ? nil : trimmedRange,
                pdfPassword: pdfPassword
            )
            applyLoadedSource(source, urls: urls)
        } catch DocumentPageSourceError.pdfLocked(let lockedURL) {
            pendingLockedURLs = urls
            pendingLockedPDFName = lockedURL.lastPathComponent
            pdfPasswordInput = ""
            isPromptingPDFPassword = true
        } catch {
            documentSource = nil
            pageStates = []
            selectedImageURL = nil
            selectedImage = nil
            imageDimensions = nil
            errorMessage = error.localizedDescription
        }
    }

    func submitPDFPassword() {
        let password = pdfPasswordInput
        isPromptingPDFPassword = false
        guard !pendingLockedURLs.isEmpty else { return }
        let urls = pendingLockedURLs
        pendingLockedURLs = []
        selectInputs(urls: urls, pdfPassword: password)
    }

    func cancelPDFPasswordPrompt() {
        isPromptingPDFPassword = false
        pendingLockedURLs = []
        pdfPasswordInput = ""
    }

    func applyPageRangeFilter() {
        guard !selectedInputURLs.isEmpty else { return }
        let trimmedRange = pageRangeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            errorMessage = nil
            let source = try DocumentPageSource.load(
                urls: selectedInputURLs,
                pageRangeExpression: trimmedRange.isEmpty ? nil : trimmedRange,
                pdfPassword: currentPDFPassword
            )
            documentSource = source
            pageStates = source.pages.map {
                PageQueueItemState(pageNumber: $0.pageNumber, displayLabel: $0.displayLabel, status: .pending)
            }
            activeBundleURL = nil
            activeManifest = nil
            combinedMarkdownURL = nil
            combinedMarkdownText = ""
            extractionsByPage = [:]
            result = nil
            if let firstPage = source.pages.first?.pageNumber {
                inspectQueuePage(firstPage)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func applyLoadedSource(_ source: DocumentPageSource, urls: [URL]) {
        selectedInputURLs = urls
        documentSource = source

        if source.sourceKind == .singleImage,
           !source.isMultipage,
           case .imageFile(let imageURL) = source.pages.first?.kind {
            pageStates = []
            selectedQueuePageNumber = nil
            loadPreviewFromImageURL(imageURL)
            return
        }

        // Multipage flow (PDF, multi-frame TIFF, folder, or multi-image batch)
        pageStates = source.pages.map { item in
            PageQueueItemState(pageNumber: item.pageNumber, displayLabel: item.displayLabel, status: .pending)
        }
        selectedImageURL = nil
        selectedImage = nil
        imageDimensions = nil
        if let firstPage = source.pages.first?.pageNumber {
            inspectQueuePage(firstPage)
        }
    }

    func inspectQueuePage(_ pageNumber: Int) {
        selectedQueuePageNumber = pageNumber

        if let extraction = extractionsByPage[pageNumber] {
            let duration = Duration.seconds(extraction.elapsedSeconds)
            let mdRel = activeManifest?.pages.first(where: { $0.pageNumber == pageNumber })?.markdownFilename
            result = OCRRunResult(
                extraction: extraction,
                elapsedDescription: duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated)),
                savedMarkdownURL: mdRel.flatMap { activeBundleURL?.appendingPathComponent($0) },
                savedJSONURL: nil,
                saveErrorDescription: nil
            )
        } else {
            result = nil
        }

        reloadPagePreviewForSelection()
    }

    private func reloadPagePreviewForSelection() {
        guard let pageNum = selectedQueuePageNumber,
              let item = documentSource?.pages.first(where: { $0.pageNumber == pageNum }) else {
            return
        }

        pageMaterializeTask?.cancel()
        let scale = pdfRenderScale
        let password = currentPDFPassword
        let ppMode = preprocessingMode
        let strength = stampSuppressionStrength

        pageMaterializeTask = Task {
            do {
                let materialized = try await Task.detached(priority: .userInitiated) {
                    try PDFPageRasterizer.materializePage(item, pdfPassword: password, scale: scale)
                }.value
                defer {
                    materialized.cleanupIfTemporary()
                }
                guard !Task.isCancelled else { return }

                guard let image = NSImage(contentsOf: materialized.imageURL) else { return }
                selectedImage = image
                imageDimensions = materialized.dimensionsDescription
                selectedImageURL = materialized.isTemporaryFile ? nil : materialized.imageURL

                if ppMode == .none {
                    previewImage = nil
                    processedImageDimensions = nil
                } else {
                    isPreprocessing = true
                    let processed = try await ImagePreprocessor.processImage(
                        at: materialized.imageURL,
                        mode: ppMode,
                        stampSuppressionStrength: strength
                    )
                    guard !Task.isCancelled else { return }
                    isPreprocessing = false
                    let size = NSSize(width: processed.pixelWidth, height: processed.pixelHeight)
                    previewImage = NSImage(cgImage: processed.cgImage, size: size)
                    processedImageDimensions = processed.dimensionsDescription
                }
            } catch is CancellationError {
                isPreprocessing = false
            } catch {
                isPreprocessing = false
                if !Task.isCancelled {
                    errorMessage = "Preview render failed for page \(pageNum): \(error.localizedDescription)"
                }
            }
        }
    }

    private func loadPreviewFromImageURL(_ url: URL) {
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
        if isMultipageMode {
            reloadPagePreviewForSelection()
            return
        }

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

    // MARK: - Execution

    func startOCR() {
        guard !isRunning else { return }
        if isMultipageMode {
            startMultipageRun(resumeBundleURL: nil, retryFailed: false)
        } else {
            ocrTask?.cancel()
            ocrTask = Task {
                await runSingleImageOCR()
            }
        }
    }

    func resumeActiveBundle(retryFailed: Bool = false) {
        guard !isRunning, let bundleURL = activeBundleURL else { return }
        startMultipageRun(resumeBundleURL: bundleURL, retryFailed: retryFailed)
    }

    func openAndResumeBundle(at bundleURL: URL) {
        if isRunning {
            stopOCR()
        }

        releaseActiveSourceSecurityURLs()
        retainSecurityScopedURLs([bundleURL])

        do {
            errorMessage = nil
            let manifest = try DocumentRunStore.loadManifest(from: bundleURL)
            activeBundleURL = bundleURL
            activeManifest = manifest
            pdfRenderScale = manifest.pdfScale
            preprocessingMode = ImagePreprocessingMode.fromStored(manifest.preprocessingMode) ?? .none
            if let strength = manifest.stampSuppressionStrength {
                stampSuppressionStrength = strength
            }
            pageRangeInput = manifest.pageRangeExpression ?? ""
            optionalCustomPrompt = manifest.customPrompt ?? ""
            enableContinuityBridge = manifest.continuityEnabled ?? true
            enableAutoTiling = manifest.autoTileEnabled ?? true

            // Restore source URL via saved security-scoped bookmark or prompt user if sandbox lacks access.
            var sourceURL = resolveSourceURLForResume(manifest: manifest)
            retainSecurityScopedURLs([sourceURL])
            if !FileManager.default.isReadableFile(atPath: sourceURL.path) {
                if let grantedURL = promptForResumeSourceAccess(expectedName: manifest.sourceName) {
                    sourceURL = grantedURL
                    retainSecurityScopedURLs([sourceURL])
                    saveSourceBookmark(for: sourceURL, runID: manifest.runID)
                }
            }

            let source = try DocumentPageSource.load(
                urls: [sourceURL],
                pageRangeExpression: manifest.pageRangeExpression,
                pdfPassword: currentPDFPassword
            )
            selectedInputURLs = [sourceURL]
            documentSource = source

            pageStates = manifest.pages.map { record in
                PageQueueItemState(
                    pageNumber: record.pageNumber,
                    displayLabel: record.displayLabel,
                    status: record.status,
                    elapsedSeconds: record.elapsedSeconds,
                    totalTokens: record.totalTokens,
                    toolCallCount: record.toolCallCount,
                    errorMessage: record.errorMessage
                )
            }

            // Load completed page extractions and combined document.md for immediate inspection.
            extractionsByPage = loadCompletedExtractions(manifest: manifest, bundleURL: bundleURL)
            let docMDURL = bundleURL.appendingPathComponent(DocumentRunStore.combinedMarkdownFilename)
            if FileManager.default.fileExists(atPath: docMDURL.path),
               let text = try? String(contentsOf: docMDURL, encoding: .utf8) {
                combinedMarkdownURL = docMDURL
                combinedMarkdownText = text
            }

            if let firstInteresting = manifest.pages.first(where: { $0.status == .completed })?.pageNumber
                ?? manifest.pages.first?.pageNumber {
                inspectQueuePage(firstInteresting)
            }

            saveStatusMessage = "Loaded bundle: \(manifest.completedCount)/\(manifest.pages.count) completed."
        } catch {
            errorMessage = "Could not open bundle: \(error.localizedDescription)"
        }
    }

    func stopOCR() {
        guard isRunning else { return }
        activeRunID = nil
        ocrTask?.cancel()
        ocrTask = nil
        isRunning = false
        currentRunningPageNumber = nil
        activityDetailMessage = nil
        saveStatusMessage = nil
        errorMessage = "OCR extraction stopped."
    }

    private func startMultipageRun(resumeBundleURL: URL?, retryFailed: Bool) {
        guard let source = documentSource else {
            errorMessage = "Select a document first."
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
        activityDetailMessage = nil

        if resumeBundleURL == nil {
            result = nil
            extractionsByPage = [:]
            combinedMarkdownURL = nil
            combinedMarkdownText = ""
            activeBundleURL = nil
            activeManifest = nil
            pageStates = source.pages.map {
                PageQueueItemState(pageNumber: $0.pageNumber, displayLabel: $0.displayLabel, status: .pending)
            }
        }

        let assemblyOptions = DocumentAssemblyOptions(
            stripOuterCodeFences: true,
            deduplicateRunningHeadersFooters: deduplicateHeadersFooters,
            stitchSplitParagraphs: stitchCrossPageContent,
            mergeSplitTables: stitchCrossPageContent,
            includePageAnchors: true
        )
        let config = MultipageOCRConfig(
            pdfScale: pdfRenderScale,
            pdfPassword: currentPDFPassword,
            preprocessingMode: preprocessingMode,
            stampSuppressionStrength: stampSuppressionStrength,
            customPrompt: optionalCustomPrompt,
            enableContinuity: enableContinuityBridge,
            enableAutoTiling: enableAutoTiling,
            guardRepetitionLoops: guardRepetitionLoops,
            assemblyOptions: assemblyOptions
        )

        let trimmedRange = pageRangeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveRange = trimmedRange.isEmpty ? nil : trimmedRange
        let outputRoot = autoSaveEnabled ? effectiveOutputFolderURL : nil
        let customOutputToHold = customOutputFolderURL

        ocrTask = Task {
            let didAccessOutput = customOutputToHold?.startAccessingSecurityScopedResource() ?? false
            defer {
                if didAccessOutput {
                    customOutputToHold?.stopAccessingSecurityScopedResource()
                }
                if self.activeRunID == runID {
                    self.isRunning = false
                    self.currentRunningPageNumber = nil
                    self.activityDetailMessage = nil
                    self.ocrTask = nil
                    self.activeRunID = nil
                }
            }

            do {
                let progressCallback: @Sendable (MultipageProgressEvent) async -> Void = { [weak self] event in
                    await MainActor.run {
                        guard let self, self.activeRunID == runID else { return }
                        self.handleMultipageProgress(event)
                    }
                }

                if let resumeBundleURL {
                    _ = try await MultipageOCRRunner.resume(
                        bundleURL: resumeBundleURL,
                        retryFailed: retryFailed,
                        overrideConfig: config,
                        assemblyOptions: assemblyOptions,
                        onProgress: progressCallback
                    )
                } else {
                    _ = try await MultipageOCRRunner.runNew(
                        source: source,
                        pageRangeExpression: effectiveRange,
                        config: config,
                        outputRootFolder: outputRoot,
                        onProgress: progressCallback
                    )
                }
            } catch is CancellationError {
                if activeRunID == runID {
                    errorMessage = "OCR extraction paused/stopped. Completed pages remain saved."
                }
            } catch {
                if activeRunID == runID {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func handleMultipageProgress(_ event: MultipageProgressEvent) {
        switch event {
        case .started(let manifest, let bundleURL):
            activeManifest = manifest
            activeBundleURL = bundleURL
            if let sourceURL = selectedInputURLs.first {
                saveSourceBookmark(for: sourceURL, runID: manifest.runID)
            }
            if let bundleURL {
                saveStatusMessage = "Saving bundle: \(bundleURL.lastPathComponent)"
            }

        case .pageStarted(let pageNumber, let queueIndex, let totalInQueue):
            currentRunningPageNumber = pageNumber
            activityDetailMessage = "Extracting page \(pageNumber) (\(queueIndex + 1) of \(totalInQueue))…"
            updatePageState(pageNumber) { state in
                state.status = .running
                state.errorMessage = nil
            }
            if followRunningPage {
                inspectQueuePage(pageNumber)
            }

        case .pageRetrying(let pageNumber, let reason):
            activityDetailMessage = "Page \(pageNumber): \(reason)"

        case .pageCompleted(let record, let extraction, _, _):
            extractionsByPage[record.pageNumber] = extraction
            updatePageState(record.pageNumber) { state in
                state.status = .completed
                state.elapsedSeconds = extraction.elapsedSeconds
                state.totalTokens = extraction.usage.totalTokens
                state.toolCallCount = extraction.toolCalls.count
                state.errorMessage = nil
            }
            if var manifest = activeManifest {
                manifest.updateRecord(for: record.pageNumber) { rec in
                    rec.status = .completed
                    rec.markdownFilename = record.markdownFilename
                    rec.jsonFilename = record.jsonFilename
                    rec.elapsedSeconds = extraction.elapsedSeconds
                    rec.inputTokens = extraction.usage.inputTokens
                    rec.outputTokens = extraction.usage.outputTokens
                    rec.totalTokens = extraction.usage.totalTokens
                    rec.toolCallCount = extraction.toolCalls.count
                    rec.errorMessage = nil
                    rec.completenessWarning = extraction.completenessWarning
                }
                activeManifest = manifest
            }

            if let bundleURL = activeBundleURL {
                let docURL = bundleURL.appendingPathComponent(DocumentRunStore.combinedMarkdownFilename)
                combinedMarkdownURL = docURL
                if let text = try? String(contentsOf: docURL, encoding: .utf8) {
                    combinedMarkdownText = text
                }
            } else {
                rebuildInMemoryCombinedMarkdown()
            }

            if selectedQueuePageNumber == record.pageNumber {
                inspectQueuePage(record.pageNumber)
            }

        case .pageFailed(let record, _, _):
            updatePageState(record.pageNumber) { state in
                state.status = .failed
                state.errorMessage = record.errorMessage
            }
            if var manifest = activeManifest {
                manifest.updateRecord(for: record.pageNumber) { rec in
                    rec.status = .failed
                    rec.errorMessage = record.errorMessage
                }
                activeManifest = manifest
            }

        case .finished(let manifest, let bundleURL, let combinedURL):
            activeManifest = manifest
            activeBundleURL = bundleURL
            currentRunningPageNumber = nil
            activityDetailMessage = nil

            if let combinedURL, let text = try? String(contentsOf: combinedURL, encoding: .utf8) {
                combinedMarkdownURL = combinedURL
                combinedMarkdownText = text
            } else {
                rebuildInMemoryCombinedMarkdown()
            }

            if manifest.failedCount > 0 {
                saveStatusMessage = "Finished: \(manifest.completedCount)/\(manifest.pages.count) pages (\(manifest.failedCount) failed)."
            } else {
                saveStatusMessage = "Completed \(manifest.completedCount)/\(manifest.pages.count) pages • \(manifest.totalTokensUsed) tokens."
            }
        }
    }

    private func rebuildInMemoryCombinedMarkdown() {
        let assembledPages = pageStates
            .filter { $0.status == .completed }
            .compactMap { state -> AssembledInputPage? in
                guard let ext = extractionsByPage[state.pageNumber] else { return nil }
                return AssembledInputPage(
                    pageNumber: state.pageNumber,
                    markdown: ext.finalResponse,
                    printedPageLabel: ext.printedPageLabel
                )
            }
        let options = DocumentAssemblyOptions(
            stripOuterCodeFences: true,
            deduplicateRunningHeadersFooters: deduplicateHeadersFooters,
            stitchSplitParagraphs: stitchCrossPageContent,
            mergeSplitTables: stitchCrossPageContent,
            includePageAnchors: true
        )
        combinedMarkdownText = DocumentAssembler.assemble(pages: assembledPages, options: options)
    }

    private func updatePageState(_ pageNumber: Int, _ update: (inout PageQueueItemState) -> Void) {
        guard let idx = pageStates.firstIndex(where: { $0.pageNumber == pageNumber }) else { return }
        update(&pageStates[idx])
    }

    private func runSingleImageOCR() async {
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
        let trimmedPageRef = pageReference.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let request = SinglePageOCRRequest(
                imageURL: imageURL,
                imageDimensions: imageDimensions,
                pageReference: trimmedPageRef,
                customPrompt: trimmedCustomPrompt,
                preprocessingMode: preprocessingMode,
                stampSuppressionStrength: stampSuppressionStrength,
                outputFolderURL: autoSaveEnabled ? effectiveOutputFolderURL : nil
            )

            let runResult = try await SinglePageOCRExtractionRunner.run(request) { [weak self] processed in
                await MainActor.run {
                    guard let self, self.activeRunID == runID else { return }
                    let size = NSSize(width: processed.pixelWidth, height: processed.pixelHeight)
                    self.previewImage = NSImage(cgImage: processed.cgImage, size: size)
                    self.processedImageDimensions = processed.dimensionsDescription
                }
            }
            try Task.checkCancellation()
            guard activeRunID == runID else { return }

            if let savedMD = runResult.savedMarkdownURL {
                saveStatusMessage = "Auto-saved \(savedMD.lastPathComponent) (+ .json)"
            } else if let saveErr = runResult.saveErrorDescription {
                saveStatusMessage = "Auto-save failed: \(saveErr)"
            }

            result = runResult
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

    // MARK: - Export & Reveal

    enum ExportFormat {
        case markdown
        case json
    }

    func exportCombinedMarkdown() {
        guard !combinedMarkdownText.isEmpty else { return }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.title = "Export Combined Document Markdown"
        let mdType = UTType(filenameExtension: "md") ?? .plainText
        panel.allowedContentTypes = [mdType]
        let baseStem = (documentSource?.primaryURL.deletingPathExtension().lastPathComponent) ?? "document"
        panel.nameFieldStringValue = "\(baseStem)_extracted.md"

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return
        }

        do {
            errorMessage = nil
            try combinedMarkdownText.write(to: destinationURL, atomically: true, encoding: .utf8)
            saveStatusMessage = "Exported \(destinationURL.lastPathComponent)"
        } catch {
            errorMessage = "Export failed: \(error.localizedDescription)"
        }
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
        if let combinedURL = combinedMarkdownURL {
            NSWorkspace.shared.activateFileViewerSelecting([combinedURL])
        } else if let bundleURL = activeBundleURL {
            NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
        } else if let mdURL = result?.savedMarkdownURL {
            NSWorkspace.shared.activateFileViewerSelecting([mdURL])
        } else if let folder = effectiveOutputFolderURL {
            NSWorkspace.shared.open(folder)
        }
    }

    // MARK: - Helpers & Sandbox Bookmarks

    private func cancelPreviewTasks() {
        previewTask?.cancel()
        previewTask = nil
        previewNeedsRefresh = false
        pageMaterializeTask?.cancel()
        pageMaterializeTask = nil
        isPreprocessing = false
    }

    private func retainSecurityScopedURLs(_ urls: [URL]) {
        for url in urls where url.startAccessingSecurityScopedResource() {
            activeSourceSecurityURLs.append(url)
        }
    }

    private func releaseActiveSourceSecurityURLs() {
        for url in activeSourceSecurityURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeSourceSecurityURLs.removeAll()
    }

    private func saveSourceBookmark(for url: URL, runID: UUID) {
        if let data = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(data, forKey: Self.sourceBookmarkPrefix + runID.uuidString)
        }
    }

    private func resolveSourceURLForResume(manifest: DocumentRunManifest) -> URL {
        let key = Self.sourceBookmarkPrefix + manifest.runID.uuidString
        if let data = UserDefaults.standard.data(forKey: key) {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                return resolved
            }
        }
        return URL(fileURLWithPath: manifest.sourcePath)
    }

    private func promptForResumeSourceAccess(expectedName: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Locate Source Document"
        panel.message = "Grant read access to '\(expectedName)' to resume extraction."
        panel.prompt = "Grant Access"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func loadCompletedExtractions(
        manifest: DocumentRunManifest,
        bundleURL: URL
    ) -> [Int: SavedOCRExtraction] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var loaded: [Int: SavedOCRExtraction] = [:]

        for record in manifest.pages where record.status == .completed {
            guard let jsonRel = record.jsonFilename else { continue }
            let jsonURL = bundleURL.appendingPathComponent(jsonRel)
            if let data = try? Data(contentsOf: jsonURL),
               let ext = try? decoder.decode(SavedOCRExtraction.self, from: data) {
                loaded[record.pageNumber] = ext
            }
        }
        return loaded
    }
}
