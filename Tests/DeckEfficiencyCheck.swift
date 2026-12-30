import CoreGraphics
import Foundation

@main
struct DeckEfficiencyCheck {
    static func main() {
        let settler = ScrollFrameSettler()
        // The first frame has no predecessor to repeat.
        precondition(!settler.isRepeat(pixels(stride: 256, padding: 0, changedPixel: false)))
        // Equal content under different row padding still settles.
        precondition(settler.isRepeat(pixels(stride: 272, padding: 127, changedPixel: false)))
        // A change between the sparse sample points is caught by the full row comparison.
        precondition(!settler.isRepeat(pixels(stride: 272, padding: 127, changedPixel: true)))
        // The identical changed frame repeats immediately after itself.
        precondition(settler.isRepeat(pixels(stride: 272, padding: 127, changedPixel: true)))
        // The original content differs from the changed frame.
        precondition(!settler.isRepeat(pixels(stride: 256, padding: 0, changedPixel: false)))
        // New dimensions reset the scratch instead of matching.
        precondition(!settler.isRepeat(pixels(width: 48, height: 24, stride: 192, padding: 9, changedPixel: false)))
        precondition(settler.isRepeat(pixels(width: 48, height: 24, stride: 200, padding: 200, changedPixel: false)))
        print("Settle decisions reuse two scratch buffers: dimensions, sparse signatures, then full stride-aware rows.")
    }

    static func pixels(width: Int = 64, height: Int = 32, stride: Int, padding: UInt8,
                       changedPixel: Bool) -> CGImage {
        var data = Data(repeating: padding, count: stride * height)
        for row in 0..<height {
            data.replaceSubrange(row * stride..<(row * stride + width * 4), with: repeatElement(UInt8(43), count: width * 4))
        }
        if changedPixel { data[stride + 16] = 44 }

        let provider = CGDataProvider(data: data as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
}
