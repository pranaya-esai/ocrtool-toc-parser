import Foundation
import FoundationModels

struct MultipageOCRConfig: Sendable {
    var pdfScale: Double = PDFPageRasterizer.defaultScale
    var pdfPassword: String? = nil
    var preprocessingMode: ImagePreprocessingMode = .none
    var stampSuppressionStrength: Double = 0.90
    var customPrompt: String? = nil
    var enableContinuity: Bool = false
    var enableAutoTiling: Bool = true
    var forcedTileCount: Int? = nil
    var guardRepetitionLoops: Bool = true
    var retryIfToolNotCalled: Bool = true
    var maxTransientRetries: Int = 1
    var assemblyOptions: DocumentAssemblyOptions = DocumentAssemblyOptions()

    init(
        pdfScale: Double = PDFPageRasterizer.defaultScale,
        pdfPassword: String? = nil,
        preprocessingMode: ImagePreprocessingMode = .none,
        stampSuppressionStrength: Double = 0.90,
        customPrompt: String? = nil,
        enableContinuity: Bool = false,
        enableAutoTiling: Bool = true,
        forcedTileCount: Int? = nil,
        guardRepetitionLoops: Bool = true,
        retryIfToolNotCalled: Bool = true,
        maxTransientRetries: Int = 1,
        assemblyOptions: DocumentAssemblyOptions = DocumentAssemblyOptions()
    ) {
        self.pdfScale = pdfScale
        self.pdfPassword = pdfPassword
        self.preprocessingMode = preprocessingMode
        self.stampSuppressionStrength = stampSuppressionStrength
        self.customPrompt = customPrompt
        self.enableContinuity = enableContinuity
        self.enableAutoTiling = enableAutoTiling
        self.forcedTileCount = forcedTileCount
        self.guardRepetitionLoops = guardRepetitionLoops
        self.retryIfToolNotCalled = retryIfToolNotCalled
        self.maxTransientRetries = maxTransientRetries
        self.assemblyOptions = assemblyOptions
    }
}

enum MultipageProgressEvent: Sendable {
    case started(manifest: DocumentRunManifest, bundleURL: URL?)
    case pageStarted(pageNumber: Int, queueIndex: Int, totalInQueue: Int)
    case pageRetrying(pageNumber: Int, reason: String)
    case pageCompleted(record: PageRunRecord, extraction: SavedOCRExtraction, queueIndex: Int, totalInQueue: Int)
    case pageFailed(record: PageRunRecord, queueIndex: Int, totalInQueue: Int)
    case finished(manifest: DocumentRunManifest, bundleURL: URL?, combinedMarkdownURL: URL?)
}

struct MultipageRunResult: Sendable {
    let manifest: DocumentRunManifest
    let bundleURL: URL?
    let combinedMarkdownURL: URL?
    let extractions: [SavedOCRExtraction]
}

private struct PreparedPageInput: Sendable {
    let item: DocumentPageItem
    let effectiveImageURL: URL
    let sourceDimensions: String
    let processedDimensions: String
    let temporaryURLsToCleanup: [URL]

