// Scroll settlement comparison adapted from MacShot (GPLv3).
// See Resources/Licenses/MacShot.txt.
import CoreGraphics
import Foundation

/// Decides whether two consecutive scroll frames show identical content
/// without allocating per attempt. Each frame is drawn into one of two
/// reused scratch contexts, so settling never builds a TIFF representation
/// or copies the full frame. Dimensions are compared first, a sparse row
/// signature rejects moving content quickly, and only matching signatures
/// run the full stride-aware row comparison.
///
/// Instances are not thread-safe; the scroll capture queue serializes them.
final class ScrollFrameSettler: @unchecked Sendable {
    private final class Scratch {
        let context: CGContext
        var signature: UInt64 = 0

        init?(width: Int, height: Int) {
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            context.interpolationQuality = .none
            self.context = context
        }

        /// Clears, redraws, and re-signs the scratch for `frame`, which must
        /// match the context's pixel size. The clear makes the draw a replace:
        /// differing transparency can never inherit the previous frame's pixels.
        func update(with frame: CGImage) {
            let bounds = CGRect(x: 0, y: 0, width: context.width, height: context.height)
            context.clear(bounds)
            context.draw(frame, in: bounds)
            signature = ScrollFrameSettler.rowSignature(of: context)
        }
    }

    private static let prime: UInt64 = 0x100000001b3

    private var scratches: [Int: Scratch] = [:]
    private var activeSlot = -1
    private var width = 0
    private var height = 0

    /// Draws `frame` into the reused scratch and reports whether it repeats
    /// the frame drawn immediately before it.
    func isRepeat(_ frame: CGImage) -> Bool {
        guard frame.width > 0, frame.height > 0 else { return false }
        if frame.width != width || frame.height != height {
            width = frame.width
            height = frame.height
            scratches.removeAll()
            activeSlot = -1
        }

        let slot = activeSlot == 0 ? 1 : 0
        if scratches[slot] == nil {
            guard let scratch = Scratch(width: width, height: height) else {
                width = 0
                height = 0
                scratches.removeAll()
                activeSlot = -1
                return false
            }
            scratches[slot] = scratch
        }
        guard let scratch = scratches[slot] else { return false }
        scratch.update(with: frame)

        var repeats = false
        if let previous = scratches[activeSlot] {
            repeats = previous.signature == scratch.signature
                && Self.equalPixels(previous.context, scratch.context, rowBytes: width * 4)
        }
        activeSlot = slot
        return repeats
    }

    /// FNV-1a over up to 64 evenly spaced bytes in every 16th row: cheap
    /// enough to run per attempt, and a mismatch always means different pixels.
    private static func rowSignature(of context: CGContext) -> UInt64 {
        guard let base = context.data else { return 0 }
        let rowBytes = context.width * 4
        var hash: UInt64 = 0xcbf29ce484222325
        for row in stride(from: 0, to: context.height, by: max(1, context.height / 16)) {
            let rowBase = base.advanced(by: row * context.bytesPerRow)
            if rowBytes <= 512 {
                for byte in 0..<rowBytes {
                    hash = (hash ^ UInt64(rowBase.load(fromByteOffset: byte, as: UInt8.self))) &* prime
                }
            } else {
                let step = rowBytes / 64
                for index in 0..<64 {
                    hash = (hash ^ UInt64(rowBase.load(fromByteOffset: index * step, as: UInt8.self))) &* prime
                }
            }
        }
        return hash
    }

    /// Full row-by-row comparison that honors each buffer's own row stride;
    /// it only runs after the sparse signatures matched.
    private static func equalPixels(_ lhs: CGContext, _ rhs: CGContext, rowBytes: Int) -> Bool {
        guard let first = lhs.data, let second = rhs.data,
              lhs.width == rhs.width, lhs.height == rhs.height else { return false }
        if lhs.bytesPerRow == rowBytes, rhs.bytesPerRow == rowBytes {
            return memcmp(first, second, rowBytes * lhs.height) == 0
        }
        for row in 0..<lhs.height {
            if memcmp(first.advanced(by: row * lhs.bytesPerRow),
                      second.advanced(by: row * rhs.bytesPerRow), rowBytes) != 0 {
                return false
            }
        }
        return true
    }
}
