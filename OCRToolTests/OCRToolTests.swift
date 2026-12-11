import AppKit
import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
import Vision
@testable import OCRTool

struct OCRToolTests {
    @Test func printSupportedOCRLanguages() {
        let req = RecognizeTextRequest()
        for lang in req.supportedRecognitionLanguages {
            let name = Locale.current.localizedString(forIdentifier: lang.minimalIdentifier) ?? ""
            print("\(lang.minimalIdentifier) - \(name)")
        }
    }
    @Test func parseCLIPreprocessingModes() {
        #expect(ImagePreprocessingMode.parseCLI("none") == .none)
        #expect(ImagePreprocessingMode.parseCLI("clarity") == .clarity)
        #expect(ImagePreprocessingMode.parseCLI("ink") == .inkSuppression)
        #expect(ImagePreprocessingMode.parseCLI("clarity-ink") == .clarityAndInkSuppression)
        #expect(ImagePreprocessingMode.parseCLI("invalid") == nil)
    }

    @Test func baseFilenameIncludesPageAndPreprocessingTags() {
        let fixedDate = Date(timeIntervalSince1970: 1_765_280_000)
        let url = URL(fileURLWithPath: "/tmp/testImage1.png")
        let name = OCRExtractionStore.baseFilename(
            imageURL: url,
            pageReference: "7",
            preprocessingTag: ImagePreprocessingMode.clarity.filenameTag,
            date: fixedDate
        )
        #expect(name.hasSuffix("_testImage1_p7_pp-clarity"))
    }

