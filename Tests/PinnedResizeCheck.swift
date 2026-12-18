import AppKit
import SwiftUI

private final class DragPanel: NSPanel {
    var dragEvent: NSEvent?

    override func performDrag(with event: NSEvent) {
        dragEvent = event
    }
}

@main
enum PinnedResizeCheck {
    static func main() {
        _ = NSApplication.shared
        let size = CGSize(width: 320, height: 180)
        let panel = DragPanel(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                              backing: .buffered, defer: false)
        var resized: CGSize?
        let host = NSHostingView(rootView: PinnedScreenshotView(
            media: .image(NSImage(size: size)), originalDisplaySize: size,
            onClose: {}, onResize: { resized = $0 }
        ))
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: center, modifierFlags: [],
                                      timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                      eventNumber: 1, clickCount: 1, pressure: 1)!
        guard let target = host.hitTest(center) else { fatalError("missing pinned image input view") }
        precondition(target.acceptsFirstMouse(for: down), "inactive pins must respond on the first press")
        target.mouseDown(with: down)
        precondition(panel.dragEvent === down, "pressing the pinned image must start a window drag")

        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                            wheel1: 1, wheel2: 0, wheel3: 0)!
        target.scrollWheel(with: NSEvent(cgEvent: wheel)!)
        precondition((resized?.width ?? 0) > size.width, "the drag surface must also forward scroll zoom")

        let start = CGRect(x: 300, y: 500, width: 400, height: 250)

        let zoomedIn = PinnedScreenshotController.anchoredFrame(start, resizedTo: CGSize(width: 600, height: 375))
        precondition(zoomedIn.maxY == start.maxY, "zooming in must keep the top edge put, not push the window up")
        precondition(zoomedIn.minX == start.minX, "the left edge stays put too")
        precondition(zoomedIn.size == CGSize(width: 600, height: 375), "the requested size must be applied")

        let zoomedOut = PinnedScreenshotController.anchoredFrame(start, resizedTo: CGSize(width: 200, height: 125))
        precondition(zoomedOut.maxY == start.maxY, "zooming out must keep the top edge put, not drop the window down")
        precondition(zoomedOut.minX == start.minX, "the left edge stays put on the way out too")

        precondition(
            PinnedScreenshotController.anchoredFrame(start, resizedTo: start.size) == start,
            "a no-op zoom must not move the window at all"
        )

        var walked = start
        for _ in 0..<40 {
            walked = PinnedScreenshotController.anchoredFrame(walked, resizedTo: CGSize(width: walked.width * 1.05, height: walked.height * 1.05))
        }
        for _ in 0..<40 {
            walked = PinnedScreenshotController.anchoredFrame(walked, resizedTo: CGSize(width: walked.width / 1.05, height: walked.height / 1.05))
        }
        precondition(abs(walked.maxY - start.maxY) < 0.001, "scrolling in and back out must leave the window where it started, not drifting off screen")

        let onScreenTop = CGRect(x: 0, y: 0, width: 400, height: 250)
        let grown = PinnedScreenshotController.anchoredFrame(onScreenTop, resizedTo: CGSize(width: 800, height: 500))
        precondition(grown.origin.y == -250, "growing from the origin extends downward, which is what anchoring the top means")

        print("PinnedResizeCheck: scroll-zoom pins the pinned window by its top-left corner")
    }
}
