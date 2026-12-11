import Foundation
import FoundationModels

private struct CLIConfig {
    var inputPaths: [String] = []
    var pageRangeExpression: String?
    var singlePageReference: String?
    var customPrompt: String?
    var outputDirectoryPath = "outputs"
    var shouldSave = true
    var preprocessingMode: ImagePreprocessingMode = .none
    var stampSuppressionStrength: Double = 0.90
    var pdfScale: Double = PDFPageRasterizer.defaultScale
    var pdfPassword: String?
    var resumeBundlePath: String?
    var assembleBundlePath: String?
    var retryFailed = false
    var enableContinuity = false
    var enableAutoTiling = true
    var forcedTileCount: Int?
    var guardRepetitionLoops = true
    var keepHeaders = false
    var noStitch = false
}

private func printUsage() {
    print("""
    Usage:
      OCRToolCLI [input_path...] [options]
      OCRToolCLI --resume <bundle_dir> [--retry-failed]
      OCRToolCLI --assemble <bundle_dir> [--keep-headers] [--no-stitch]

    Inputs:
      input_path...             Image(s), folder of images, multi-page TIFF, or PDF (default: documents/testImage1.png)

    Options:
      --pages <expr>            Page range for multipage inputs (e.g. "1-3,5-8,47-50,93-95" or "all")
      --scale <factor>          PDF rasterization scale factor (default: 2.0)
      --continuity              Carry over structural context (active section, split clause, table header) to next page
      --no-auto-tile            Disable automatic horizontal slicing when a page exceeds 8K context
      --tiles <count>           Force slicing each page into <count> horizontal bands (>= 2)
      --no-loop-guard           Disable repetition-loop detection/retry guard
      --password <pw>           Password for locked PDF documents
      --resume <bundle_dir>     Resume an existing multipage run bundle from its manifest.json
      --assemble <bundle_dir>   Rebuild document.md for an existing bundle without re-running OCR
      --retry-failed            When resuming, retry pages previously marked failed
      --keep-headers            Keep repeated running headers/footers in combined document.md
      --no-stitch               Disable cross-page paragraph/table stitching in document.md
      --page, -p <ref>          Page/reference label for single-image runs (_p<ref>)
      --prompt <text>           Additional instruction appended to the default extraction trigger
      --preprocess <mode>       none | clarity | ink | clarity-ink (default: none)
      --ink-strength <0.0-1.0>  Ink suppression strength when using ink mode (default: 0.90)
      --out-dir, -o <dir>       Output directory (default: outputs)
      --no-save                 Print diagnostics and extraction without writing files
      --help, -h                Show this help and exit
    """)
}

