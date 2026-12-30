import AppKit
import UniformTypeIdentifiers

extension ShortcutService {
    func performGlobal(_ action: Action) async {
        guard !isRecordingShortcut else { return }
        let screen = ActiveDisplayResolver.activeScreen(preferPointer: true)
        let manager = ScreenRecordingManager.shared
        switch action {
        case .region, .fullscreen, .window, .ocr, .ocrSingleLine, .colorPicker,
             .timedRegion, .regionCopy, .regionSave, .regionEdit, .regionPin, .scrollCapture:
            await CaptureOrchestrator.shared.performCapture(action, on: screen)
        case .previousRegion:
            if AppPreferences.lastRegionRect != nil {
                await CaptureOrchestrator.shared.captureLastRegion(on: screen)
            } else {
                ToastWindow.shared.show(isError: true, title: "No previous region", message: "Select an area with BetterShot’s adjustable selector first.", systemIcon: "rectangle.dashed", on: screen)
            }
        case .recording, .recordingOptions:
            RecordingBarPresenter.shared.showPicker(recordingOptions: action == .recordingOptions)
        case .recordArea:
            guard !manager.isActive else { return }
            await RecordingBarPresenter.shared.hidePickerForCapture()
            RecordingCaptureEntry.recordArea()
        case .stopRecording:
            guard manager.state == .recording || manager.state == .paused else { return }
            manager.stopRecording()
        case .pauseRecording:
            if manager.state == .paused { manager.resumeRecording() }
            else if manager.state == .recording { manager.pauseRecording() }
        case .restartRecording, .discardRecording:
            RecordingBarPresenter.shared.confirmRecordingAction(action)
        case .mediaGallery:
            MediaGalleryWindowController.shared.open(on: screen)
        case .openSettings:
            SettingsWindowController.shared.open(on: screen)
        case .restoreLastCapture, .pinLastCapture, .editClipboard:
            if action == .editClipboard {
                do {
                    if let url = try ClipboardImage.fileURL(fileName: {
                        ScreenshotFileNaming.currentFileName(extension: $0)
                    }) {
                        PreviewPanelPresenter.shared.openEditor(for: url)
                        return
                    }
                } catch {
                    ToastWindow.shared.show(isError: true, title: "Couldn’t open clipboard image",
                        message: "The image is still on the clipboard. Check disk space and try again.",
                        systemIcon: "exclamationmark.triangle", on: screen)
                    return
                }
            }
            let latest = CaptureOrchestrator.shared.lastCaptureURL
            let url = latest.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                ?? HistoryStore.shared.records.first.map { HistoryStore.shared.displayURLForRecord($0) }
            guard let url, FileManager.default.fileExists(atPath: url.path) else {
                let message = action == .editClipboard
                    ? "Copy an image or take a screenshot first."
                    : "Take a screenshot or open Media Gallery to find a saved capture."
                ToastWindow.shared.show(isError: true, title: "No capture available", message: message, systemIcon: "photo", on: screen)
                return
            }
            if action == .pinLastCapture {
                let retainedURL = DeckStaging.retain(url)
                guard !DeckStaging.isStaged(retainedURL) else {
                    ToastWindow.shared.show(isError: true, title: "Couldn’t prepare capture",
                        message: "The screenshot is still available. Check disk space and try again.",
                        systemIcon: "exclamationmark.triangle", on: screen)
                    return
                }
                PinnedScreenshotController.shared.pin(url: retainedURL, on: screen)
            } else if action == .editClipboard {
                PreviewPanelPresenter.shared.openEditor(for: url)
            } else {
                PreviewOverlay.shared.show(url: url, on: screen, automaticallyDismiss: false)
            }
        case .unpinAll:
            PinnedScreenshotController.shared.unpinAll()
        case .openImage:
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = true
            panel.message = "Choose images to annotate in BetterShot."
            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK {
                panel.urls.forEach { PreviewPanelPresenter.shared.openEditor(for: $0) }
            }
        case .togglePreviews:
            PreviewOverlay.shared.toggleVisibility()
        case .savePreviews:
            PreviewOverlay.shared.saveAll()
        case .copyPreviews:
            await PreviewOverlay.shared.copyBatch(paste: false)
        case .pastePreviews:
            if UserDefaults.standard.bool(forKey: AgentToolkitSettings.enabledKey) {
                await PreviewOverlay.shared.copyForLLM()
            } else {
                await PreviewOverlay.shared.copyBatch(paste: true)
            }
        case .closePreviews:
            let overlay = PreviewOverlay.shared
            if overlay.hasStagedItems {
                let alert = NSAlert()
                alert.messageText = "Close all captures in the deck?"
                alert.informativeText = "Unsaved captures in the deck will be discarded. Saved files are kept."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Discard Unsaved Captures")
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            overlay.clearAll()
        default: break // Editor actions are dispatched only by their own window.
        }
    }
}
