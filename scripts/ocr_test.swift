#!/usr/bin/env swift

import Foundation
import FoundationModels
import ImageIO
import Vision

@available(macOS 27.0, *)
enum CLIOCRDefaults {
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

    static func buildUserPrompt(_ customPrompt: String?) -> String {
        guard let trimmed = customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return defaultUserTrigger
        }
        return "\(defaultUserTrigger)\n\nAdditional instruction: \(trimmed)"
    }
}

struct CLISavedUsage: Codable {
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningTokens: Int
    let totalTokens: Int
}

struct CLISavedToolCall: Codable {
    let id: String
    let toolName: String
    let argumentsJSON: String
}

struct CLISavedExtraction: Codable {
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
    let usage: CLISavedUsage
    let toolCalls: [CLISavedToolCall]
    let rawToolOutputs: [String]
    let finalResponse: String
}

struct CLIOptions {
    var imagePath = "documents/testImage1.png"
    var pageReference: String?
    var customPrompt: String?
    var outputDirectoryPath = "outputs"
    var shouldSave = true
}

func parseArguments(_ args: [String]) -> CLIOptions {
    var options = CLIOptions()
    var index = 1
    var positionalSet = false

    while index < args.count {
        let arg = args[index]
        switch arg {
        case "--page", "-p":
            index += 1
            if index < args.count { options.pageReference = args[index] }
        case "--prompt":
            index += 1
            if index < args.count { options.customPrompt = args[index] }
        case "--out-dir", "-o":
            index += 1
            if index < args.count { options.outputDirectoryPath = args[index] }
        case "--no-save":
            options.shouldSave = false
        case "--help", "-h":
            print("""
            Usage: ocr_test.swift [image_path] [--page <ref>] [--prompt <optional_text>] [--out-dir <dir>] [--no-save]
            """)
            exit(0)
        default:
            if !arg.hasPrefix("-"), !positionalSet {
                options.imagePath = arg
                positionalSet = true
            }
        }
        index += 1
    }

    return options
}

func resolveURL(_ path: String) -> URL {
    if path.hasPrefix("/") {
        return URL(fileURLWithPath: path)
    }
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return cwd.appendingPathComponent(path)
}

func imagePixelDimensions(at url: URL) -> String? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = props[kCGImagePropertyPixelWidth] as? Int,
          let height = props[kCGImagePropertyPixelHeight] as? Int else {
        return nil
    }
    return "\(width) × \(height) px"
}

func sanitize(_ value: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let mapped = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
    return String(mapped)
        .replacingOccurrences(of: "__+", with: "_", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
}

func escapeYAML(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: " ")
}

