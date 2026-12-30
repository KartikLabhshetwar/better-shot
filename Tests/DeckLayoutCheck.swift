@main
struct DeckLayoutCheck {
    static func main() {
        let overflow = DeckLayoutPlan(contentHeight: 970, availableHeight: 768)
        precondition(overflow.panelHeight == 768 && overflow.scrolls)
        let fits = DeckLayoutPlan(contentHeight: 370, availableHeight: 768)
        precondition(fits.panelHeight == 370 && !fits.scrolls)
        print("Overflow clamps to the visible screen height and requests scrolling.")
    }
}
