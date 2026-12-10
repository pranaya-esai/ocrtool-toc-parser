import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pre-processing presets applied before passing an image `Attachment` to `LanguageModelSession` and `OCRTool`.
enum ImagePreprocessingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case none
    case clarity
    case inkSuppression
    case clarityAndInkSuppression

    var id: Self { self }

    var displayName: String {
        switch self {
        case .none:
            "Original (None)"
        case .clarity:
            "Clarity"
        case .inkSuppression:
            "Ink Suppression"
        case .clarityAndInkSuppression:
            "Clarity + Ink Suppression"
        }
    }

    var shortLabel: String {
        switch self {
        case .none:
            "Original"
        case .clarity:
            "Clarity"
        case .inkSuppression:
            "Ink Suppression"
        case .clarityAndInkSuppression:
            "Clarity + Ink"
        }
    }

    var usesInkSuppression: Bool {
        switch self {
        case .inkSuppression, .clarityAndInkSuppression:
            true
        case .none, .clarity:
            false
        }
    }

    var filenameTag: String? {
        switch self {
        case .none:
            nil
        case .clarity:
            "pp-clarity"
        case .inkSuppression:
            "pp-ink"
        case .clarityAndInkSuppression:
            "pp-clarity-ink"
        }
    }

    static func fromStored(_ rawValue: String) -> ImagePreprocessingMode? {
        if rawValue == "stampSuppression" {
            return .clarityAndInkSuppression
        }
        return ImagePreprocessingMode(rawValue: rawValue)
    }

    static func parseCLI(_ rawValue: String) -> ImagePreprocessingMode? {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "none", "original":
            .none
        case "clarity":
            .clarity
        case "ink", "inksuppression", "ink-suppression":
            .inkSuppression
        case "clarity-ink", "clarity+ink", "clarityandinksuppression", "clarity-and-ink":
            .clarityAndInkSuppression
        default:
            nil
        }
    }
}

struct PreprocessedImageResult: Sendable {
    let cgImage: CGImage
    let pixelWidth: Int
    let pixelHeight: Int
    let mode: ImagePreprocessingMode

    var dimensionsDescription: String {
        "\(pixelWidth) × \(pixelHeight) px"
    }
}

enum ImagePreprocessorError: LocalizedError {
    case unreadableImage(URL)
    case emptyExtent
    case renderFailed
    case temporaryWriteFailed(URL)

    var errorDescription: String? {
        switch self {
        case .unreadableImage(let url):
            "Could not load image for pre-processing at \(url.lastPathComponent)."
        case .emptyExtent:
            "Pre-processed image produced an empty extent."
        case .renderFailed:
            "CoreImage failed to render the pre-processed image."
        case .temporaryWriteFailed(let url):
            "Could not write temporary pre-processed image to \(url.path)."
        }
    }
}

/// Thread-safe CoreImage pipeline for upscaling, tone cleanup, and stamp ink suppression.
enum ImagePreprocessor {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // CIContext is Sendable and thread-safe; a shared instance avoids per-call context creation.
    private static let sharedContext = CIContext(options: [
        .workingColorSpace: sRGBColorSpace,
        .outputColorSpace: sRGBColorSpace
    ])

    /// Processes the image at `url` off the main actor according to `mode` and `stampSuppressionStrength` (`0.0...1.0`).
    nonisolated static func processImage(
        at url: URL,
        mode: ImagePreprocessingMode,
        stampSuppressionStrength: Double = 0.90
    ) async throws -> PreprocessedImageResult {
        try await Task.detached(priority: .userInitiated) {
            try processImageSync(
                at: url,
                mode: mode,
                stampSuppressionStrength: stampSuppressionStrength
            )
        }.value
    }