private func parseArguments(_ args: [String]) -> CLIConfig {
    var config = CLIConfig()
    var index = 1

    func requireValue(for flag: String) -> String {
        index += 1
        guard index < args.count else {
            fputs("Error: Missing value for \(flag)\n", stderr)
            exit(1)
        }
        return args[index]
    }

    while index < args.count {
        let arg = args[index]
        switch arg {
        case "--pages":
            config.pageRangeExpression = requireValue(for: arg)
        case "--scale":
            let raw = requireValue(for: arg)
            guard let scale = Double(raw), scale > 0 else {
                fputs("Error: --scale must be a positive number.\n", stderr)
                exit(1)
            }
            config.pdfScale = scale
        case "--continuity":
            config.enableContinuity = true
        case "--no-auto-tile":
            config.enableAutoTiling = false
        case "--tiles":
            let raw = requireValue(for: arg)
            guard let count = Int(raw), count >= 2 else {
                fputs("Error: --tiles must be an integer >= 2.\n", stderr)
                exit(1)
            }
            config.forcedTileCount = count
        case "--no-loop-guard":
            config.guardRepetitionLoops = false
        case "--password":
            config.pdfPassword = requireValue(for: arg)
        case "--resume":
            config.resumeBundlePath = requireValue(for: arg)
        case "--assemble":
            config.assembleBundlePath = requireValue(for: arg)
        case "--retry-failed":
            config.retryFailed = true
        case "--keep-headers":
            config.keepHeaders = true
        case "--no-stitch":
            config.noStitch = true
        case "--page", "-p":
            config.singlePageReference = requireValue(for: arg)
        case "--prompt":
            config.customPrompt = requireValue(for: arg)
        case "--preprocess":
            let raw = requireValue(for: arg)
            guard let mode = ImagePreprocessingMode.parseCLI(raw) else {
                fputs("Error: Invalid --preprocess mode. Expected: none, clarity, ink, clarity-ink\n", stderr)
                exit(1)
            }
            config.preprocessingMode = mode
        case "--ink-strength":
            let raw = requireValue(for: arg)
            guard let val = Double(raw), (0.0...1.0).contains(val) else {
                fputs("Error: --ink-strength must be a number between 0.0 and 1.0\n", stderr)
                exit(1)
            }
            config.stampSuppressionStrength = val
        case "--out-dir", "-o":
            config.outputDirectoryPath = requireValue(for: arg)
        case "--no-save":
            config.shouldSave = false
        case "--help", "-h":
            printUsage()
            exit(0)
        default:
            if arg.hasPrefix("-") {
                fputs("Error: Unknown argument '\(arg)'\n", stderr)
                exit(1)
            }
            config.inputPaths.append(arg)
        }
        index += 1
    }

    return config
}

private func resolveURL(_ path: String) -> URL {
    if path.hasPrefix("/") {
        return URL(fileURLWithPath: path)
    }
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return cwd.appendingPathComponent(path)
}

private func printDiagnosticsHeader(_ diagnostics: ModelDiagnostics) async {
    print("=== AFM & OCRTool Diagnostics (OCRToolCLI) ===")
    print("Model:        \(diagnostics.variantName) (core3=\(diagnostics.isCore3), coreAdvanced3=\(diagnostics.isCoreAdvanced3))")
    print("Context size: \(diagnostics.contextSize) tokens")
    print("Capabilities: vision=\(diagnostics.supportsVision), toolCalling=\(diagnostics.supportsToolCalling), guided=\(diagnostics.supportsGuidedGeneration), reasoning=\(diagnostics.supportsReasoning)")
    print("Availability: \(diagnostics.availabilityDescription)")

    if let sysTokens = await ModelDiagnostics.systemPromptTokenCount() {
        print("System prompt tokens: \(sysTokens)")
    }
}

private func runSingleImageFlow(url: URL, config: CLIConfig, diagnostics: ModelDiagnostics) async {
    let dimensions = ImageMetadata.pixelDimensionsDescription(at: url)
    print("Input:        \(url.lastPathComponent) (\(dimensions ?? "unknown"))")
    print("Page / Ref:   \(config.singlePageReference ?? "(none)")")
    print("Preprocess:   \(config.preprocessingMode.displayName)")

    let userPrompt = OCRPromptDefaults.buildUserPrompt(optionalCustomPrompt: config.customPrompt ?? "")
    print("User prompt:  \(userPrompt)")
    print("Running LanguageModelSession with OCRTool (getText)...\n")

    let outputFolderURL = config.shouldSave ? resolveURL(config.outputDirectoryPath) : nil
    let request = SinglePageOCRRequest(
        imageURL: url,
        imageDimensions: dimensions,
        pageReference: config.singlePageReference,
        customPrompt: config.customPrompt,
        preprocessingMode: config.preprocessingMode,
        stampSuppressionStrength: config.stampSuppressionStrength,
        outputFolderURL: outputFolderURL
    )

    do {
        let result = try await SinglePageOCRExtractionRunner.run(request)
        let ext = result.extraction

        print("=== Usage & Timing ===")
        print("Elapsed:       \(String(format: "%.2f", ext.elapsedSeconds))s (\(result.elapsedDescription))")
        print("Input tokens:  \(ext.usage.inputTokens) (cached: \(ext.usage.cachedInputTokens))")
        print("Output tokens: \(ext.usage.outputTokens) (reasoning: \(ext.usage.reasoningTokens))")
        print("Total tokens:  \(ext.usage.totalTokens) / \(ext.contextSize)\n")

        print("=== Transcript Tool Activity ===")
        for (idx, call) in ext.toolCalls.enumerated() {
            print("[ToolCall #\(idx + 1)] name=\(call.toolName), args=\(call.argumentsJSON)")
        }
        for rawOutput in ext.rawToolOutputs {
            print("[ToolOutput] chars=\(rawOutput.count)")
        }

        if let mdURL = result.savedMarkdownURL, let jsonURL = result.savedJSONURL {
            print("\n=== Saved Extraction ===")
            print("Markdown: \(mdURL.path)")
            print("JSON:     \(jsonURL.path)")
        } else if let saveErr = result.saveErrorDescription {
            fputs("Warning: Could not save output files: \(saveErr)\n", stderr)
        }

        print("\n=== Final LLM Response (Structured Markdown) ===")
        print(ext.finalResponse)
    } catch let error as LanguageModelSession.ToolCallError {
        fputs("ToolCallError in tool '\(error.tool.name)': \(error.localizedDescription)\n", stderr)
        exit(4)
    } catch let error as LanguageModelError {
        fputs("LanguageModelError: \(error)\n", stderr)
        exit(5)
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(6)
    }
}

