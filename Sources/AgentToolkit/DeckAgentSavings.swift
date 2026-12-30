import Foundation

/// Byte savings of a prepared Agent Toolkit derivative batch, surfaced in
/// the Capture Deck batch bar while Agent Mode is on. Tracks the batch's
/// captures so a savings pill never outlives the cards it described.
struct DeckAgentSavings: Equatable, Sendable {
    let urls: [URL]
    let originalBytes: Int
    let compactBytes: Int

    /// `"9 KB · -99%"`: the compact batch size, then the saved share of the
    /// originals. Sizes render as crisp whole units above 1 KB.
    var summary: String? {
        guard originalBytes > 0 else { return nil }
        let size = Self.compactSizeText(compactBytes)
        guard let savedShare, savedShare != 0 else { return size }
        return "\(size) · \(savedShare < 0 ? "+" : "-")\(abs(savedShare))%"
    }

    /// Spoken form for the savings pill's accessibility label.
    var accessibilitySummary: String? {
        guard originalBytes > 0 else { return nil }
        let compact = Self.compactSizeText(compactBytes)
        guard let savedShare, savedShare != 0 else {
            return "Compact copy \(compact), about the same size as the originals."
        }
        let direction = savedShare > 0 ? "smaller" : "larger"
        return "Compact copy \(compact), \(abs(savedShare)) percent \(direction) than the originals."
    }

    /// Percentage of the originals the compact batch saved, rounded to a
    /// whole number. Negative when the compact batch grew.
    private var savedShare: Int? {
        guard originalBytes > 0 else { return nil }
        return Int(((Double(originalBytes - compactBytes)) / Double(originalBytes) * 100).rounded())
    }

    /// Whole binary units: `"512 B"`, `"9 KB"`, `"2.4 MB"`, `"15 MB"`.
    static func compactSizeText(_ bytes: Int) -> String {
        let kb = 1024
        guard bytes >= kb else { return "\(bytes) B" }
        guard bytes < kb * kb else {
            let megabytes = Double(bytes) / Double(kb * kb)
            let pattern = megabytes < 10 ? "%.1f MB" : "%.0f MB"
            return String(format: pattern, megabytes)
        }
        return "\(Int((Double(bytes) / Double(kb)).rounded())) KB"
    }
}