func saveExtraction(_ extraction: CLISavedExtraction, toDirectory dirURL: URL) throws -> (URL, URL) {
    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyMMdd_HHmmss"
    let ts = df.string(from: extraction.createdAt)
    let stem = sanitize(URL(fileURLWithPath: extraction.imagePath).deletingPathExtension().lastPathComponent)
    let pageSuffix: String
    if let page = extraction.pageReference?.trimmingCharacters(in: .whitespacesAndNewlines),
       !page.isEmpty,
       !sanitize(page).isEmpty {
        pageSuffix = "_p\(sanitize(page))"
    } else {
        pageSuffix = ""
    }
    let base = "\(ts)_\(stem.isEmpty ? "image" : stem)\(pageSuffix)"

    let mdURL = dirURL.appendingPathComponent("\(base).md")
    let jsonURL = dirURL.appendingPathComponent("\(base).json")

    let iso = ISO8601DateFormatter().string(from: extraction.createdAt)
    let pageLine = extraction.pageReference?.isEmpty == false ? extraction.pageReference! : "n/a"
    let dimsLine = extraction.imageDimensions ?? "unknown"
    let customLine = extraction.customPrompt?.isEmpty == false ? extraction.customPrompt! : "(none)"
    let rawText = extraction.rawToolOutputs.isEmpty
        ? "(No OCRTool output recorded)"
        : extraction.rawToolOutputs.joined(separator: "\n\n---\n\n")

    let markdown = """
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
    custom_prompt: "\(escapeYAML(customLine))"
    ---

    # OCR Extraction — \(extraction.imageName) (Page: \(pageLine))

    - **Source Image:** [\(extraction.imageName)](file://\(extraction.imagePath)) (`\(dimsLine)`)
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

    try markdown.write(to: mdURL, atomically: true, encoding: .utf8)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(extraction)
    try data.write(to: jsonURL, options: .atomic)

    return (mdURL, jsonURL)
}

@available(macOS 27.0, *)
func formatTranscriptSegment(_ segment: Transcript.Segment) -> String {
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

@available(macOS 27.0, *)
func runOCRDiagnostics(options: CLIOptions) async {
    let imageURL = resolveURL(options.imagePath)
    guard FileManager.default.fileExists(atPath: imageURL.path) else {
        fputs("Error: Image file not found at \(imageURL.path)\n", stderr)
        exit(1)
    }

    let dimensions = imagePixelDimensions(at: imageURL)
    let model = SystemLanguageModel.default

    print("=== AFM & OCRTool Diagnostics ===")
    print("Image: \(imageURL.lastPathComponent) (\(dimensions ?? "unknown"))")
    print("Path:  \(imageURL.path)")
    print("Page:  \(options.pageReference ?? "(none)")")
    print("Model variant: \(model.variant.displayName) (core3=\(model.variant == .core3), coreAdvanced3=\(model.variant == .coreAdvanced3))")
    print("Context size: \(model.contextSize) tokens")
    print("Capabilities: vision=\(model.capabilities.contains(.vision)), toolCalling=\(model.capabilities.contains(.toolCalling)), guided=\(model.capabilities.contains(.guidedGeneration)), reasoning=\(model.capabilities.contains(.reasoning))")

    switch model.availability {
    case .available:
        print("Availability: available")
    case .unavailable(let reason):
        print("Availability: unavailable (\(reason))")
        exit(2)
    }

    guard model.capabilities.contains(.vision) else {
        fputs("Error: Active model variant (\(model.variant.displayName)) does not advertise .vision capability.\n", stderr)
        exit(3)
    }

    let instructions = Instructions(CLIOCRDefaults.systemPrompt)
    let systemPromptTokens = (try? await model.tokenCount(for: instructions)) ?? -1
    if systemPromptTokens >= 0 {
        print("System prompt tokens: \(systemPromptTokens)")
    }

    let ocrTool = OCRTool()
    let session = LanguageModelSession(
        model: model,
        tools: [ocrTool],
        instructions: instructions
    )

    let userPrompt = CLIOCRDefaults.buildUserPrompt(options.customPrompt)
    print("User prompt: \(userPrompt)")
    print("Running LanguageModelSession with OCRTool (\(ocrTool.name))...\n")

    let clock = ContinuousClock()
    let start = clock.now

    do {
        let response = try await session.respond {
            userPrompt
            Attachment(imageURL: imageURL).label("document")
        }
        let elapsed = start.duration(to: clock.now)
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        print("=== Usage & Timing ===")
        print("Elapsed: \(String(format: "%.2f", elapsedSeconds))s")
        print("Input tokens:  \(response.usage.input.totalTokenCount) (cached: \(response.usage.input.cachedTokenCount))")
        print("Output tokens: \(response.usage.output.totalTokenCount) (reasoning: \(response.usage.output.reasoningTokenCount))")
        print("Total tokens:  \(response.usage.totalTokenCount) / \(model.contextSize)\n")

        var toolCalls: [CLISavedToolCall] = []
        var rawToolOutputs: [String] = []

        print("=== Transcript Tool Activity ===")
        for entry in response.transcriptEntries {
            switch entry {
            case .toolCalls(let calls):
                for call in calls {
                    let record = CLISavedToolCall(
                        id: call.id,
                        toolName: call.toolName,
                        argumentsJSON: call.arguments.jsonString
                    )
                    toolCalls.append(record)
                    print("[ToolCall #\(toolCalls.count)] name=\(call.toolName), args=\(call.arguments.jsonString)")
                }
            case .toolOutput(let output):
                let combined = output.segments.map(formatTranscriptSegment).joined(separator: "\n")
                rawToolOutputs.append(combined)
                print("[ToolOutput] name=\(output.toolName), chars=\(combined.count)")
            default:
                break
            }
        }

        if options.shouldSave {
            let extraction = CLISavedExtraction(
                id: UUID(),
                createdAt: Date(),
                pageReference: options.pageReference,
                imageName: imageURL.lastPathComponent,
                imagePath: imageURL.path,
                imageDimensions: dimensions,
                modelVariant: model.variant.displayName,
                contextSize: model.contextSize,
                systemPrompt: CLIOCRDefaults.systemPrompt,
                customPrompt: options.customPrompt,
                elapsedSeconds: elapsedSeconds,
                usage: CLISavedUsage(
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
            let outDirURL = resolveURL(options.outputDirectoryPath)
            let (mdURL, jsonURL) = try saveExtraction(extraction, toDirectory: outDirURL)
            print("\n=== Saved Extraction ===")
            print("Markdown: \(mdURL.path)")
            print("JSON:     \(jsonURL.path)")
        }

        print("\n=== Final LLM Response (Structured Markdown) ===")
        print(response.content)
    } catch let error as LanguageModelSession.ToolCallError {
        fputs("ToolCallError in tool '\(error.tool.name)': \(error.localizedDescription)\n", stderr)
        exit(4)
    } catch let error as LanguageModelError {
        fputs("LanguageModelError: \(error)\n", stderr)
        exit(5)
    } catch {
        fputs("Unexpected error: \(error)\n", stderr)
        exit(6)
    }
}

guard #available(macOS 27.0, *) else {
    fputs("Error: macOS 27.0 or newer is required.\n", stderr)
    exit(1)
}

let options = parseArguments(CommandLine.arguments)
await runOCRDiagnostics(options: options)
