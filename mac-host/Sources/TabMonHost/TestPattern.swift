import CoreVideo
import Foundation

/// Synthetic NV12 frames (moving bright bar over a gradient with fine stripes) used by the encoder
/// self-test and by `--test-pattern`. No screen content is involved.
enum TestPattern {
    /// Pre-renders `count` frames so playback costs nothing per frame.
    static func makePool(width: Int, height: Int, count: Int) -> [CVPixelBuffer] {
        (0..<count).compactMap { makeFrame(width: width, height: height, index: $0, count: count) }
    }

    static func makeFrame(width: Int, height: Int, index: Int, count: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let barX = index * width / max(count, 1)
        for y in 0..<height {
            let row = luma + y * lumaStride
            for x in 0..<width {
                var value = 16 + (x + y) * 200 / (width + height)
                if abs(x - barX) < 40 { value = 235 }
                if y % 16 < 2 && x % 7 == 0 { value = 40 }
                row[x] = UInt8(value)
            }
        }
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<(height / 2) { memset(chroma + y * chromaStride, 128, width) }
        return buffer
    }
}
