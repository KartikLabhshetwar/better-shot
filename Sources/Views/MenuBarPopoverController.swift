import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class MenuBarPopoverController: NSObject {
    static let shared = MenuBarPopoverController()

    private var statusItem: NSStatusItem?
    private var panel: NSPanel?
    private(set) var isOpen = false
    private var eventMonitor: Any?
    private var localEventMonitor: Any?
    private var isObservingRecording = false
    private var isShowingRecording = false

    var originScreen: NSScreen? {
        statusItem?.button?.window?.screen
    }

    private override init() { super.init() }

    func setup() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = item.button {
            button.image = NSImage(named: "MenuBarIcon")
            button.image?.isTemplate = true
            button.setAccessibilityLabel("BetterShot")
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        if let window = item.button?.window {
            window.registerForDraggedTypes([.fileURL])
            window.delegate = self
        }

        statusItem = item
    }

    func setVisible(_ visible: Bool) {
        observeRecording()
        if visible { setup() }
        else { closePopover() }
        statusItem?.isVisible = visible || isShowingRecording
    }

    // MARK: - Recording stop control

    /// While a recording runs the status item turns into a red stop button
    /// with the elapsed time, even if the menu bar icon is switched off, so a
    /// recording can always be stopped when the floating bar is out of sight.
    private func observeRecording() {
        guard !isObservingRecording else { return }
        isObservingRecording = true
        trackRecording()
    }

    private func trackRecording() {
        withObservationTracking {
            _ = ScreenRecordingManager.shared.state
            _ = ScreenRecordingManager.shared.elapsedTime
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.applyRecordingState()
                self?.trackRecording()
            }
        }
    }

    private func applyRecordingState() {
        let manager = ScreenRecordingManager.shared
        guard manager.state == .recording || manager.state == .paused else {
            if isShowingRecording { restoreIdleStatusItem() }
            return
        }

        setup()
        guard let item = statusItem, let button = item.button else { return }
        if !isShowingRecording {
            closePopover()
            isShowingRecording = true
            item.isVisible = true
            item.length = NSStatusItem.variableLength
            let symbol = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: nil)
            button.image = symbol?.withSymbolConfiguration(.init(paletteColors: [.systemRed]))
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            button.toolTip = "Stop and save the recording"
            button.setAccessibilityLabel("Stop and save the recording")
        }
        button.title = " " + manager.formattedElapsedTime
    }

    private func restoreIdleStatusItem() {
        isShowingRecording = false
        guard let item = statusItem, let button = item.button else { return }
        button.image = NSImage(named: "MenuBarIcon")
        button.image?.isTemplate = true
        button.title = ""
        button.imagePosition = .imageOnly
        button.toolTip = nil
        button.setAccessibilityLabel("BetterShot")
        item.length = NSStatusItem.squareLength
        item.isVisible = AppPreferences.visibility().menuBar
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if isShowingRecording {
            ScreenRecordingManager.shared.stopRecording()
        } else if isOpen {
            closePopover()
        } else {
            openPopover()
        }
    }

    func openPopover() {
        guard !isOpen else { return }
        guard let button = statusItem?.button,
              let buttonWindow = button.window else { return }

        let buttonRect = button.convert(button.bounds, to: nil)
        let screenRect = buttonWindow.convertToScreen(buttonRect)

        if panel == nil {
            createPanel()
        }

        guard let panel else { return }

        let panelWidth = panel.frame.width
        let panelX = screenRect.midX - panelWidth / 2
        let panelY = screenRect.minY - panel.frame.height

        panel.setFrameOrigin(NSPoint(x: panelX, y: panelY))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        isOpen = true

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true
            panel.animator().alphaValue = 1
        }

        startEventMonitor()
    }

    func closePopover() {
        guard let panel, isOpen else { return }
        isOpen = false
        stopEventMonitor()

        let closingPanel = panel
        self.panel = nil

        // A capture or another window can open as soon as this returns.
        closingPanel.orderOut(nil)
        DispatchQueue.main.async {
            closingPanel.contentView = nil
        }
    }

    private func createPanel() {
        let dismiss: @MainActor () -> Void = { [weak self] in
            self?.closePopover()
        }

        let contentView = MenuBarPanelView(dismissPopover: dismiss)
        let hostingView = NSHostingView(rootView: contentView)
        hostingView.setFrameSize(hostingView.fittingSize)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: hostingView.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.identifier = NSUserInterfaceItemIdentifier("BetterShot.MenuBar")
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.contentView = hostingView
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        self.panel = panel
    }

    private func startEventMonitor() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown)) { [weak self] event in
            guard let self, self.isOpen else { return event }
            if event.type == .keyDown {
                guard event.keyCode == 53 else { return event }
                self.closePopover()
                return nil
            }
            // Keep clicks in the tray and its status button; pass editor clicks through.
            if event.window !== self.panel && event.window !== self.statusItem?.button?.window {
                self.closePopover()
            }
            return event
        }
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            DispatchQueue.main.async {
                self?.closePopover()
            }
        }
    }

    private func stopEventMonitor() {
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}

extension MenuBarPopoverController: NSWindowDelegate, NSDraggingDestination {
    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !droppedImageURLs(from: sender).isEmpty else { return [] }
        showDropTargetHint()
        return .copy
    }

    func draggingExited(_ sender: NSDraggingInfo?) {
        clearDropTargetHint()
    }

    func draggingEnded(_ sender: NSDraggingInfo) {
        clearDropTargetHint()
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        clearDropTargetHint()
        let urls = droppedImageURLs(from: sender)
        guard !urls.isEmpty else { return false }
        for url in urls {
            PreviewPanelPresenter.shared.onAnnotate?(url)
        }
        return true
    }

    private func showDropTargetHint() {
        guard let button = statusItem?.button else { return }
        button.isHighlighted = true
        let hint = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "Drop image to edit")
        hint?.isTemplate = true
        setIcon(hint, on: button, duration: 0.18)
    }

    private func clearDropTargetHint() {
        guard let button = statusItem?.button else { return }
        button.isHighlighted = false
        let icon = NSImage(named: "MenuBarIcon")
        icon?.isTemplate = true
        setIcon(icon, on: button, duration: 0.12)
    }

    private func setIcon(_ image: NSImage?, on button: NSStatusBarButton, duration: CFTimeInterval) {
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            button.wantsLayer = true
            let fade = CATransition()
            fade.type = .fade
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            button.layer?.add(fade, forKey: "iconFade")
        }
        button.image = image
    }

    private func droppedImageURLs(from sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier]
        ]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }
}
