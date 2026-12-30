import Foundation

struct DeckSelection {
    private(set) var ordered: [URL] = []
    private var anchor: URL?

    mutating func toggle(_ card: URL) {
        if let index = ordered.firstIndex(of: card) {
            ordered.remove(at: index)
            if anchor == card { anchor = ordered.last }
        } else {
            ordered.append(card)
            anchor = card
        }
    }

    mutating func extend(to card: URL, in deck: [URL]) {
        guard let end = deck.firstIndex(of: card) else { return }
        guard let anchor, let start = deck.firstIndex(of: anchor) else {
            if !ordered.contains(card) { toggle(card) }
            return
        }
        let indices = stride(from: start, through: end, by: start <= end ? 1 : -1)
        for index in indices where !ordered.contains(deck[index]) {
            ordered.append(deck[index])
        }
    }

    mutating func prune(to deck: [URL]) {
        ordered.removeAll { !deck.contains($0) }
        if let anchor, !deck.contains(anchor) { self.anchor = ordered.last }
    }

    mutating func clear() {
        ordered.removeAll()
        anchor = nil
    }

    func batch(in deck: [URL]) -> [URL] {
        let selected = ordered.filter { deck.contains($0) }
        return selected.isEmpty ? deck : selected
    }
}