    nonisolated func cleanup() {
        for url in temporaryURLsToCleanup {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Pipelined multipage OCR engine with optional Continuity Bridge, repetition-loop guard, and auto-tiling fallback.
enum MultipageOCRRunner {
    nonisolated static func runNew(
        source: DocumentPageSource,
        pageRangeExpression: String? = nil,
        config: MultipageOCRConfig = MultipageOCRConfig(),
        outputRootFolder: URL?,
        onProgress: (@Sendable (MultipageProgressEvent) async -> Void)? = nil
    ) async throws -> MultipageRunResult {
        let diagnostics = ModelDiagnostics.current()
        guard diagnostics.isAvailable else {
            throw SinglePageOCRExtractionError.modelUnavailable(diagnostics.availabilityDescription)
        }
        guard diagnostics.supportsVision else {
            throw SinglePageOCRExtractionError.visionUnsupported(diagnostics.variantName)
        }

        let bundleURL: URL?
        let manifest: DocumentRunManifest

        if let outputRootFolder {
            let created = try DocumentRunStore.createBundle(
                for: source,
                pageRangeExpression: pageRangeExpression,
                pdfScale: config.pdfScale,
                preprocessingMode: config.preprocessingMode,
                stampSuppressionStrength: config.stampSuppressionStrength,
                customPrompt: config.customPrompt,
                continuityEnabled: config.enableContinuity,
                autoTileEnabled: config.enableAutoTiling,
                diagnostics: diagnostics,
                in: outputRootFolder
            )
            bundleURL = created.bundleURL
            manifest = created.manifest
        } else {
            bundleURL = nil
            manifest = makeTransientManifest(
                source: source,
                pageRangeExpression: pageRangeExpression,
                config: config,
                diagnostics: diagnostics
            )
        }

        return try await executeQueue(
            source: source,
            manifest: manifest,
            bundleURL: bundleURL,
            retryFailed: false,
            config: config,
            onProgress: onProgress
        )
    }

    nonisolated static func resume(
        bundleURL: URL,
        retryFailed: Bool = false,
        overrideConfig: MultipageOCRConfig? = nil,
        assemblyOptions: DocumentAssemblyOptions = DocumentAssemblyOptions(),
        onProgress: (@Sendable (MultipageProgressEvent) async -> Void)? = nil
    ) async throws -> MultipageRunResult {
        let diagnostics = ModelDiagnostics.current()
        guard diagnostics.isAvailable else {
            throw SinglePageOCRExtractionError.modelUnavailable(diagnostics.availabilityDescription)
        }
        guard diagnostics.supportsVision else {
            throw SinglePageOCRExtractionError.visionUnsupported(diagnostics.variantName)
        }

        let manifest = try DocumentRunStore.loadManifest(from: bundleURL)
        let effectiveConfig = overrideConfig ?? MultipageOCRConfig(
            pdfScale: manifest.pdfScale,
            pdfPassword: nil,
            preprocessingMode: ImagePreprocessingMode.fromStored(manifest.preprocessingMode) ?? .none,
            stampSuppressionStrength: manifest.stampSuppressionStrength ?? 0.90,
            customPrompt: manifest.customPrompt,
            enableContinuity: manifest.continuityEnabled ?? false,
            enableAutoTiling: manifest.autoTileEnabled ?? true,
            assemblyOptions: assemblyOptions
        )

        let sourceURL = URL(fileURLWithPath: manifest.sourcePath)
        let source = try DocumentPageSource.load(
            urls: [sourceURL],
            pageRangeExpression: manifest.pageRangeExpression,
            pdfPassword: effectiveConfig.pdfPassword
        )

        return try await executeQueue(
            source: source,
            manifest: manifest,
            bundleURL: bundleURL,
            retryFailed: retryFailed,
            config: effectiveConfig,
            onProgress: onProgress
        )
    }

    private nonisolated static func executeQueue(
        source: DocumentPageSource,
        manifest initialManifest: DocumentRunManifest,
        bundleURL: URL?,
        retryFailed: Bool,
        config: MultipageOCRConfig,
        onProgress: (@Sendable (MultipageProgressEvent) async -> Void)?
    ) async throws -> MultipageRunResult {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: "Multipage OCR Extraction"
        )
        defer {
            ProcessInfo.processInfo.endActivity(activity)
        }

        var manifest = initialManifest
        let pageLookup = Dictionary(uniqueKeysWithValues: source.pages.map { ($0.pageNumber, $0) })
        let targetPageNumbers = manifest.pageNumbersToRun(retryFailed: retryFailed)
        let queue = targetPageNumbers.compactMap { pageLookup[$0] }

        await onProgress?(.started(manifest: manifest, bundleURL: bundleURL))

        var extractions: [SavedOCRExtraction] = []
        var combinedMarkdownURL: URL?

        guard !queue.isEmpty else {
            if let bundleURL {
                combinedMarkdownURL = try? DocumentRunStore.rebuildCombinedMarkdown(
                    manifest: manifest,
                    in: bundleURL,
                    options: config.assemblyOptions
                )
            }
            await onProgress?(.finished(manifest: manifest, bundleURL: bundleURL, combinedMarkdownURL: combinedMarkdownURL))
            return MultipageRunResult(
                manifest: manifest,
                bundleURL: bundleURL,
                combinedMarkdownURL: combinedMarkdownURL,
                extractions: extractions
            )
        }

        // Seed continuity from the page immediately preceding the first queued page if resuming.
        var previousContinuity: PageContinuityContext? = seedPreviousContinuity(
            beforePageNumber: queue[0].pageNumber,
            manifest: manifest,
            bundleURL: bundleURL,
            enabled: config.enableContinuity
        )

        var currentPrepTask: Task<PreparedPageInput, Error>? = startPreparationTask(for: queue[0], config: config)
        defer {
            if let task = currentPrepTask {
                task.cancel()
                Task.detached {
                    if let prepared = try? await task.value {
                        prepared.cleanup()
                    }
                }
            }
        }

        for index in queue.indices {
            try Task.checkCancellation()
            let item = queue[index]

            let nextPrepTask: Task<PreparedPageInput, Error>? = (index + 1 < queue.count)
                ? startPreparationTask(for: queue[index + 1], config: config)
                : nil

            let activePrepTask = currentPrepTask ?? startPreparationTask(for: item, config: config)
            currentPrepTask = nextPrepTask

            manifest.updateRecord(for: item.pageNumber) { record in
                record.status = .running
                record.attempts += 1
                record.errorMessage = nil
            }
            if let bundleURL {
                try? DocumentRunStore.saveManifest(manifest, to: bundleURL)
            }
            await onProgress?(.pageStarted(pageNumber: item.pageNumber, queueIndex: index, totalInQueue: queue.count))

            // Continuity applies only when pages are directly consecutive.
            let applicableContinuity: PageContinuityContext? = {
                guard config.enableContinuity,
                      let prev = previousContinuity,
                      item.pageNumber == prev.sourcePageNumber + 1 else {
                    return nil
                }
                return prev
            }()

            var preparedInput: PreparedPageInput?
            defer {
                preparedInput?.cleanup()
            }

            do {
                let prepared = try await activePrepTask.value
                preparedInput = prepared
                try Task.checkCancellation()

                let extraction = try await extractPreparedPageWithFallback(
                    prepared,
                    documentRunID: manifest.runID,
                    continuity: applicableContinuity,
                    config: config,
                    onRetrying: { reason in
                        await onProgress?(.pageRetrying(pageNumber: item.pageNumber, reason: reason))
                    }
                )
                try Task.checkCancellation()

                var mdRel: String?
                var jsonRel: String?
                if let bundleURL {
                    let saved = try DocumentRunStore.savePageExtraction(
                        extraction,
                        pageNumber: item.pageNumber,
                        totalSourcePages: manifest.totalSourcePages,
                        to: bundleURL
                    )
                    mdRel = saved.markdownRelativePath
                    jsonRel = saved.jsonRelativePath
                }

                manifest.updateRecord(for: item.pageNumber) { record in
                    record.status = .completed
                    record.markdownFilename = mdRel
                    record.jsonFilename = jsonRel
                    record.elapsedSeconds = extraction.elapsedSeconds
                    record.inputTokens = extraction.usage.inputTokens
                    record.outputTokens = extraction.usage.outputTokens
                    record.totalTokens = extraction.usage.totalTokens
                    record.toolCallCount = extraction.toolCalls.count
                    record.errorMessage = nil
                }

                if let bundleURL {
                    try DocumentRunStore.saveManifest(manifest, to: bundleURL)
                    combinedMarkdownURL = try DocumentRunStore.rebuildCombinedMarkdown(
                        manifest: manifest,
                        in: bundleURL,
                        options: config.assemblyOptions
                    )
                }

                if config.enableContinuity {
                    previousContinuity = PageContinuityExtractor.extract(
                        from: extraction.finalResponse,
                        pageNumber: item.pageNumber
                    )
                } else {
                    previousContinuity = nil
                }

                extractions.append(extraction)
                if let updatedRecord = manifest.pages.first(where: { $0.pageNumber == item.pageNumber }) {
                    await onProgress?(.pageCompleted(
                        record: updatedRecord,
                        extraction: extraction,
                        queueIndex: index,
                        totalInQueue: queue.count
                    ))
                }
            } catch is CancellationError {
                manifest.updateRecord(for: item.pageNumber) { record in
                    record.status = .pending
                    record.errorMessage = "Cancelled"
                }
                if let bundleURL {
                    try? DocumentRunStore.saveManifest(manifest, to: bundleURL)
                }
                throw CancellationError()
            } catch {
                previousContinuity = nil
                manifest.updateRecord(for: item.pageNumber) { record in
                    record.status = .failed
                    record.errorMessage = error.localizedDescription
                }
                if let bundleURL {
                    try? DocumentRunStore.saveManifest(manifest, to: bundleURL)
                }
                if let failedRecord = manifest.pages.first(where: { $0.pageNumber == item.pageNumber }) {
                    await onProgress?(.pageFailed(record: failedRecord, queueIndex: index, totalInQueue: queue.count))
                }
            }
        }

        currentPrepTask = nil
        await onProgress?(.finished(manifest: manifest, bundleURL: bundleURL, combinedMarkdownURL: combinedMarkdownURL))

        return MultipageRunResult(
            manifest: manifest,
            bundleURL: bundleURL,
            combinedMarkdownURL: combinedMarkdownURL,
            extractions: extractions
        )
    }

    private nonisolated static func seedPreviousContinuity(
        beforePageNumber pageNumber: Int,
        manifest: DocumentRunManifest,
        bundleURL: URL?,
        enabled: Bool
    ) -> PageContinuityContext? {
        guard enabled, pageNumber > 1, let bundleURL else { return nil }
        let prevNumber = pageNumber - 1
        guard let prevRecord = manifest.pages.first(where: { $0.pageNumber == prevNumber && $0.status == .completed }),
              let jsonRel = prevRecord.jsonFilename else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: bundleURL.appendingPathComponent(jsonRel)),
              let prevExtraction = try? decoder.decode(SavedOCRExtraction.self, from: data) else {
            return nil
        }
        return PageContinuityExtractor.extract(from: prevExtraction.finalResponse, pageNumber: prevNumber)
    }

    private nonisolated static func startPreparationTask(
        for item: DocumentPageItem,
        config: MultipageOCRConfig
    ) -> Task<PreparedPageInput, Error> {
        Task.detached(priority: .userInitiated) {
            try await preparePage(item, config: config)
        }
    }

    private nonisolated static func preparePage(
        _ item: DocumentPageItem,
        config: MultipageOCRConfig
    ) async throws -> PreparedPageInput {
        let didAccess = item.sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                item.sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let materialized = try PDFPageRasterizer.materializePage(
            item,
            pdfPassword: config.pdfPassword,
            scale: config.pdfScale
        )

        if config.preprocessingMode == .none {
            let tempList = materialized.isTemporaryFile ? [materialized.imageURL] : []
            return PreparedPageInput(
                item: item,
                effectiveImageURL: materialized.imageURL,
                sourceDimensions: materialized.dimensionsDescription,
                processedDimensions: materialized.dimensionsDescription,
                temporaryURLsToCleanup: tempList
            )
        }

        defer {
            materialized.cleanupIfTemporary()
        }

        let processed = try await ImagePreprocessor.processImage(
            at: materialized.imageURL,
            mode: config.preprocessingMode,
            stampSuppressionStrength: config.stampSuppressionStrength
        )
        let processedURL = try ImagePreprocessor.writeTemporaryPNG(from: processed.cgImage)

        return PreparedPageInput(
            item: item,
            effectiveImageURL: processedURL,
            sourceDimensions: materialized.dimensionsDescription,
            processedDimensions: processed.dimensionsDescription,
            temporaryURLsToCleanup: [processedURL]
        )
    }

    private nonisolated static func extractPreparedPageWithFallback(
        _ prepared: PreparedPageInput,
        documentRunID: UUID,
        continuity: PageContinuityContext?,
        config: MultipageOCRConfig,
        onRetrying: @Sendable (String) async -> Void
    ) async throws -> SavedOCRExtraction {
        if let forcedTiles = config.forcedTileCount, forcedTiles >= 2 {
            return try await runTiledExtraction(
                prepared,
                tileCount: forcedTiles,
                documentRunID: documentRunID,
                continuity: continuity,
                config: config,
                onRetrying: onRetrying
            )
        }

        do {
            return try await runSingleImageWithGuards(
                imageURL: prepared.effectiveImageURL,
                imageDimensions: prepared.sourceDimensions,
                processedDimensions: prepared.processedDimensions,
                pageReference: "\(prepared.item.pageNumber)",
                sourceImageName: prepared.item.sourceURL.lastPathComponent,
                sourceImagePath: prepared.item.sourceURL.path,
                documentRunID: documentRunID,
                pageNumber: prepared.item.pageNumber,
                totalPages: prepared.item.totalSourcePages,
                tileIndex: nil,
                continuity: continuity,
                config: config,
                extraReminder: nil,
                onRetrying: onRetrying
            )
        } catch let error as LanguageModelError where isContextExceeded(error) && config.enableAutoTiling {
            await onRetrying("Context window exceeded; auto-tiling page into 2 horizontal bands")
            do {
                return try await runTiledExtraction(
                    prepared,
                    tileCount: 2,
                    documentRunID: documentRunID,
                    continuity: continuity,
                    config: config,
                    onRetrying: onRetrying
                )
            } catch let secondError as LanguageModelError where isContextExceeded(secondError) {
                await onRetrying("2-tile split still exceeded context; retrying with 3 horizontal bands")
                return try await runTiledExtraction(
                    prepared,
                    tileCount: 3,
                    documentRunID: documentRunID,
                    continuity: continuity,
                    config: config,
                    onRetrying: onRetrying
                )
            }
        }
    }

    private nonisolated static func runTiledExtraction(
        _ prepared: PreparedPageInput,
        tileCount: Int,
        documentRunID: UUID,
        continuity: PageContinuityContext?,
        config: MultipageOCRConfig,
        onRetrying: @Sendable (String) async -> Void
    ) async throws -> SavedOCRExtraction {
        let slices = try PageTiler.sliceImageToTemporaryPNGs(
            at: prepared.effectiveImageURL,
            tileCount: tileCount,
            pageNumber: prepared.item.pageNumber
        )
        defer {
            for slice in slices {
                slice.cleanup()
            }
        }

        var tileExtractions: [SavedOCRExtraction] = []
        var currentContinuity = continuity

        for slice in slices {
            try Task.checkCancellation()
            let tileHint = "Part \(slice.tileIndex) of \(slice.totalTiles) of this page (cropped horizontal band; extract only content visible in this band)."
            let tileExtraction = try await runSingleImageWithGuards(
                imageURL: slice.imageURL,
                imageDimensions: slice.dimensionsDescription,
                processedDimensions: slice.dimensionsDescription,
                pageReference: "\(prepared.item.pageNumber)_tile\(slice.tileIndex)",
                sourceImageName: prepared.item.sourceURL.lastPathComponent,
                sourceImagePath: prepared.item.sourceURL.path,
                documentRunID: documentRunID,
                pageNumber: prepared.item.pageNumber,
                totalPages: prepared.item.totalSourcePages,
                tileIndex: slice.tileIndex,
                continuity: currentContinuity,
                config: config,
                extraReminder: tileHint,
                onRetrying: onRetrying
            )
            tileExtractions.append(tileExtraction)
            currentContinuity = PageContinuityExtractor.extract(
                from: tileExtraction.finalResponse,
                pageNumber: prepared.item.pageNumber
            )
        }

        return PageTiler.mergeTileExtractions(
            tileExtractions,
            documentRunID: documentRunID,
            pageNumber: prepared.item.pageNumber,
            totalPages: prepared.item.totalSourcePages,
            sourceImageName: prepared.item.sourceURL.lastPathComponent,
            sourceImagePath: prepared.item.sourceURL.path,
            sourceDimensions: prepared.sourceDimensions,
            preprocessingMode: config.preprocessingMode,
            stampSuppressionStrength: config.stampSuppressionStrength,
            customPrompt: config.customPrompt
        )
    }

    private nonisolated static func runSingleImageWithGuards(
        imageURL: URL,
        imageDimensions: String,
        processedDimensions: String,
        pageReference: String,
        sourceImageName: String,
        sourceImagePath: String,
        documentRunID: UUID,
        pageNumber: Int,
        totalPages: Int,
        tileIndex: Int?,
        continuity: PageContinuityContext?,
        config: MultipageOCRConfig,
        extraReminder: String?,
        onRetrying: @Sendable (String) async -> Void
    ) async throws -> SavedOCRExtraction {
        let baseCustomPrompt = buildPageCustomPrompt(
            continuity: continuity,
            userCustomPrompt: config.customPrompt,
            extraReminder: extraReminder
        )

        var lastError: Error?
        let totalAttemptsAllowed = 1 + max(0, config.maxTransientRetries)

        for attempt in 1...totalAttemptsAllowed {
            try Task.checkCancellation()
            do {
                let initialRequest = SinglePageOCRRequest(
                    imageURL: imageURL,
                    imageDimensions: imageDimensions,
                    pageReference: pageReference,
                    customPrompt: baseCustomPrompt,
                    preprocessingMode: config.preprocessingMode,
                    stampSuppressionStrength: config.stampSuppressionStrength,
                    outputFolderURL: nil,
                    skipPreprocessing: true,
                    reportedProcessedDimensions: processedDimensions,
                    documentRunID: documentRunID,
                    pageNumber: pageNumber,
                    totalPages: totalPages,
                    tileIndex: tileIndex,
                    reportedImageName: sourceImageName,
                    reportedImagePath: sourceImagePath
                )

                var extraction = try await SinglePageOCRExtractionRunner.run(initialRequest).extraction

                // Guard 1: ensure getText was actually invoked.
                if config.retryIfToolNotCalled && !extraction.toolCalls.contains(where: { $0.toolName == "getText" }) {
                    await onRetrying("getText was not invoked; retrying once")
                    let toolReminder = [baseCustomPrompt, "IMPORTANT: You must call `getText` on the attached image first before producing Markdown."]
                        .compactMap { $0 }
                        .joined(separator: "\n")
                    let retryReq = SinglePageOCRRequest(
                        imageURL: imageURL,
                        imageDimensions: imageDimensions,
                        pageReference: pageReference,
                        customPrompt: toolReminder,
                        preprocessingMode: config.preprocessingMode,
                        stampSuppressionStrength: config.stampSuppressionStrength,
                        outputFolderURL: nil,
                        skipPreprocessing: true,
                        reportedProcessedDimensions: processedDimensions,
                        documentRunID: documentRunID,
                        pageNumber: pageNumber,
                        totalPages: totalPages,
                        tileIndex: tileIndex,
                        reportedImageName: sourceImageName,
                        reportedImagePath: sourceImagePath
                    )
                    extraction = try await SinglePageOCRExtractionRunner.run(retryReq).extraction
                }

                // Guard 2: detect degenerative repetition loops or phantom empty table rows.
                if config.guardRepetitionLoops, let loop = RepetitionLoopDetector.detect(in: extraction.finalResponse) {
                    await onRetrying("\(loop.reason); retrying once with anti-loop guard")
                    let loopGuardText = "CRITICAL: Output each visible item once only. Do not repeat earlier paragraphs/headings and do not invent empty numbered table rows."
                    let antiLoopPrompt = [baseCustomPrompt, loopGuardText]
                        .compactMap { $0 }
                        .joined(separator: "\n")
                    let retryReq = SinglePageOCRRequest(
                        imageURL: imageURL,
                        imageDimensions: imageDimensions,
                        pageReference: pageReference,
                        customPrompt: antiLoopPrompt,
                        preprocessingMode: config.preprocessingMode,
                        stampSuppressionStrength: config.stampSuppressionStrength,
                        outputFolderURL: nil,
                        skipPreprocessing: true,
                        reportedProcessedDimensions: processedDimensions,
                        documentRunID: documentRunID,
                        pageNumber: pageNumber,
                        totalPages: totalPages,
                        tileIndex: tileIndex,
                        reportedImageName: sourceImageName,
                        reportedImagePath: sourceImagePath
                    )
                    let retryExtraction = try await SinglePageOCRExtractionRunner.run(retryReq).extraction

                    if RepetitionLoopDetector.detect(in: retryExtraction.finalResponse) == nil {
                        return retryExtraction
                    }

                    // If retry also looped, keep the cleaner trimmed prefix so document.md stays unpolluted.
                    let trimmedContent = RepetitionLoopDetector.trimDetectedLoop(in: retryExtraction.finalResponse)
                    return SavedOCRExtraction(
                        id: retryExtraction.id,
                        createdAt: retryExtraction.createdAt,
                        pageReference: retryExtraction.pageReference,
                        imageName: retryExtraction.imageName,
                        imagePath: retryExtraction.imagePath,
                        imageDimensions: retryExtraction.imageDimensions,
                        preprocessingMode: retryExtraction.preprocessingMode,
                        processedImageDimensions: retryExtraction.processedImageDimensions,
                        stampSuppressionStrength: retryExtraction.stampSuppressionStrength,
                        modelVariant: retryExtraction.modelVariant,
                        contextSize: retryExtraction.contextSize,
                        systemPrompt: retryExtraction.systemPrompt,
                        customPrompt: retryExtraction.customPrompt,
                        elapsedSeconds: retryExtraction.elapsedSeconds,
                        usage: retryExtraction.usage,
                        toolCalls: retryExtraction.toolCalls,
                        rawToolOutputs: retryExtraction.rawToolOutputs,
                        finalResponse: trimmedContent,
                        documentRunID: retryExtraction.documentRunID,
                        pageNumber: retryExtraction.pageNumber,
                        totalPages: retryExtraction.totalPages,
                        tileIndex: retryExtraction.tileIndex,
                        printedPageLabel: retryExtraction.printedPageLabel
                    )
                }

                return extraction
            } catch is CancellationError {
                throw CancellationError()
            } catch let lmError as LanguageModelError where isContextExceeded(lmError) {
                // Propagate context-size errors immediately so auto-tiling can catch and slice the page.
                throw lmError
            } catch {
                lastError = error
                if attempt < totalAttemptsAllowed {
                    await onRetrying("Attempt \(attempt) failed (\(error.localizedDescription)); retrying")
                }
            }
        }

        throw lastError ?? SinglePageOCRExtractionError.modelUnavailable("Unknown extraction error")
    }

    private nonisolated static func isContextExceeded(_ error: LanguageModelError) -> Bool {
        if case .contextSizeExceeded = error {
            return true
        }
        return false
    }

    private nonisolated static func buildPageCustomPrompt(
        continuity: PageContinuityContext?,
        userCustomPrompt: String?,
        extraReminder: String?
    ) -> String? {
        var parts: [String] = []
        if let continuityBlock = continuity?.formatPromptContext() {
            parts.append(continuityBlock)
        }
        if let extraReminder, !extraReminder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(extraReminder)
        }
        let trimmedUser = (userCustomPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            parts.append(trimmedUser)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    private nonisolated static func makeTransientManifest(
        source: DocumentPageSource,
        pageRangeExpression: String?,
        config: MultipageOCRConfig,
        diagnostics: ModelDiagnostics
    ) -> DocumentRunManifest {
        let now = Date()
        return DocumentRunManifest(
            runID: UUID(),
            createdAt: now,
            updatedAt: now,
            sourceKind: source.sourceKind.rawValue,
            sourceName: source.displayName,
            sourcePath: source.primaryURL.path,
            totalSourcePages: source.totalSourcePages,
            selectedPageNumbers: source.pages.map(\.pageNumber),
            pageRangeExpression: pageRangeExpression,
            pdfScale: config.pdfScale,
            preprocessingMode: config.preprocessingMode.rawValue,
            stampSuppressionStrength: config.preprocessingMode.usesInkSuppression ? config.stampSuppressionStrength : nil,
            customPrompt: config.customPrompt,
            modelVariant: diagnostics.variantName,
            contextSize: diagnostics.contextSize,
            continuityEnabled: config.enableContinuity,
            autoTileEnabled: config.enableAutoTiling,
            pages: source.pages.map { PageRunRecord(pageNumber: $0.pageNumber, displayLabel: $0.displayLabel) }
        )
    }
}
