import CoreGraphics
import Foundation
import Vision

/// On-device text for Agent Toolkit captures. Recognition runs on the raw
/// capture before any lossy encoding, keeps barcodes, and drops lines that
/// repeat at the same global coordinates, which is where stitched scroll
/// overlap recognizes the same line twice. The plain Capture Text feature
/// keeps its separate Live Text path; this never replaces it.
enum AgentOCRRecognizer {
    nonisolated static func recognize(_ bytes: Data) throws -> String {
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = true
        let barcodes = VNDetectBarcodesRequest()
        try VNImageRequestHandler(data: bytes, options: [:]).perform([text, barcodes])

        struct Line: Sendable {
            let string: String
            let midY: CGFloat
            let minX: CGFloat
        }
        let lines = (text.results ?? []).compactMap { observation -> Line? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return Line(string: candidate.string,
                        midY: observation.boundingBox.midY,
                        minX: observation.boundingBox.minX)
        }.sorted { lhs, rhs in
            if abs(lhs.midY - rhs.midY) > 0.01 { return lhs.midY > rhs.midY }
            return lhs.minX < rhs.minX
        }

        // Overlap dedup: an identical string at effectively the same position
        // is one line seen twice, while repeated text at different positions
        // (list rows, table headers) is kept in full.
        var accepted: [Line] = []
        accepted.reserveCapacity(lines.count)
        for line in lines {
            let duplicate = accepted.contains { previous in
                previous.string == line.string
                    && abs(previous.midY - line.midY) < 0.02
                    && abs(previous.minX - line.minX) < 0.02
            }
            if !duplicate { accepted.append(line) }
        }

        let codes = Set((barcodes.results ?? []).compactMap(\.payloadStringValue)).sorted()
        return (accepted.map(\.string) + codes.map { "Barcode: \($0)" }).joined(separator: "\n")
    }
}
