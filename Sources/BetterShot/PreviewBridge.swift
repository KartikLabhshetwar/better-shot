import AppKit

/// Bridges BetterShot's preview-stack call sites onto the Capture Deck.
/// Collapsing hides the deck under the editor, and the stack
/// bookkeeping the editor expects (apply, dismiss) needs no counterpart here.
final class ScreenshotPreviewStack {
    static let shared = ScreenshotPreviewStack()

    func collapse() {
        PreviewOverlay.shared.hideForEditor()
    }

    func expand() {
        PreviewOverlay.shared.restoreAfterEditor()
    }

    @discardableResult
    func applyAnnotation(originalURL: URL, historyURL: URL) -> Bool {
        true
    }

    func dismissRecordingSession(_ directoryURL: URL) {}
}

/// Layout constant from BetterShot's preview peek pill; the editors reserve
/// bottom clearance against it even though BetterShot has no floating pill.
enum PreviewPeekTab {
    static let pillHeight: CGFloat = 42
}

final class PreviewPanelPresenter {
    static let shared = PreviewPanelPresenter()

    var onAnnotate: ((URL) -> Void)?
    var onEditVideo: ((URL) -> Void)?

    func show(displayID: CGDirectDisplayID?) {}

    func openEditor(for url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "mov" || ext == "mp4" {
            onEditVideo?(url)
        } else {
            onAnnotate?(url)
        }
    }
}