    @Test func pageRangeParserHandlesRangesDeduplicationAndErrors() throws {
        #expect(try PageRangeParser.parse(nil, totalPages: 5) == [1, 2, 3, 4, 5])
        #expect(try PageRangeParser.parse("  all ", totalPages: 4) == [1, 2, 3, 4])
        #expect(try PageRangeParser.parse("1-3, 5, 5-7, 10", totalPages: 10) == [1, 2, 3, 5, 6, 7, 10])

        #expect(throws: DocumentPageSourceError.self) {
            try PageRangeParser.parse("10-5", totalPages: 12)
        }
        #expect(throws: DocumentPageSourceError.self) {
            try PageRangeParser.parse("1,,2", totalPages: 12)
        }
        #expect(throws: DocumentPageSourceError.self) {
            try PageRangeParser.parse("0", totalPages: 12)
        }
        #expect(throws: DocumentPageSourceError.self) {
            try PageRangeParser.parse("13", totalPages: 12)
        }
    }

    @Test func naturalSortingOrdersNumericPagesCorrectly() {
        let urls = [
            URL(fileURLWithPath: "/tmp/page10.png"),
            URL(fileURLWithPath: "/tmp/page2.png"),
            URL(fileURLWithPath: "/tmp/page1.png"),
        ]
        let sorted = DocumentPageSource.sortURLsNaturally(urls).map(\.lastPathComponent)
        #expect(sorted == ["page1.png", "page2.png", "page10.png"])
    }

    @Test func rasterizerGeometryHandlesRotationAndMaxLongEdgeClamping() {
        let a4 = CGRect(x: 0, y: 0, width: 595, height: 842)
        let portrait = PDFPageRasterizer.computePixelSize(cropBox: a4, rotation: 0, scale: 2.0)
        #expect(portrait?.pixelWidth == 1190)
        #expect(portrait?.pixelHeight == 1684)

        let rotated = PDFPageRasterizer.computePixelSize(cropBox: a4, rotation: 90, scale: 2.0)
        #expect(rotated?.pixelWidth == 1684)
        #expect(rotated?.pixelHeight == 1190)

        let huge = CGRect(x: 0, y: 0, width: 1600, height: 1200)
        let clamped = PDFPageRasterizer.computePixelSize(cropBox: huge, rotation: 0, scale: 2.0, maxLongEdge: 2400)
        #expect(clamped?.pixelWidth == 2400)
        #expect(clamped?.pixelHeight == 1800)
    }

    @Test func loadFolderAndMultiFrameTIFFAndMaterialize() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocr_phase1_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let img1 = try makeSolidCGImage(width: 40, height: 60, red: 0.2, green: 0.2, blue: 0.2)
        let img2 = try makeSolidCGImage(width: 50, height: 70, red: 0.8, green: 0.1, blue: 0.1)

        // Multi-image folder sorted naturally
        let batchDir = tempDir.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: batchDir, withIntermediateDirectories: true)
        try writeImage(img1, to: batchDir.appendingPathComponent("page10.png"), type: .png)
        try writeImage(img2, to: batchDir.appendingPathComponent("page2.png"), type: .png)

        let folderSource = try DocumentPageSource.load(urls: [batchDir])
        #expect(folderSource.sourceKind == .imageBatch)
        #expect(folderSource.pages.map(\.displayLabel) == ["page2.png", "page10.png"])

        // Multi-frame TIFF
        let tiffURL = tempDir.appendingPathComponent("multiframe.tiff")
        guard let tiffDest = CGImageDestinationCreateWithURL(tiffURL as CFURL, UTType.tiff.identifier as CFString, 2, nil) else {
            Issue.record("Failed to create TIFF destination")
            return
        }
        CGImageDestinationAddImage(tiffDest, img1, nil)
        CGImageDestinationAddImage(tiffDest, img2, nil)
        #expect(CGImageDestinationFinalize(tiffDest))

        let tiffSource = try DocumentPageSource.load(urls: [tiffURL], pageRangeExpression: "2")
        #expect(tiffSource.sourceKind == .multiFrameImage)
        #expect(tiffSource.totalSourcePages == 2)
        #expect(tiffSource.pages.count == 1)

        let materialized = try PDFPageRasterizer.materializePage(tiffSource.pages[0])
        defer { materialized.cleanupIfTemporary() }
        #expect(materialized.isTemporaryFile)
        #expect(materialized.dimensionsDescription == "50 × 70 px")
        #expect(FileManager.default.fileExists(atPath: materialized.imageURL.path))
    }

    @Test func pdfRasterizerRendersTextAndAnnotationsOnWhiteBackground() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocr_pdf_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = tempDir.appendingPathComponent("sample.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let pdfCtx = CGContext(pdfURL as CFURL, mediaBox: &mediaBox, nil) else {
            Issue.record("Failed to create PDF context")
            return
        }
        pdfCtx.beginPDFPage(nil)
        pdfCtx.setFillColor(CGColor(gray: 0.0, alpha: 1.0))
        pdfCtx.fill(CGRect(x: 60, y: 700, width: 120, height: 24))
        pdfCtx.endPDFPage()
        pdfCtx.closePDF()

        // Attach a red StrikeOut annotation via PDFKit and save
        guard let doc = PDFDocument(url: pdfURL), let page = doc.page(at: 0) else {
            Issue.record("Failed to reload synthetic PDF")
            return
        }
        let strike = PDFAnnotation(bounds: CGRect(x: 60, y: 650, width: 120, height: 14), forType: .strikeOut, withProperties: nil)
        strike.color = .systemRed
        strike.quadrilateralPoints = [
            NSValue(point: NSPoint(x: 0, y: 14)),
            NSValue(point: NSPoint(x: 120, y: 14)),
            NSValue(point: NSPoint(x: 0, y: 0)),
            NSValue(point: NSPoint(x: 120, y: 0)),
        ]
        page.addAnnotation(strike)
        #expect(doc.write(to: pdfURL))

        let source = try DocumentPageSource.load(urls: [pdfURL])
        #expect(source.sourceKind == .pdf)
        #expect(source.totalSourcePages == 1)

        let materialized = try PDFPageRasterizer.materializePage(source.pages[0], scale: 2.0)
        defer { materialized.cleanupIfTemporary() }
        #expect(materialized.isTemporaryFile)
        #expect(materialized.dimensionsDescription == "1190 × 1684 px")

        let renderedDataProvider = CGDataProvider(url: materialized.imageURL as CFURL)!
        let renderedCG = CGImage(pngDataProviderSource: renderedDataProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let (whiteCount, darkCount, redCount) = samplePixelCounts(in: renderedCG)
        #expect(whiteCount > 1_000_000)
        #expect(darkCount > 10_000)
        #expect(redCount > 100)
    }

    private func makeSolidCGImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [red, green, blue, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func writeImage(_ image: CGImage, to url: URL, type: UTType) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw PDFPageRasterizerError.temporaryWriteFailed(url)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw PDFPageRasterizerError.temporaryWriteFailed(url)
        }
    }

    private func samplePixelCounts(in cgImage: CGImage) -> (white: Int, dark: Int, red: Int) {
        let width = cgImage.width
        let height = cgImage.height
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var white = 0
        var dark = 0
        var red = 0
        for idx in stride(from: 0, to: buffer.count, by: 4) {
            let r = buffer[idx], g = buffer[idx + 1], b = buffer[idx + 2]
            if r > 240 && g > 240 && b > 240 { white += 1 }
            else if r < 40 && g < 40 && b < 40 { dark += 1 }
            else if r > 170 && g < 110 && b < 110 { red += 1 }
        }
        return (white, dark, red)
    }

    @Test func documentRunStoreCheckpointsAndRebuildsCombinedMarkdown() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocr_phase2_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = tempDir.appendingPathComponent("Contract.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        let pdfCtx = CGContext(pdfURL as CFURL, mediaBox: &mediaBox, nil)!
        for _ in 1...3 {
            pdfCtx.beginPDFPage(nil)
            pdfCtx.endPDFPage()
        }
        pdfCtx.closePDF()

        let source = try DocumentPageSource.load(urls: [pdfURL], pageRangeExpression: "1-3")
        let fakeDiagnostics = ModelDiagnostics(
            variantName: "AFM 3 Core",
            isCore3: true,
            isCoreAdvanced3: false,
            contextSize: 8192,
            supportsVision: true,
            supportsToolCalling: true,
            supportsGuidedGeneration: true,
            supportsReasoning: false,
            availabilityDescription: "Available",
            isAvailable: true
        )

        var (bundleURL, manifest) = try DocumentRunStore.createBundle(
            for: source,
            pageRangeExpression: "1-3",
            pdfScale: 2.0,
            preprocessingMode: .none,
            stampSuppressionStrength: 0.90,
            customPrompt: nil,
            diagnostics: fakeDiagnostics,
            in: tempDir
        )

        let ext1 = SavedOCRExtraction(
            id: UUID(),
            createdAt: Date(),
            pageReference: "1",
            imageName: "Contract.pdf",
            imagePath: pdfURL.path,
            imageDimensions: "1190 × 1684 px",
            preprocessingMode: "none",
            processedImageDimensions: "1190 × 1684 px",
            stampSuppressionStrength: nil,
            modelVariant: "AFM 3 Core",
            contextSize: 8192,
            systemPrompt: OCRPromptDefaults.systemPrompt,
            customPrompt: nil,
            elapsedSeconds: 12.5,
            usage: SavedUsage(inputTokens: 1000, cachedInputTokens: 0, outputTokens: 300, reasoningTokens: 0, totalTokens: 1300),
            toolCalls: [SavedToolCall(id: "c1", toolName: "getText", argumentsJSON: "{}")],
            rawToolOutputs: ["Clause 1"],
            finalResponse: "# Clause 1\n\nBody text.",
            documentRunID: manifest.runID,
            pageNumber: 1,
            totalPages: 3
        )
        let saved1 = try DocumentRunStore.savePageExtraction(ext1, pageNumber: 1, totalSourcePages: 3, to: bundleURL)
        manifest.updateRecord(for: 1) { rec in
            rec.status = .completed
            rec.markdownFilename = saved1.markdownRelativePath
            rec.jsonFilename = saved1.jsonRelativePath
            rec.elapsedSeconds = 12.5
            rec.totalTokens = 1300
        }
        manifest.updateRecord(for: 2) { rec in
            rec.status = .failed
            rec.errorMessage = "Transient error"
        }

        try DocumentRunStore.saveManifest(manifest, to: bundleURL)
        let combinedURL = try DocumentRunStore.rebuildCombinedMarkdown(manifest: manifest, in: bundleURL)

        let reloaded = try DocumentRunStore.loadManifest(from: bundleURL)
        #expect(reloaded.completedCount == 1)
        #expect(reloaded.failedCount == 1)
        #expect(reloaded.pendingCount == 1)
        #expect(reloaded.totalTokensUsed == 1300)
        #expect(reloaded.pageNumbersToRun(retryFailed: false) == [3])
        #expect(reloaded.pageNumbersToRun(retryFailed: true) == [2, 3])

        let combinedText = try String(contentsOf: combinedURL, encoding: .utf8)
        #expect(combinedText.contains("<!-- pdf_page: 1 -->"))
        #expect(combinedText.contains("# Clause 1"))
    }

    @Test func legacySavedOCRExtractionJSONDecodesWithoutMultipageFields() throws {
        let legacyJSON = """
        {
          "contextSize" : 8192,
          "createdAt" : "2026-12-09T13:51:31Z",
          "elapsedSeconds" : 10.0,
          "finalResponse" : "Hello",
          "id" : "558D59B4-A274-464B-A566-2CFD63DE78C7",
          "imageName" : "testImage1.png",
          "imagePath" : "/tmp/testImage1.png",
          "modelVariant" : "AFM 3 Core",
          "rawToolOutputs" : [],
          "systemPrompt" : "sys",
          "toolCalls" : [],
          "usage" : {
            "cachedInputTokens" : 0,
            "inputTokens" : 100,
            "outputTokens" : 50,
            "reasoningTokens" : 0,
            "totalTokens" : 150
          }
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SavedOCRExtraction.self, from: legacyJSON)
        #expect(decoded.pageNumber == nil)
        #expect(decoded.documentRunID == nil)
        #expect(decoded.finalResponse == "Hello")
    }

    @Test func pageContinuityExtractorCapturesHeadingTrailingClauseAndOpenTable() {
        let clauseMarkdown = """
        # General Conditions of Subcontract

        ## 1.1 Definitions and interpretation

        Contractor Supplied Items means the items to be provided by the Contractor to the Subcontractor for

        [ARMADA]
        Page | 7
        """
        let clauseContext = PageContinuityExtractor.extract(from: clauseMarkdown, pageNumber: 7)
        #expect(clauseContext.activeHeading == "1.1 Definitions and interpretation")
        #expect(clauseContext.trailingExcerpt?.hasSuffix("to the Subcontractor for") == true)
        #expect(clauseContext.openTableHeader == nil)
        #expect(clauseContext.formatPromptContext()?.contains("Previous active section: 1.1 Definitions and interpretation") == true)

        let tableMarkdown = """
        ## Schedule of Rates

        | Item | Description | Rate |
        | --- | --- | --- |
        | 1 | Footings | $120 |
        | 2 | Slab on ground | $95 |

        Major Works Subcontract (QLD)
        Page | 70
        """
        // Wait: "Major Works Subcontract (QLD)" is not a footer regex match, so test clean table ending:
        let pureTableMarkdown = """
        ## Schedule of Rates

        | Item | Description | Rate |
        | --- | --- | --- |
        | 1 | Footings | $120 |
        | 2 | Slab on ground | $95 |

        P a g e | 70
        """
        let tableContext = PageContinuityExtractor.extract(from: pureTableMarkdown, pageNumber: 70)
        #expect(tableContext.activeHeading == "Schedule of Rates")
        #expect(tableContext.openTableHeader == "| Item | Description | Rate |")
        #expect(tableContext.trailingExcerpt == nil)
        _ = tableMarkdown
    }

    @Test func pageTilerSlicesTopToBottomAndMergesOverlappingTables() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocr_tiler_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build a 100x200 image: top half blue, bottom half red.
        let width = 100
        let height = 200
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // CGContext y=0 is bottom, so fill bottom (0..100) red and top (100..200) blue.
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.9, 0.1, 0.1, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 100))
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.1, 0.2, 0.9, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 100, width: width, height: 100))

        let fullURL = tempDir.appendingPathComponent("twotone.png")
        try writeImage(ctx.makeImage()!, to: fullURL, type: .png)

        let slices = try PageTiler.sliceImageToTemporaryPNGs(at: fullURL, tileCount: 2, overlapRatio: 0.05, pageNumber: 1)
        defer { slices.forEach { $0.cleanup() } }
        #expect(slices.count == 2)

        // Verify tile 1 has top-blue pixels and tile 2 has bottom-red pixels.
        let p1 = CGDataProvider(url: slices[0].imageURL as CFURL)!
        let img1 = CGImage(pngDataProviderSource: p1, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let (_, _, red1) = samplePixelCounts(in: img1)

        let p2 = CGDataProvider(url: slices[1].imageURL as CFURL)!
        let img2 = CGImage(pngDataProviderSource: p2, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let (_, _, red2) = samplePixelCounts(in: img2)

        #expect(red2 > red1)

        // Verify table + overlap merging
        let tile1MD = """
        | ID | Task | Duration |
        | --- | --- | --- |
        | 1 | Site Mobilisation | 5 days |
        | 2 | Bulk Excavation Works | 10 days |
        """
        let tile2MD = """
        | ID | Task | Duration |
        | --- | --- | --- |
        | 2 | Bulk Excavation Works | 10 days |
        | 3 | Pour Slab Level 1 | 4 days |
        """
        let merged = PageTiler.mergeTileMarkdowns([tile1MD, tile2MD])
        let expected = """
        | ID | Task | Duration |
        | --- | --- | --- |
        | 1 | Site Mobilisation | 5 days |
        | 2 | Bulk Excavation Works | 10 days |
        | 3 | Pour Slab Level 1 | 4 days |
        """
        #expect(merged == expected)
    }

    @Test func repetitionLoopDetectorCatchesRunawayTablesAndRepeatedBlocksOnly() {
        var runawayTable = "| Party | Address |\n| --- | --- |\n| Acme Pty Ltd | 10 Main St |\n"
        for i in 2...25 {
            runawayTable += "| | \(i) | |\n"
        }
        let tableDetection = RepetitionLoopDetector.detect(in: runawayTable)
        #expect(tableDetection?.kind == .runawayEmptyTableRows)
        let trimmedTable = RepetitionLoopDetector.trimDetectedLoop(in: runawayTable)
        #expect(!trimmedTable.contains("| | 10 | |"))
        #expect(trimmedTable.contains("| Acme Pty Ltd | 10 Main St |"))

        let blockLoop = """
        The Subcontractor must keep all roads and footpaths clean at all times.
        All materials handling equipment shall be operated with spotters onsite.
        The Subcontractor must supply temporary power leads and residual current devices.
        The Subcontractor must attend prestart safety briefings prior to commencing works.
        ## The Subcontractor must keep all roads and footpaths clean at all times.
        ## All materials handling equipment shall be operated with spotters onsite.
        ## The Subcontractor must supply temporary power leads and residual current devices.
        ## The Subcontractor must attend prestart safety briefings prior to commencing works.
        """
        let blockDetection = RepetitionLoopDetector.detect(in: blockLoop)
        #expect(blockDetection?.kind == .repeatedBlock)

        let cleanProse = """
        # Clause 12 Programming
        The Subcontractor must submit a Subcontract Program within 10 Business Days.
        | Item | Description | Rate |
        | --- | --- | --- |
        | 1 | Mobilisation | $5,000 |
        | 2 | Concrete Place | $85/m2 |
        | 3 | Finishing | $25/m2 |
        """
        #expect(RepetitionLoopDetector.detect(in: cleanProse) == nil)
    }

    @Test func documentAssemblerStripsFencesHeadersAndStitchesSplitClause() {
        let pages = [
            AssembledInputPage(
                pageNumber: 7,
                markdown: """
                Major Works Subcontract (QLD)
                Contractor Supplied Items means items provided for

                Page | 7
                """
            ),
            AssembledInputPage(
                pageNumber: 8,
                markdown: """
                Major Works Subcontract (QLD)
                the performance of the Works under this Subcontract.

                Page | 8
                """
            ),
            AssembledInputPage(
                pageNumber: 9,
                markdown: """
                ```markdown
                Major Works Subcontract (QLD)
                All obligations apply to the sub-
                ```
                Page | 9
                """
            ),
            AssembledInputPage(
                pageNumber: 10,
                markdown: """
                Major Works Subcontract (QLD)
                contractor for the full term.

                Page | 10
                """
            )
        ]

        let assembled = DocumentAssembler.assemble(pages: pages)
        #expect(!assembled.contains("```"))
        #expect(!assembled.contains("Major Works Subcontract (QLD)"))
        #expect(assembled.contains("<!-- pdf_page: 7 | printed_page: \"Page | 7\" -->"))
        #expect(assembled.contains("items provided for <!-- pdf_page: 8 | printed_page: \"Page | 8\" --> the performance of the Works"))
        #expect(assembled.contains("subcontractor <!-- pdf_page: 10 | printed_page: \"Page | 10\" --> for the full term."))
    }

    @Test func documentAssemblerMergesAdjacentSplitTablesAndRespectsGaps() {
        let pages = [
            AssembledInputPage(
                pageNumber: 10,
                markdown: """
                | Item | Description | Rate |
                | --- | --- | --- |
                | 1 | Footings | $120 |
                """
            ),
            AssembledInputPage(
                pageNumber: 11,
                markdown: """
                | Item | Description | Rate |
                | --- | --- | --- |
                | 2 | Slab on ground | $95 |

                End of schedule
                """
            ),
            AssembledInputPage(
                pageNumber: 49,
                markdown: """
                continuation should not merge across skipped pages.
                """
            )
        ]

        let assembled = DocumentAssembler.assemble(pages: pages)
        // Table header should appear only once for pages 10-11, and rows should stay contiguous.
        #expect(assembled.components(separatedBy: "| Item | Description | Rate |").count == 2)
        #expect(assembled.contains("| 1 | Footings | $120 |\n| 2 | Slab on ground | $95 |"))
        // Page 11 ended mid-sentence ("End of schedule"), but Page 49 is non-adjacent so it must NOT stitch inline.
        #expect(assembled.contains("End of schedule\n\n---\n\n<!-- pdf_page: 49 -->"))
    }

    @Test func extractionCompletenessGuardDetectsTruncationsAndIllegibleDrops() {
        let denseRaw = (1...500).map { "clause\($0)" }.joined(separator: " ")

        // Normal retention (~94%): passes without warning.
        let cleanOutput = (1...470).map { "clause\($0)" }.joined(separator: " ")
        let cleanResult = ExtractionCompletenessGuard.check(rawToolOutputs: [denseRaw], finalResponse: cleanOutput)
        #expect(cleanResult.isComplete)
        #expect(cleanResult.reason == nil)

        // Page 56/58/88 style half-page truncation (~44%): caught.
        let truncatedOutput = (1...220).map { "clause\($0)" }.joined(separator: " ")
        let truncatedResult = ExtractionCompletenessGuard.check(rawToolOutputs: [denseRaw], finalResponse: truncatedOutput)
        #expect(!truncatedResult.isComplete)
        #expect(truncatedResult.reason?.contains("Low word retention") == true)

        // Page 27 style [illegible] omission (88% retention, 60 words dropped with [illegible] inserted): caught.
        let illegibleOutput = "## 26.6\n[illegible]\n\n" + (61...500).map { "clause\($0)" }.joined(separator: " ")
        let illegibleResult = ExtractionCompletenessGuard.check(rawToolOutputs: [denseRaw], finalResponse: illegibleOutput)
        #expect(!illegibleResult.isComplete)
        #expect(illegibleResult.reason?.contains("[illegible]") == true)

        // Sparse cover/divider page (< 40 words): does not false-trigger.
        let sparseRaw = "Major Works Subcontract QLD Appendix 5 Safety Policy Page 55"
        let sparseOut = "Major Works Subcontract QLD Appendix 5 Safety Policy"
        let sparseResult = ExtractionCompletenessGuard.check(rawToolOutputs: [sparseRaw], finalResponse: sparseOut)
        #expect(sparseResult.isComplete)
    }

    @Test func pageContinuityExtractorStripsArmadaFootersFencesAndPseudoTables() {
        let midSentenceWithFencedFooter = """
        ```markdown
        7. Where the Subcontractor commenced work under this Subcontract prior to the date of this Subcontract

        ٨RMADA
        Page 12
        ```
        """
        let context1 = PageContinuityExtractor.extract(from: midSentenceWithFencedFooter, pageNumber: 2)
        #expect(context1.trailingExcerpt?.hasSuffix("date of this Subcontract") == true)
        #expect(context1.trailingExcerpt?.contains("Page 12") == false)
        #expect(context1.trailingExcerpt?.contains("```") == false)
        #expect(context1.trailingExcerpt?.contains("ARMADA") == false)

        let completeSentenceWithBoldFooter = """
        The Subcontract will have effect according to its express terms.

        Armada Built Pty Ltd
        ---
        **Page 179**
        """
        let context2 = PageContinuityExtractor.extract(from: completeSentenceWithBoldFooter, pageNumber: 94)
        #expect(context2.trailingExcerpt == nil)

        // Single-column pseudo-table (e.g. cover page) must not emit openTableHeader.
        let coverPseudoTable = """
        | Text |
        | --- |
        | ARMADA BUILT |
        | Major Works Subcontract |
        """
        let context3 = PageContinuityExtractor.extract(from: coverPseudoTable, pageNumber: 1)
        #expect(context3.openTableHeader == nil)
    }

    @Test func pageContinuityExtractorScopesTableHeaderToVisualContinuationRows() throws {
        let openHeader = "| No. | Description | Details |"

        // Case A: Page 41 starts with "Appendix 2 – Special Conditions" heading + list items -> NOT a continuation table.
        let appendix2Lines: [PageContinuityExtractor.VisualTextLine] = [
            .init(text: "Major Works Subcontract (QLD)", boundingBox: CGRect(x: 0.65, y: 0.90, width: 0.25, height: 0.03)),
            .init(text: "Appendix 2 – Special Conditions of Subcontract", boundingBox: CGRect(x: 0.11, y: 0.72, width: 0.60, height: 0.05)),
            .init(text: "(a)", boundingBox: CGRect(x: 0.11, y: 0.45, width: 0.03, height: 0.03)),
            .init(text: "warrants that it has informed itself as to all documents", boundingBox: CGRect(x: 0.18, y: 0.45, width: 0.70, height: 0.03))
        ]
        #expect(!PageContinuityExtractor.topRegionLooksLikeContinuationTableRow(lines: appendix2Lines, openTableHeader: openHeader))

        // Case B: Page 38 starts with multi-column continuation rows -> IS a continuation table.
        let continuationLines: [PageContinuityExtractor.VisualTextLine] = [
            .init(text: "Major Works Subcontract (QLD)", boundingBox: CGRect(x: 0.65, y: 0.90, width: 0.25, height: 0.03)),
            .init(text: "9.", boundingBox: CGRect(x: 0.15, y: 0.76, width: 0.03, height: 0.03)),
            .init(text: "Subcontract Price", boundingBox: CGRect(x: 0.21, y: 0.76, width: 0.16, height: 0.03)),
            .init(text: "$631,439.20", boundingBox: CGRect(x: 0.46, y: 0.76, width: 0.12, height: 0.03))
        ]
        #expect(PageContinuityExtractor.topRegionLooksLikeContinuationTableRow(lines: continuationLines, openTableHeader: openHeader))

        // Case C: Self-headered table on next page -> NOT headerless continuation.
        let selfHeaderedLines: [PageContinuityExtractor.VisualTextLine] = [
            .init(text: "No.", boundingBox: CGRect(x: 0.15, y: 0.76, width: 0.04, height: 0.03)),
            .init(text: "Description", boundingBox: CGRect(x: 0.21, y: 0.76, width: 0.14, height: 0.03)),
            .init(text: "Details", boundingBox: CGRect(x: 0.46, y: 0.76, width: 0.10, height: 0.03))
        ]
        #expect(!PageContinuityExtractor.topRegionLooksLikeContinuationTableRow(lines: selfHeaderedLines, openTableHeader: openHeader))

        // Case D: End-to-end Vision image check with rendered text on PNG.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocr_cont_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let headingImgURL = tempDir.appendingPathComponent("appendix2.png")
        try writeTextImage(
            lines: [
                ("Appendix 2 - Special Conditions", CGPoint(x: 70, y: 850), 22),
                ("The Subcontractor warrants that all terms apply.", CGPoint(x: 70, y: 790), 14)
            ],
            to: headingImgURL
        )
        #expect(!PageContinuityExtractor.visuallyBeginsWithContinuationTableRow(imageURL: headingImgURL, openTableHeader: openHeader))

        let tableImgURL = tempDir.appendingPathComponent("table_cont.png")
        try writeTextImage(
            lines: [
                ("9.", CGPoint(x: 70, y: 850), 14),
                ("Subcontract Price", CGPoint(x: 150, y: 850), 14),
                ("$631,439.20", CGPoint(x: 420, y: 850), 14)
            ],
            to: tableImgURL
        )
        #expect(PageContinuityExtractor.visuallyBeginsWithContinuationTableRow(imageURL: tableImgURL, openTableHeader: openHeader))
    }

    @Test func chatPromptComposerHandlesTextAndImageFallback() {
        #expect(AFMChatPromptComposer.compose(userMessage: "  Hello AFM Core  ", hasImageAttachment: false) == "Hello AFM Core")
        #expect(AFMChatPromptComposer.compose(userMessage: "   ", hasImageAttachment: true) == "Analyze the attached image.")
        #expect(AFMChatPromptComposer.compose(userMessage: "   ", hasImageAttachment: false) == "")
    }

    @Test func chatErrorMapperFormatsContextSessionAndCancellationErrors() {
        let cancelled = AFMChatErrorMapper.map(CancellationError())
        #expect(cancelled.message == "Response stopped.")
        #expect(!cancelled.suggestsNewChat)

        let concurrent = AFMChatErrorMapper.map(LanguageModelSession.Error.concurrentRequests)
        #expect(concurrent.message.contains("already responding"))
        #expect(!concurrent.suggestsNewChat)

        let contextExceeded = AFMChatErrorMapper.map(
            LanguageModelError.contextSizeExceeded(
                .init(contextSize: 8192, tokenCount: 8400, debugDescription: "too long")
            )
        )
        #expect(contextExceeded.message.contains("8400 / 8192"))
        #expect(contextExceeded.suggestsNewChat)
    }

    @MainActor
    @Test func chatViewModelAttachmentRulesAndReset() {
        let vm = AFMChatViewModel()
        let visionDiag = ModelDiagnostics(
            variantName: "AFM 3 Core",
            isCore3: true,
            isCoreAdvanced3: false,
            contextSize: 8192,
            supportsVision: true,
            supportsToolCalling: true,
            supportsGuidedGeneration: true,
            supportsReasoning: false,
            availabilityDescription: "Available",
            isAvailable: true
        )
        let noVisionDiag = ModelDiagnostics(
            variantName: "AFM 3 Core",
            isCore3: true,
            isCoreAdvanced3: false,
            contextSize: 8192,
            supportsVision: false,
            supportsToolCalling: true,
            supportsGuidedGeneration: true,
            supportsReasoning: false,
            availabilityDescription: "Available",
            isAvailable: true
        )

        #expect(!vm.canSend(diagnostics: visionDiag))

        let sampleImage = NSImage(size: NSSize(width: 20, height: 20))
        vm.attachImage(sampleImage, name: "sample.png", diagnostics: noVisionDiag)
        #expect(vm.attachedImage == nil)
        #expect(vm.errorMessage != nil)

        vm.attachImage(sampleImage, name: "sample.png", diagnostics: visionDiag)
        #expect(vm.attachedImage != nil)
        #expect(vm.attachedImageName == "sample.png")
        #expect(vm.errorMessage == nil)
        #expect(vm.canSend(diagnostics: visionDiag))

        vm.clearAttachedImage()
        #expect(vm.attachedImage == nil)
        #expect(vm.attachedImageName == nil)
        #expect(!vm.canSend(diagnostics: visionDiag))

        vm.inputText = "Explain this"
        #expect(vm.canSend(diagnostics: visionDiag))

        vm.messages = [ChatMessage(role: .user, text: "Hi")]
        vm.errorMessage = "Some error"
        vm.suggestsNewChatOnError = true
        vm.transcriptTokenCount = 450
        vm.newChat()

        #expect(vm.messages.isEmpty)
        #expect(vm.errorMessage == nil)
        #expect(!vm.suggestsNewChatOnError)
        #expect(vm.transcriptTokenCount == 0)
        #expect(!vm.hasActiveSession)
    }

    private func writeTextImage(lines: [(String, CGPoint, CGFloat)], to url: URL) throws {
        let width = 800
        let height = 1000
        let img = NSImage(size: NSSize(width: width, height: height))
        img.lockFocus()
        NSColor.white.set()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        for (text, origin, fontSize) in lines {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: NSColor.black
            ]
            NSString(string: text).draw(at: origin, withAttributes: attrs)
        }
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw PDFPageRasterizerError.imageExtractionFailed
        }
        try png.write(to: url)
    }
}
