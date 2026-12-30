import Foundation

struct DeckLayoutPlan {
    let panelHeight: CGFloat
    let scrolls: Bool

    init(contentHeight: CGFloat, availableHeight: CGFloat) {
        panelHeight = min(max(0, contentHeight), max(0, availableHeight))
        scrolls = contentHeight > panelHeight
    }
}
