import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct RasterizedPageSize: Sendable, Equatable {
    let pixelWidth: Int
    let pixelHeight: Int
    let effectiveScale: Double

    var dimensionsDescription: String {
        "\(pixelWidth) × \(pixelHeight) px"
    }
}

struct MaterializedPageImage: Sendable {
    let imageURL: URL
    let dimensionsDescription: String
    let isTemporaryFile: Bool

    nonisolated func cleanupIfTemporary() {
        if isTemporaryFile {
            try? FileManager.default.removeItem(at: imageURL)
        }
    }
}

enum PDFPageRasterizerError: LocalizedError, Sendable {
    case unreadablePDF(URL)
    case missingPage(pageIndex0: Int, url: URL)
    case invalidPageBounds(pageIndex0: Int)
    case contextCreationFailed
    case imageExtractionFailed
    case unreadableImageSource(URL)
    case missingImageFrame(frameIndex: Int, url: URL)
    case temporaryWriteFailed(URL)

    var errorDescription: String? {
        switch self {
        case .unreadablePDF(let url):
            "Could not open PDF for rasterization: \(url.lastPathComponent)."
        case .missingPage(let pageIndex0, let url):
            "Missing page \(pageIndex0 + 1) in \(url.lastPathComponent)."
        case .invalidPageBounds(let pageIndex0):
            "PDF page \(pageIndex0 + 1) has empty or invalid cropBox bounds."
        case .contextCreationFailed:
            "Failed to allocate bitmap CGContext for PDF page rendering."
        case .imageExtractionFailed:
            "Failed to create CGImage from rendered PDF page context."
        case .unreadableImageSource(let url):
            "Could not open image source at \(url.lastPathComponent)."
        case .missingImageFrame(let frameIndex, let url):
            "Missing frame \(frameIndex + 1) in \(url.lastPathComponent)."
        case .temporaryWriteFailed(let url):
            "Could not write temporary PNG at \(url.path)."
        }
    }
}

/// Renders PDF pages (including annotations and rotation) and extracts multi-frame image pages into temporary PNGs.
enum PDFPageRasterizer {
    static let defaultScale: Double = 2.0
    static let defaultMaxLongEdge: Int = 2400

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Computes target pixel dimensions from `cropBox` and `rotation`, scaling by `scale` and clamping to `maxLongEdge`.
    nonisolated static func computePixelSize(
        cropBox: CGRect,
        rotation: Int,
        scale: Double = defaultScale,
        maxLongEdge: Int = defaultMaxLongEdge
    ) -> RasterizedPageSize? {
        guard cropBox.width > 0, cropBox.height > 0,
              cropBox.width.isFinite, cropBox.height.isFinite,
              scale > 0, maxLongEdge > 0 else {
            return nil
        }

        let normalizedRotation = ((rotation % 360) + 360) % 360
        let visualWidth = (normalizedRotation == 90 || normalizedRotation == 270) ? cropBox.height : cropBox.width
        let visualHeight = (normalizedRotation == 90 || normalizedRotation == 270) ? cropBox.width : cropBox.height

        let rawLongEdge = max(visualWidth, visualHeight)
        let cappedScale = min(scale, Double(maxLongEdge) / Double(rawLongEdge))

        let pixelWidth = max(1, Int((Double(visualWidth) * cappedScale).rounded()))
        let pixelHeight = max(1, Int((Double(visualHeight) * cappedScale).rounded()))

        return RasterizedPageSize(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            effectiveScale: cappedScale
        )
    }

    /// Renders a single `PDFPage` onto an opaque white sRGB bitmap, preserving PDF annotations and rotation.
    nonisolated static func rasterizePage(
        _ page: PDFPage,
        pageIndex0: Int,
        scale: Double = defaultScale,
        maxLongEdge: Int = defaultMaxLongEdge
    ) throws -> (cgImage: CGImage, size: RasterizedPageSize) {
        let cropBox = page.bounds(for: .cropBox)
        guard let targetSize = computePixelSize(
            cropBox: cropBox,
            rotation: page.rotation,
            scale: scale,
            maxLongEdge: maxLongEdge
        ) else {
            throw PDFPageRasterizerError.invalidPageBounds(pageIndex0: pageIndex0)
        }

        guard let context = CGContext(
            data: nil,
            width: targetSize.pixelWidth,
            height: targetSize.pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetSize.pixelWidth * 4,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw PDFPageRasterizerError.contextCreationFailed
        }

        let white = CGColor(colorSpace: sRGBColorSpace, components: [1.0, 1.0, 1.0, 1.0])
            ?? CGColor(gray: 1.0, alpha: 1.0)
        context.setFillColor(white)
        context.fill(CGRect(x: 0, y: 0, width: targetSize.pixelWidth, height: targetSize.pixelHeight))

        context.interpolationQuality = .high
        context.saveGState()
        context.scaleBy(x: targetSize.effectiveScale, y: targetSize.effectiveScale)
        // PDFPage.draw(with: .cropBox, to:) applies page.transform(for: .cropBox), handling origin and rotation.
        page.draw(with: .cropBox, to: context)
        context.restoreGState()

        guard let cgImage = context.makeImage() else {
            throw PDFPageRasterizerError.imageExtractionFailed
        }

        return (cgImage, targetSize)
    }