    /// Writes `cgImage` to a unique temporary PNG URL inside `FileManager.default.temporaryDirectory`.
    nonisolated static func writeTemporaryPNG(from cgImage: CGImage) throws -> URL {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ocr_preprocessed_\(UUID().uuidString)")
            .appendingPathExtension("png")

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ImagePreprocessorError.temporaryWriteFailed(tempURL)
        }

        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ImagePreprocessorError.temporaryWriteFailed(tempURL)
        }
        return tempURL
    }

    private nonisolated static func processImageSync(
        at url: URL,
        mode: ImagePreprocessingMode,
        stampSuppressionStrength: Double
    ) throws -> PreprocessedImageResult {
        guard let loaded = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw ImagePreprocessorError.unreadableImage(url)
        }

        let baseExtent = loaded.extent
        guard !baseExtent.isEmpty, baseExtent.width.isFinite, baseExtent.height.isFinite else {
            throw ImagePreprocessorError.emptyExtent
        }

        // Normalize origin to (0, 0) and flatten any alpha channel onto solid white paper.
        let originNormalized = loaded.transformed(
            by: CGAffineTransform(translationX: -baseExtent.origin.x, y: -baseExtent.origin.y)
        )
        let normalizedExtent = originNormalized.extent
        let whiteBackground = CIImage(color: .white).cropped(to: normalizedExtent)
        var current = originNormalized.composited(over: whiteBackground).cropped(to: normalizedExtent)

        switch mode {
        case .none:
            break

        case .clarity:
            current = applyUpscaleIfNeeded(to: current)
            current = applyToneAndSharpen(to: current)

        case .inkSuppression:
            let clampedStrength = max(0.0, min(1.0, stampSuppressionStrength))
            current = applyInkSuppressionLUT(to: current, strength: clampedStrength)

        case .clarityAndInkSuppression:
            let clampedStrength = max(0.0, min(1.0, stampSuppressionStrength))
            current = applyInkSuppressionLUT(to: current, strength: clampedStrength)
            current = applyUpscaleIfNeeded(to: current)
            current = applyToneAndSharpen(to: current)
        }

        let finalExtent = current.extent.integral
        guard !finalExtent.isEmpty,
              let cgImage = sharedContext.createCGImage(current, from: finalExtent) else {
            throw ImagePreprocessorError.renderFailed
        }

        return PreprocessedImageResult(
            cgImage: cgImage,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            mode: mode
        )
    }

    /// Gently upscales low-DPI scans using Lanczos resampling while keeping pixel dimensions moderate.
    private nonisolated static func applyUpscaleIfNeeded(to image: CIImage) -> CIImage {
        let width = image.extent.width
        let height = image.extent.height
        let minEdge = min(width, height)
        let maxEdge = max(width, height)
        guard minEdge > 0, maxEdge > 0 else { return image }

        let targetMinEdge: CGFloat = 1250
        let maxAllowedLongEdge: CGFloat = 2400
        guard minEdge < targetMinEdge, maxEdge < maxAllowedLongEdge else {
            return image
        }

        let desiredScale = min(1.5, targetMinEdge / minEdge)
        let cappedScale = min(desiredScale, maxAllowedLongEdge / maxEdge)
        guard cappedScale > 1.05 else {
            return image
        }

        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = image
        lanczos.scale = Float(cappedScale)
        lanczos.aspectRatio = 1.0
        return lanczos.outputImage ?? image
    }

    /// Applies a subtle S-curve and light unsharp masking without over-contrasting thin strokes.
    private nonisolated static func applyToneAndSharpen(to image: CIImage) -> CIImage {
        let toneCurve = CIFilter.toneCurve()
        toneCurve.inputImage = image
        toneCurve.point0 = CGPoint(x: 0.0, y: 0.0)
        toneCurve.point1 = CGPoint(x: 0.25, y: 0.21)
        toneCurve.point2 = CGPoint(x: 0.50, y: 0.50)
        toneCurve.point3 = CGPoint(x: 0.85, y: 0.91)
        toneCurve.point4 = CGPoint(x: 1.0, y: 1.0)

        let curved = toneCurve.outputImage ?? image

        let sharpen = CIFilter.unsharpMask()
        sharpen.inputImage = curved
        sharpen.radius = 0.9
        sharpen.intensity = 0.28
        return (sharpen.outputImage ?? curved).cropped(to: image.extent)
    }

    /// Suppresses saturated blue/violet stamp & pen ink (and bright yellow highlights) while preserving neutral dark text.
    private nonisolated static func applyInkSuppressionLUT(to image: CIImage, strength: Double) -> CIImage {
        let dimension = 32
        let cubeData = makeInkSuppressionCubeData(dimension: dimension, strength: Float(strength))

        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = image
        filter.cubeDimension = Float(dimension)
        filter.cubeData = cubeData
        filter.colorSpace = sRGBColorSpace
        return filter.outputImage ?? image
    }

    private nonisolated static func makeInkSuppressionCubeData(dimension: Int, strength: Float) -> Data {
        let count = dimension * dimension * dimension * 4
        var floats = [Float](repeating: 0, count: count)
        let denom = Float(dimension - 1)
        var offset = 0

        for bIndex in 0..<dimension {
            let b = Float(bIndex) / denom
            for gIndex in 0..<dimension {
                let g = Float(gIndex) / denom
                for rIndex in 0..<dimension {
                    let r = Float(rIndex) / denom

                    let (h, s, v) = rgbToHSV(r: r, g: g, b: b)

                    // Blue / indigo / purple stamp & pen ink: hue ~180°–315° with noticeable chroma.
                    let blueHueWeight = hueBandWeight(hue: h, lowStart: 180, lowFull: 202, highFull: 292, highEnd: 315)
                    let blueSatWeight = smoothstep(edge0: 0.14, edge1: 0.30, value: s)
                    let blueMask = blueHueWeight * blueSatWeight

                    // Bright yellow highlight markers (e.g., highlighted "insert" placeholders): hue ~38°–75°.
                    let yellowHueWeight = hueBandWeight(hue: h, lowStart: 36, lowFull: 46, highFull: 68, highEnd: 80)
                    let yellowSatWeight = smoothstep(edge0: 0.25, edge1: 0.45, value: s)
                    let yellowValWeight = smoothstep(edge0: 0.60, edge1: 0.80, value: v)
                    let yellowMask = yellowHueWeight * yellowSatWeight * yellowValWeight

                    let combinedMask = min(1.0, max(blueMask, yellowMask))
                    let blend = combinedMask * strength

                    floats[offset] = r + (1.0 - r) * blend
                    floats[offset + 1] = g + (1.0 - g) * blend
                    floats[offset + 2] = b + (1.0 - b) * blend
                    floats[offset + 3] = 1.0
                    offset += 4
                }
            }
        }

        return floats.withUnsafeBytes { Data($0) }
    }

    private nonisolated static func rgbToHSV(r: Float, g: Float, b: Float) -> (h: Float, s: Float, v: Float) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC

        let v = maxC
        let s = maxC > 0.0001 ? (delta / maxC) : 0.0

        var h: Float = 0
        if delta > 0.0001 {
            if maxC == r {
                h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxC == g {
                h = 60.0 * (((b - r) / delta) + 2.0)
            } else {
                h = 60.0 * (((r - g) / delta) + 4.0)
            }
            if h < 0 {
                h += 360.0
            }
        }
        return (h, s, v)
    }

    private nonisolated static func hueBandWeight(
        hue: Float,
        lowStart: Float,
        lowFull: Float,
        highFull: Float,
        highEnd: Float
    ) -> Float {
        if hue <= lowStart || hue >= highEnd {
            return 0
        }
        if hue >= lowFull && hue <= highFull {
            return 1
        }
        if hue < lowFull {
            return smoothstep(edge0: lowStart, edge1: lowFull, value: hue)
        }
        return 1.0 - smoothstep(edge0: highFull, edge1: highEnd, value: hue)
    }

    private nonisolated static func smoothstep(edge0: Float, edge1: Float, value: Float) -> Float {
        guard edge1 > edge0 else { return value >= edge1 ? 1 : 0 }
        let t = max(0, min(1, (value - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }
}
