import UIKit

/// Extracts one vibrant, readable accent color from album artwork.
/// Analysis runs on a small downsampled bitmap and ignores grayscale pixels.
enum ArtworkColorExtractor {
    private static let analysisMaxSide = 64
    private static let hueBinCount = 36

    /// Returns a legible accent color for dark glass, or nil when the image
    /// has no usable saturated color.
    static func accentColor(from image: UIImage?) -> UIColor? {
        guard let image, let pixels = rgbaPixels(from: image) else { return nil }
        let width = pixels.width
        let height = pixels.height
        let bytes = pixels.bytes
        let bytesPerRow = pixels.bytesPerRow

        var binWeight = [Double](repeating: 0, count: hueBinCount)
        var binR = [Double](repeating: 0, count: hueBinCount)
        var binG = [Double](repeating: 0, count: hueBinCount)
        var binB = [Double](repeating: 0, count: hueBinCount)

        for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                let i = rowStart + x * 4
                let alpha = Int(bytes[i + 3])
                guard alpha >= 128 else { continue }

                let r = Double(bytes[i]) / 255.0
                let g = Double(bytes[i + 1]) / 255.0
                let b = Double(bytes[i + 2]) / 255.0
                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                let delta = maxC - minC
                let brightness = maxC

                // Ignore pure black, near-white, and muddy gray pixels.
                guard brightness >= 0.10, delta >= 0.035 else { continue }
                let saturation = delta / brightness
                guard saturation >= 0.18 else { continue }
                if brightness >= 0.96 && saturation < 0.35 { continue }

                // Saturated, visible pixels carry the most weight.
                let weight = pow(saturation, 1.4) * (0.25 + 0.75 * brightness)
                guard weight > 0.0001 else { continue }

                let rawHue: Double
                if maxC == r {
                    rawHue = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
                } else if maxC == g {
                    rawHue = (b - r) / delta + 2.0
                } else {
                    rawHue = (r - g) / delta + 4.0
                }
                var hue = rawHue / 6.0
                if hue < 0 { hue += 1 }
                let bin = min(hueBinCount - 1, max(0, Int(hue * Double(hueBinCount))))
                binWeight[bin] += weight
                binR[bin] += r * weight
                binG[bin] += g * weight
                binB[bin] += b * weight
            }
        }

        // Smooth adjacent hue bins so a color that sits on a bin edge stays together.
        var bestBin = 0
        var bestScore = 0.0
        for i in 0..<hueBinCount {
            let previous = binWeight[(i - 1 + hueBinCount) % hueBinCount]
            let next = binWeight[(i + 1) % hueBinCount]
            let score = binWeight[i] + 0.35 * (previous + next)
            if score > bestScore {
                bestScore = score
                bestBin = i
            }
        }
        let winningWeight = binWeight[bestBin]
        guard bestScore > 0.0001, winningWeight > 0.0001 else { return nil }

        let red = binR[bestBin] / winningWeight
        let green = binG[bestBin] / winningWeight
        let blue = binB[bestBin] / winningWeight
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        let average = UIColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: 1)
        guard average.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return nil
        }
        guard hue.isFinite, saturation > 0.05, brightness > 0.05 else { return nil }

        // Lift dark or muted picks so they stay legible on dark Liquid Glass.
        var adjustedSaturation = saturation
        var adjustedBrightness = brightness
        if brightness < 0.50 {
            adjustedSaturation = min(1.0, max(saturation, 0.50) * 1.12)
            adjustedBrightness = brightness + (0.80 - brightness) * 0.85
        } else if brightness < 0.78 {
            adjustedSaturation = min(1.0, saturation * 1.08)
            adjustedBrightness = brightness + (0.78 - brightness) * 0.60
        }
        adjustedBrightness = min(1.0, adjustedBrightness)
        return UIColor(hue: hue, saturation: adjustedSaturation, brightness: adjustedBrightness, alpha: 1)
    }

    private struct PixelBuffer {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let bytes: [UInt8]
    }

    private static func rgbaPixels(from image: UIImage) -> PixelBuffer? {
        let sourceSize = image.size
        guard sourceSize.width > 0, sourceSize.height > 0 else { return nil }
        let scale = min(
            CGFloat(analysisMaxSide) / sourceSize.width,
            CGFloat(analysisMaxSide) / sourceSize.height,
            1
        )
        let width = max(1, Int((sourceSize.width * scale).rounded()))
        let height = max(1, Int((sourceSize.height * scale).rounded()))

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let small = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        guard let cgImage = small.cgImage else { return nil }

        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let rendered: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        return PixelBuffer(width: width, height: height, bytesPerRow: bytesPerRow, bytes: bytes)
    }
}