private func progressHandler() -> @Sendable (MultipageProgressEvent) async -> Void {
    { event in
        switch event {
        case .started(let manifest, let bundleURL):
            print("Source:       \(manifest.sourceName) (\(manifest.sourceKind))")
            print("Selected:     \(manifest.selectedPageNumbers.count) / \(manifest.totalSourcePages) pages")
            print("PDF scale:    \(String(format: "%.2f", manifest.pdfScale))×")
            print("Preprocess:   \(manifest.preprocessingMode)")
            print("Continuity:   \(manifest.continuityEnabled == true ? "on" : "off") | Auto-tile: \(manifest.autoTileEnabled != false ? "on" : "off")")
            if let bundleURL {
                print("Bundle dir:   \(bundleURL.path)")
            }
            print("")

        case .pageStarted(let pageNumber, let queueIndex, let totalInQueue):
            print("[\(queueIndex + 1)/\(totalInQueue)] Extracting page \(pageNumber)...")

        case .pageRetrying(let pageNumber, let reason):
            print("  [Retry] Page \(pageNumber): \(reason)")

        case .pageCompleted(let record, let extraction, let queueIndex, let totalInQueue):
            let elapsed = String(format: "%.2f", extraction.elapsedSeconds)
            let tokens = extraction.usage.totalTokens
            let tools = extraction.toolCalls.count
            let fileNote = record.markdownFilename ?? "(unsaved)"
            let warningNote = record.completenessWarning.map { " | WARNING: \($0)" } ?? ""
            print("  [Done \(queueIndex + 1)/\(totalInQueue)] Page \(record.pageNumber): \(elapsed)s | \(tokens)/\(extraction.contextSize) tokens | tools=\(tools) | \(fileNote)\(warningNote)")

        case .pageFailed(let record, let queueIndex, let totalInQueue):
            fputs("  [Failed \(queueIndex + 1)/\(totalInQueue)] Page \(record.pageNumber): \(record.errorMessage ?? "unknown error")\n", stderr)

        case .finished(let manifest, let bundleURL, let combinedMarkdownURL):
            print("\n=== Multipage Run Summary ===")
            print("Completed:    \(manifest.completedCount) / \(manifest.pages.count) pages (failed: \(manifest.failedCount), pending: \(manifest.pendingCount))")
            print("Total time:   \(String(format: "%.2f", manifest.totalElapsedSeconds))s")
            print("Total tokens: \(manifest.totalTokensUsed)")
            if let bundleURL {
                print("Manifest:     \(bundleURL.appendingPathComponent(DocumentRunStore.manifestFilename).path)")
            }
            if let combinedMarkdownURL {
                print("Combined MD:  \(combinedMarkdownURL.path)")
            }
        }
    }
}