    /// Opens `pdfURL`, unlocks if empty-password protected, rasterizes `pageIndex0`, and writes a temporary PNG.
    nonisolated static func renderPDFPageToTemporaryPNG(
        at pdfURL: URL,
        pageIndex0: Int,
        pdfPassword: String? = nil,
        scale: Double = defaultScale,
        maxLongEdge: Int = defaultMaxLongEdge
    ) throws -> MaterializedPageImage {
        try autoreleasepool {
            guard let document = PDFDocument(url: pdfURL) else {
                throw PDFPageRasterizerError.unreadablePDF(pdfURL)
            }
            if document.isLocked {
                _ = document.unlock(withPassword: "")
                if document.isLocked, let pdfPassword, !pdfPassword.isEmpty {
                    _ = document.unlock(withPassword: pdfPassword)
                }
            }
            guard let page = document.page(at: pageIndex0) else {
                throw PDFPageRasterizerError.missingPage(pageIndex0: pageIndex0, url: pdfURL)
            }

            let (cgImage, size) = try rasterizePage(
                page,
                pageIndex0: pageIndex0,
                scale: scale,
                maxLongEdge: maxLongEdge
            )
            let tempURL = try writeTemporaryPNG(from: cgImage, prefix: "ocr_pdf_p\(pageIndex0 + 1)")
            return MaterializedPageImage(
                imageURL: tempURL,
                dimensionsDescription: size.dimensionsDescription,
                isTemporaryFile: true
            )
        }
    }

    /// Materializes any `DocumentPageItem` into an image URL ready for `ImagePreprocessor` / `OCRTool`.
    nonisolated static func materializePage(
        _ item: DocumentPageItem,
        pdfPassword: String? = nil,
        scale: Double = defaultScale,
        maxLongEdge: Int = defaultMaxLongEdge
    ) throws -> MaterializedPageImage {
        switch item.kind {
        case .imageFile(let url):
            let dims = ImageMetadata.pixelDimensionsDescription(at: url) ?? "unknown"
            return MaterializedPageImage(
                imageURL: url,
                dimensionsDescription: dims,
                isTemporaryFile: false
            )

        case .imageFrame(let url, let frameIndex):
            return try autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    throw PDFPageRasterizerError.unreadableImageSource(url)
                }
                let options: [CFString: Any] = [
                    kCGImageSourceShouldCache: false
                ]
                guard let cgImage = CGImageSourceCreateImageAtIndex(source, frameIndex, options as CFDictionary) else {
                    throw PDFPageRasterizerError.missingImageFrame(frameIndex: frameIndex, url: url)
                }
                let tempURL = try writeTemporaryPNG(from: cgImage, prefix: "ocr_frame_\(frameIndex + 1)")
                let dims = "\(cgImage.width) × \(cgImage.height) px"
                return MaterializedPageImage(
                    imageURL: tempURL,
                    dimensionsDescription: dims,
                    isTemporaryFile: true
                )
            }

        case .pdfPage(let url, let pageIndex0):
            return try renderPDFPageToTemporaryPNG(
                at: url,
                pageIndex0: pageIndex0,
                pdfPassword: pdfPassword,
                scale: scale,
                maxLongEdge: maxLongEdge
            )
        }
    }

    nonisolated static func writeTemporaryPNG(from cgImage: CGImage, prefix: String = "ocr_page") throws -> URL {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)_\(UUID().uuidString)")
            .appendingPathExtension("png")

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw PDFPageRasterizerError.temporaryWriteFailed(tempURL)
        }

        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PDFPageRasterizerError.temporaryWriteFailed(tempURL)
        }
        return tempURL
    }
}
