import Foundation

@main
struct DeckSelectionCheck {
    static func main() {
        let deck = ["one", "two", "three", "four"].map { URL(fileURLWithPath: $0) }
        var selection = DeckSelection()
        precondition(selection.batch(in: deck) == deck)
        selection.toggle(deck[2])
        selection.toggle(deck[0])
        precondition(selection.batch(in: deck) == [deck[2], deck[0]])
        selection.extend(to: deck[3], in: deck)
        precondition(selection.ordered == [deck[2], deck[0], deck[1], deck[3]])
        selection.toggle(deck[1])
        let retained = Array(deck.dropFirst())
        selection.prune(to: retained)
        precondition(selection.ordered == [deck[2], deck[3]])
        selection.clear()
        precondition(selection.batch(in: retained) == retained)
        print("Ordered toggles, ranges, pruning, and all-card fallback verified.")
    }
}