private func runCLI() async {
    let config = parseArguments(CommandLine.arguments)
    let assemblyOptions = DocumentAssemblyOptions(
        stripOuterCodeFences: true,
        deduplicateRunningHeadersFooters: !config.keepHeaders,
        stitchSplitParagraphs: !config.noStitch,
        mergeSplitTables: !config.noStitch,
        includePageAnchors: true
    )

    if let assemblePath = config.assembleBundlePath {
        let bundleURL = resolveURL(assemblePath)
        do {
            let manifest = try DocumentRunStore.loadManifest(from: bundleURL)
            let combinedURL = try DocumentRunStore.rebuildCombinedMarkdown(
                manifest: manifest,
                in: bundleURL,
                options: assemblyOptions
            )
            print("Rebuilt combined Markdown: \(combinedURL.path) (\(manifest.completedCount) pages)")
        } catch {
            fputs("Error assembling bundle: \(error.localizedDescription)\n", stderr)
            exit(6)
        }
        return
    }

    let diagnostics = ModelDiagnostics.current()

    await printDiagnosticsHeader(diagnostics)

    guard diagnostics.isAvailable else {
        exit(2)
    }
    guard diagnostics.supportsVision else {
        fputs("Error: Active model variant (\(diagnostics.variantName)) does not advertise .vision capability.\n", stderr)
        exit(3)
    }

    if let resumePath = config.resumeBundlePath {
        let bundleURL = resolveURL(resumePath)
        do {
            print("Resuming bundle: \(bundleURL.path) (retryFailed=\(config.retryFailed))\n")
            let result = try await MultipageOCRRunner.resume(
                bundleURL: bundleURL,
                retryFailed: config.retryFailed,
                assemblyOptions: assemblyOptions,
                onProgress: progressHandler()
            )
            if result.manifest.failedCount > 0 {
                exit(7)
            }
        } catch {
            fputs("Error resuming run: \(error.localizedDescription)\n", stderr)
            exit(6)
        }
        return
    }

    let rawInputs = config.inputPaths.isEmpty ? ["documents/testImage1.png"] : config.inputPaths
    let inputURLs = rawInputs.map(resolveURL)

    do {
        let source = try DocumentPageSource.load(
            urls: inputURLs,
            pageRangeExpression: config.pageRangeExpression,
            pdfPassword: config.pdfPassword
        )

        if source.sourceKind == .singleImage, config.pageRangeExpression == nil, case .imageFile(let singleURL) = source.pages.first?.kind {
            await runSingleImageFlow(url: singleURL, config: config, diagnostics: diagnostics)
            return
        }

        let mpConfig = MultipageOCRConfig(
            pdfScale: config.pdfScale,
            pdfPassword: config.pdfPassword,
            preprocessingMode: config.preprocessingMode,
            stampSuppressionStrength: config.stampSuppressionStrength,
            customPrompt: config.customPrompt,
            enableContinuity: config.enableContinuity,
            enableAutoTiling: config.enableAutoTiling,
            forcedTileCount: config.forcedTileCount,
            guardRepetitionLoops: config.guardRepetitionLoops,
            assemblyOptions: assemblyOptions
        )
        let outRoot = config.shouldSave ? resolveURL(config.outputDirectoryPath) : nil
        let result = try await MultipageOCRRunner.runNew(
            source: source,
            pageRangeExpression: config.pageRangeExpression,
            config: mpConfig,
            outputRootFolder: outRoot,
            onProgress: progressHandler()
        )
        if !config.shouldSave {
            for ext in result.extractions {
                print("\n--- Page \(ext.pageNumber ?? 0) ---")
                print(ext.finalResponse)
            }
        }
        if result.manifest.failedCount > 0 {
            exit(7)
        }
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(6)
    }
}

await runCLI()
