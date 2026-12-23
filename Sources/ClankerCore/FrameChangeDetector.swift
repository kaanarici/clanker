import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

public enum FrameChangeDetector {
    public static func fingerprint(syntheticLabel: String, revision: UInt64) -> (lumaGrid: [UInt8], cropHash: UInt64) {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in syntheticLabel.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        hash ^= revision
        hash = hash &* 1_099_511_628_211
        var grid = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            grid[i] = UInt8((hash &>> UInt64(i % 48)) & 0xFF)
        }
        return (grid, hash)
    }

    public static func encodeJPEG(
        cgImage: CGImage,
        normalizedCrop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        maxSide: Int = 1024,
        quality: Double = 0.78
    ) -> Data? {
        let clampedX = max(0.0, min(1.0, normalizedCrop.origin.x))
        let clampedY = max(0.0, min(1.0, normalizedCrop.origin.y))
        let clampedW = max(0.01, min(1.0 - clampedX, normalizedCrop.size.width))
        let clampedH = max(0.01, min(1.0 - clampedY, normalizedCrop.size.height))

        let cropped: CGImage
        let isFullFrame = clampedX <= 0.0001 && clampedY <= 0.0001 && clampedW >= 0.9999 && clampedH >= 0.9999
        if isFullFrame {
            cropped = cgImage
        } else {
            let imgW = CGFloat(cgImage.width)
            let imgH = CGFloat(cgImage.height)
            let cropPx = CGRect(
                x: floor(clampedX * imgW),
                y: floor(clampedY * imgH),
                width: max(1, ceil(clampedW * imgW)),
                height: max(1, ceil(clampedH * imgH))
            ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
            guard let sub = cgImage.cropping(to: cropPx) else { return nil }
            cropped = sub
        }

        let targetImage: CGImage
        let longest = max(cropped.width, cropped.height)
        if longest > maxSide && maxSide > 0 {
            let scale = CGFloat(maxSide) / CGFloat(longest)
            let outW = max(1, Int(CGFloat(cropped.width) * scale))
            let outH = max(1, Int(CGFloat(cropped.height) * scale))
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: outW, height: outH))
                targetImage = ctx.makeImage() ?? cropped
            } else {
                targetImage = cropped
            }
        } else {
            targetImage = cropped
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Computes a downsampled grayscale luma grid directly from a `32BGRA` `CVPixelBuffer` using
    /// Accelerate (`vImageScale_ARGB8888`) with zero JPEG decode or `CGImage` conversion.
    public static func lumaGrid(
        from pixelBuffer: CVPixelBuffer,
        columns: Int,
        rows: Int,
        normalizedRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    ) -> [UInt8]? {
        guard columns > 0, rows > 0 else { return nil }
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard pixelFormat == kCVPixelFormatType_32BGRA else { return nil }

        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let clampedX = max(0.0, min(1.0, normalizedRect.origin.x))
        let clampedY = max(0.0, min(1.0, normalizedRect.origin.y))
        let clampedW = max(0.001, min(1.0 - clampedX, normalizedRect.size.width))
        let clampedH = max(0.001, min(1.0 - clampedY, normalizedRect.size.height))

        let x0 = min(width - 1, max(0, Int(floor(clampedX * Double(width)))))
        let y0 = min(height - 1, max(0, Int(floor(clampedY * Double(height)))))
        let cropW = max(1, min(width - x0, Int(ceil(clampedW * Double(width)))))
        let cropH = max(1, min(height - y0, Int(ceil(clampedH * Double(height)))))

        let srcPtr = baseAddress.advanced(by: y0 * bytesPerRow + x0 * 4)
        var srcBuffer = vImage_Buffer(
            data: srcPtr,
            height: vImagePixelCount(cropH),
            width: vImagePixelCount(cropW),
            rowBytes: bytesPerRow
        )

        let cellCount = columns * rows
        var scaledBGRA = [UInt8](repeating: 0, count: cellCount * 4)
        let scaleErr: vImage_Error = scaledBGRA.withUnsafeMutableBytes { dstBytes in
            guard let dstPtr = dstBytes.baseAddress else { return kvImageNullPointerArgument }
            var dstBuffer = vImage_Buffer(
                data: dstPtr,
                height: vImagePixelCount(rows),
                width: vImagePixelCount(columns),
                rowBytes: columns * 4
            )
            return vImageScale_ARGB8888(&srcBuffer, &dstBuffer, nil, vImage_Flags(kvImageNoFlags))
        }
        guard scaleErr == kvImageNoError else { return nil }

        var luma = [UInt8](repeating: 0, count: cellCount)
        for i in 0..<cellCount {
            let off = i * 4
            let b = Int(scaledBGRA[off])
            let g = Int(scaledBGRA[off + 1])
            let r = Int(scaledBGRA[off + 2])
            luma[i] = UInt8((29 * b + 150 * g + 77 * r + 128) >> 8)
        }
        return luma
    }

    /// Computes a downsampled grayscale luma grid from a `CGImage` (used on one-shot capture fallback).
    public static func lumaGrid(from cgImage: CGImage, columns: Int, rows: Int) -> [UInt8]? {
        guard columns > 0, rows > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil,
            width: columns,
            height: rows,
            bitsPerComponent: 8,
            bytesPerRow: columns,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        guard let data = ctx.data else { return nil }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: columns * rows))
    }

    /// Copies a `32BGRA` `CVPixelBuffer` into an owned `CGImage` backed by plain memory so the caller
    /// and snapshot cache never pin `SCStream`'s `IOSurface` pool buffers.
    public static func copyOwnedCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }

        let totalBytes = bytesPerRow * height
        let copiedData = Data(bytes: baseAddress, count: totalBytes)
        guard let provider = CGDataProvider(data: copiedData as CFData) else { return nil }

        let colorSpace = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue()
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Creates a small solid/patterned CGImage for tests and scripts/NavRealAppCheck.swift.
    public static func makeSyntheticCGImage(width: Int = 320, height: Int = 200, seed: UInt8 = 42) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                pixels[idx] = UInt8((x + Int(seed)) & 0xFF)
                pixels[idx + 1] = UInt8((y + Int(seed)) & 0xFF)
                pixels[idx + 2] = UInt8(((x ^ y) + Int(seed)) & 0xFF)
                pixels[idx + 3] = 255
            }
        }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
