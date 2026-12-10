import Foundation
import FoundationModels
import ImageIO

struct ModelDiagnostics: Sendable {
    let variantName: String
    let isCore3: Bool
    let isCoreAdvanced3: Bool
    let contextSize: Int
    let supportsVision: Bool
    let supportsToolCalling: Bool
    let supportsGuidedGeneration: Bool
    let supportsReasoning: Bool
    let availabilityDescription: String
    let isAvailable: Bool

    static func current() -> ModelDiagnostics {
        let model = SystemLanguageModel.default
        let availabilityDescription: String
        let isAvailable: Bool

        switch model.availability {
        case .available:
            availabilityDescription = "Available"
            isAvailable = true
        case .unavailable(let reason):
            availabilityDescription = "Unavailable (\(reason))"
            isAvailable = false
        }

        return ModelDiagnostics(
            variantName: model.variant.displayName,
            isCore3: model.variant == .core3,
            isCoreAdvanced3: model.variant == .coreAdvanced3,
            contextSize: model.contextSize,
            supportsVision: model.capabilities.contains(.vision),
            supportsToolCalling: model.capabilities.contains(.toolCalling),
            supportsGuidedGeneration: model.capabilities.contains(.guidedGeneration),
            supportsReasoning: model.capabilities.contains(.reasoning),
            availabilityDescription: availabilityDescription,
            isAvailable: isAvailable
        )
    }

    static func systemPromptTokenCount() async -> Int? {
        let instructions = Instructions(OCRPromptDefaults.systemPrompt)
        return try? await SystemLanguageModel.default.tokenCount(for: instructions)
    }
}

struct OCRRunResult: Sendable {
    let extraction: SavedOCRExtraction
    let elapsedDescription: String
    let savedMarkdownURL: URL?
    let savedJSONURL: URL?
    let saveErrorDescription: String?
}

enum ImageMetadata {
    nonisolated static func pixelDimensionsDescription(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return "\(width) × \(height) px"
    }
}
