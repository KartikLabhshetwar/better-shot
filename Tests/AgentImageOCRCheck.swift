import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

@main
struct AgentImageOCRCheck {
    @MainActor
    static func main() throws {
        let source = fixture(width: 480, height: 1680)

        // Generic target: JPEG/PNG only, tall capture tiles vertically at the budget.
        let compact = try AgentImageEncoder.encode(source, longEdge: 320, maximumParts: 2)
        precondition(compact.parts.count == 2 && compact.skippedParts > 0)
        precondition(compact.originalBytes == source.count && compact.compactBytes < source.count)
        for part in compact.parts {
            let image = CGImageSourceCreateWithData(part.bytes as CFData, nil)!
            let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil)! as NSDictionary
            precondition(properties[kCGImagePropertyPixelWidth] as? Int == 320)
            precondition(properties[kCGImagePropertyGPSDictionary] == nil)
            let exif = properties[kCGImagePropertyExifDictionary] as? NSDictionary
            precondition(exif?[kCGImagePropertyExifUserComment] == nil)
            let orientation = properties[kCGImagePropertyOrientation] as? Int
            precondition(orientation == nil || orientation == 1)
        }

        // A target that accepts WebP still yields valid parts of the same size.
        let modern = try AgentImageEncoder.encode(source, longEdge: 320,
                                                  target: .gemini, maximumParts: 2)
        precondition(modern.compactBytes < modern.originalBytes)
        precondition(modern.parts.allSatisfy { part in
            guard let image = CGImageSourceCreateWithData(part.bytes as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any] else {
                return false
            }
            return properties[kCGImagePropertyPixelWidth] as? Int == 320
        })

        // Smaller sources are never upscaled to the budget.
        let small = try AgentImageEncoder.encode(fixture(width: 200, height: 80), longEdge: 1568)
        precondition(small.parts.count == 1 && small.skippedParts == 0)
        let smallImage = CGImageSourceCreateWithData(small.parts[0].bytes as CFData, nil)!
        let smallProperties = CGImageSourceCopyPropertiesAtIndex(smallImage, 0, nil)! as NSDictionary
        precondition(smallProperties[kCGImagePropertyPixelWidth] as? Int == 200)

        let text = try AgentOCRRecognizer.recognize(source)
        precondition(text.contains("Capture Deck"), text)

        let board = NSPasteboard(name: .init("AgentImageOCRCheck-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let written = AgentCaptureBatch.write([.capture(.init(image: compact, text: text))], metadata: false,
                                              to: board, expecting: board.changeCount)
        precondition(written)
        precondition(board.pasteboardItems?.count == 3)
        let summary = board.pasteboardItems?.first?.string(forType: .string)
        precondition(summary?.contains("Capture Deck") == true)
        precondition(summary?.contains("Truncated:") == true)
        precondition(summary?.contains("Bytes:") == false)
        let partLabel = board.pasteboardItems?.dropFirst().first?.string(forType: .string)
        precondition(partLabel == "Capture 1, part 1 of 4")

        let verboseBoard = NSPasteboard(name: .init("AgentImageOCRCheck-\(UUID().uuidString)"))
        defer { verboseBoard.releaseGlobally() }
        precondition(AgentCaptureBatch.write([.capture(.init(image: compact, text: text))], metadata: true,
                                             to: verboseBoard, expecting: verboseBoard.changeCount))
        precondition(verboseBoard.pasteboardItems?.first?.string(forType: .string)?.contains("Bytes:") == true)

        print("Synthetic TIFF \(source.count) bytes → \(compact.compactBytes) bytes for two compact tiles; OCR, truncation reporting, part labels, and byte stats verified.")
    }

    private static func fixture(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let text = NSAttributedString(string: "Capture Deck", attributes: [
            .font: NSFont.systemFont(ofSize: 48),
            .foregroundColor: NSColor.black,
        ])
        context.textPosition = CGPoint(x: 32, y: height - 120)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)

        let bytes = NSMutableData()
        let destination = CGImageDestinationCreateWithData(bytes, UTType.tiff.identifier as CFString, 1, nil)!
        let metadata = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Synthetic fixture metadata"]]
        CGImageDestinationAddImage(destination, context.makeImage()!, metadata as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        return bytes as Data
    }
}
