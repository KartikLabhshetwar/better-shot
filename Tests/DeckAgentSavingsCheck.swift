import Foundation

@main
struct DeckAgentSavingsCheck {
    static func main() {
        let urls = [
            URL(fileURLWithPath: "/tmp/bettershot-dd/one.png"),
            URL(fileURLWithPath: "/tmp/bettershot-dd/two.png")
        ]

        // The reference deck pill: a ~1 MB batch compacted to single-digit KBs.
        let compact = DeckAgentSavings(urls: urls, originalBytes: 1_048_576, compactBytes: 9_216)
        precondition(compact.summary == "9 KB · -99%",
                     "expected '9 KB · -99%', got \(compact.summary ?? "nil")")

        // Sub-kilobyte batches stay in bytes.
        let tiny = DeckAgentSavings(urls: urls, originalBytes: 1_024, compactBytes: 512)
        precondition(tiny.summary == "512 B · -50%", "got \(tiny.summary ?? "nil")")

        // Whole-number rounding of the saved share.
        let odd = DeckAgentSavings(urls: urls, originalBytes: 3, compactBytes: 1)
        precondition(odd.summary == "1 B · -67%", "got \(odd.summary ?? "nil")")

        // No savings to report drops the share and keeps the size.
        let same = DeckAgentSavings(urls: urls, originalBytes: 9_216, compactBytes: 9_216)
        precondition(same.summary == "9 KB", "got \(same.summary ?? "nil")")
        precondition(same.accessibilitySummary?.contains("same size") == true,
                     "got \(same.accessibilitySummary ?? "nil")")

        // A batch that grew reports an honest plus.
        let grew = DeckAgentSavings(urls: urls, originalBytes: 9_216, compactBytes: 18_432)
        precondition(grew.summary == "18 KB · +100%", "got \(grew.summary ?? "nil")")
        precondition(grew.accessibilitySummary?.contains("larger") == true,
                     "got \(grew.accessibilitySummary ?? "nil")")

        // Spoken form reads the share out loud for VoiceOver.
        precondition(compact.accessibilitySummary?.contains("99 percent smaller") == true,
                     "got \(compact.accessibilitySummary ?? "nil")")

        // Degenerate batches never surface a pill.
        let empty = DeckAgentSavings(urls: urls, originalBytes: 0, compactBytes: 0)
        precondition(empty.summary == nil && empty.accessibilitySummary == nil)

        // Size units switch to megabytes above 1 MB, one decimal under ten.
        precondition(DeckAgentSavings.compactSizeText(512) == "512 B")
        precondition(DeckAgentSavings.compactSizeText(1_024) == "1 KB")
        precondition(DeckAgentSavings.compactSizeText(1_536) == "2 KB")
        precondition(DeckAgentSavings.compactSizeText(2_500_000) == "2.4 MB")
        precondition(DeckAgentSavings.compactSizeText(15_728_640) == "15 MB")

        // The pill's data identifies the batch it described.
        precondition(compact == DeckAgentSavings(urls: urls, originalBytes: 1_048_576, compactBytes: 9_216))

        print("Agent savings pill: crisp sizes, whole-share percents, growth honesty, and spoken labels verified.")
    }
}
