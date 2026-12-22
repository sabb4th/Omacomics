import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
#if canImport(Metal)
import Metal
#endif

/// Optional filters applied to pages before showing them: automatic cropping of white
/// borders (common in scans) and quality upscaling for low-resolution pages.
enum ImageProcessing {
    /// Metal-backed context without intermediate texture caching: keeps GPU memory lean on
    /// constrained devices (e.g. 3 GB iPads) while leveraging Apple GPU shaders.
    private static let context: CIContext = {
        #if canImport(Metal)
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .useSoftwareRenderer: false
            ])
        }
        #endif
        return CIContext(options: [.cacheIntermediates: false])
    }()

    /// Maximum dimension used when scanning for white borders. A 256 px bitmap occupies
    /// ~256 KB instead of tens of MB, avoids materializing a full-res `CIImage`, and handles
    /// every source pixel format (including 1-byte grayscale manga scans) uniformly.
    private static let cropAnalysisMaxDimension: CGFloat = 256

    /// Applies any combination of optional filters in a single pass:
    /// - Crop alone uses zero-copy `CGImage.cropping(to:)`.
    /// - Contrast/tint and Lanczos upscaling are chained in one Core Image graph with a
    ///   single `createCGImage` materialization instead of up to four round-trips.
    static func apply(
        to image: PlatformImage,
        autoCrop: Bool,
        autoTintContrast: Bool,
        upscaleTargetSize: CGSize?
    ) -> PlatformImage {
        guard autoCrop || autoTintContrast || upscaleTargetSize != nil,
              let originalCG = image.cgImageRepresentation else {
            return image
        }

        var workingCG = originalCG
        var didModify = false

        if autoCrop, let cropRect = contentCropRect(for: originalCG) {
            let height = CGFloat(originalCG.height)
            let flipped = CGRect(
                x: cropRect.minX,
                y: height - cropRect.maxY,
                width: cropRect.width,
                height: cropRect.height
            )
            let bounds = CGRect(x: 0, y: 0, width: originalCG.width, height: originalCG.height)
            let clamped = flipped.intersection(bounds).integral
            if clamped.width > 4, clamped.height > 4, clamped != bounds,
               let cropped = originalCG.cropping(to: clamped) {
                workingCG = cropped
                didModify = true
            }
        }

        let upscaleFactor = upscaleTargetSize.flatMap { computeUpscaleFactor(for: workingCG, targetSize: $0) }
        guard autoTintContrast || upscaleFactor != nil else {
            return didModify ? PlatformImage.from(cgImage: workingCG) : image
        }

        var ciImage = CIImage(cgImage: workingCG)

        if autoTintContrast {
            let colorFilter = CIFilter.colorControls()
            colorFilter.inputImage = ciImage
            colorFilter.contrast = 1.12
            colorFilter.saturation = 1.08
            colorFilter.brightness = 0.0
            if let output = colorFilter.outputImage {
                ciImage = output
                didModify = true
            }
        }

        if let scale = upscaleFactor {
            let upscaleFilter = CIFilter.lanczosScaleTransform()
            upscaleFilter.inputImage = ciImage
            upscaleFilter.scale = Float(scale)
            upscaleFilter.aspectRatio = 1
            if let output = upscaleFilter.outputImage {
                ciImage = output
                didModify = true
            }
        }

        guard didModify, let result = context.createCGImage(ciImage, from: ciImage.extent) else {
            return didModify ? PlatformImage.from(cgImage: workingCG) : image
        }
        return PlatformImage.from(cgImage: result)
    }

    /// Detects and removes uniformly light (white/near-white) borders around the page.
    static func autoCropWhiteBorders(_ image: PlatformImage) -> PlatformImage {
        apply(to: image, autoCrop: true, autoTintContrast: false, upscaleTargetSize: nil)
    }

    /// The content rectangle `autoCropWhiteBorders` would crop to, in pixel coordinates with
    /// the origin at the top left (the same convention as `crop(_:to:)`) — `nil` when nothing
    /// would be cropped. Exposed so callers whose own coordinates refer to the *original*,
    /// uncropped page (e.g. OCR search highlights) can translate into the cropped page's space
    /// without redoing the border detection themselves.
    static func contentCropRect(_ image: PlatformImage) -> CGRect? {
        guard let cgImage = image.cgImageRepresentation else { return nil }
        return contentCropRect(for: cgImage)
    }

    /// Applies a Lanczos upscale (better quality than plain on-screen resizing)
    /// when the page is smaller than the target size.
    static func upscaleIfNeeded(_ image: PlatformImage, targetSize: CGSize) -> PlatformImage {
        apply(to: image, autoCrop: false, autoTintContrast: false, upscaleTargetSize: targetSize)
    }

    /// Automatically corrects contrast and saturation of a scanned page (often
    /// flat/faded), without requiring a manual tint like the user-configurable
    /// "page tint".
    static func autoTintAndContrast(_ image: PlatformImage) -> PlatformImage {
        apply(to: image, autoCrop: false, autoTintContrast: true, upscaleTargetSize: nil)
    }

    /// Crops the image to the given rectangle, expressed in pixel coordinates (origin at the
    /// top left, as in display space). Used to share only a single panel.
    static func crop(_ image: PlatformImage, to rectTopLeftOrigin: CGRect) -> PlatformImage? {
        guard let cgImage = image.cgImageRepresentation else { return nil }
        let height = CGFloat(cgImage.height)
        // CGImage.cropping uses coordinates with origin at the bottom left: we convert the Y.
        let flippedRect = CGRect(
            x: rectTopLeftOrigin.minX,
            y: height - rectTopLeftOrigin.maxY,
            width: rectTopLeftOrigin.width,
            height: rectTopLeftOrigin.height
        )
        let bounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        let clamped = flippedRect.intersection(bounds)
        guard clamped.width > 1, clamped.height > 1, let cropped = cgImage.cropping(to: clamped) else { return nil }
        return PlatformImage.from(cgImage: cropped)
    }

    private static func computeUpscaleFactor(for cgImage: CGImage, targetSize: CGSize) -> CGFloat? {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        guard width > 0, height > 0, targetSize.width > 0, targetSize.height > 0 else { return nil }
        let scale = max(targetSize.width / width, targetSize.height / height)
        guard scale > 1.15 else { return nil }
        return min(scale, 3.0)
    }

    /// Finds the content rectangle (top-left origin, in original pixel coordinates) by
    /// rendering a tiny RGBA8 thumbnail and scanning from all four edges toward the center.
    private static func contentCropRect(for cgImage: CGImage) -> CGRect? {
        let originalWidth = cgImage.width
        let originalHeight = cgImage.height
        guard originalWidth > 4, originalHeight > 4 else { return nil }

        let maxDim = CGFloat(max(originalWidth, originalHeight))
        let downscale = min(1.0, cropAnalysisMaxDimension / maxDim)
        let width = max(Int((CGFloat(originalWidth) * downscale).rounded()), 1)
        let height = max(Int((CGFloat(originalHeight) * downscale).rounded()), 1)
        guard width > 4, height > 4 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 255, count: height * bytesPerRow)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let rendered: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        let whiteThreshold = 245
        let maxNonWhiteFraction = 0.02

        return pixels.withUnsafeBufferPointer { bytes in
            func luminance(x: Int, y: Int) -> Int {
                let offset = y * bytesPerRow + x * bytesPerPixel
                return (Int(bytes[offset]) + Int(bytes[offset + 1]) + Int(bytes[offset + 2])) / 3
            }

            func rowIsMostlyWhite(_ y: Int) -> Bool {
                var nonWhite = 0
                let rowOffset = y * bytesPerRow
                for x in 0..<width {
                    let offset = rowOffset + x * bytesPerPixel
                    if (Int(bytes[offset]) + Int(bytes[offset + 1]) + Int(bytes[offset + 2])) / 3 < whiteThreshold {
                        nonWhite += 1
                    }
                }
                return Double(nonWhite) / Double(width) < maxNonWhiteFraction
            }

            func columnIsMostlyWhite(_ x: Int) -> Bool {
                var nonWhite = 0
                for y in 0..<height {
                    if luminance(x: x, y: y) < whiteThreshold {
                        nonWhite += 1
                    }
                }
                return Double(nonWhite) / Double(height) < maxNonWhiteFraction
            }

            var top = 0
            while top < height / 4, rowIsMostlyWhite(top) { top += 1 }
            var bottom = height - 1
            while bottom > height - height / 4, bottom > top, rowIsMostlyWhite(bottom) { bottom -= 1 }
            var left = 0
            while left < width / 4, columnIsMostlyWhite(left) { left += 1 }
            var right = width - 1
            while right > width - width / 4, right > left, columnIsMostlyWhite(right) { right -= 1 }

            guard top > 0 || bottom < height - 1 || left > 0 || right < width - 1 else { return nil }
            guard right > left, bottom > top else { return nil }

            let scaleX = CGFloat(originalWidth) / CGFloat(width)
            let scaleY = CGFloat(originalHeight) / CGFloat(height)
            let rect = CGRect(
                x: (CGFloat(left) * scaleX).rounded(.down),
                y: (CGFloat(top) * scaleY).rounded(.down),
                width: (CGFloat(right - left + 1) * scaleX).rounded(.up),
                height: (CGFloat(bottom - top + 1) * scaleY).rounded(.up)
            )
            let bounds = CGRect(x: 0, y: 0, width: originalWidth, height: originalHeight)
            let clamped = rect.intersection(bounds)
            guard clamped != bounds, clamped.width > 4, clamped.height > 4 else { return nil }
            return clamped
        }
    }
}
