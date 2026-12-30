import AppKit
import SwiftUI

/// Shows a floating deck of preview cards after capture. Uses a borderless NSPanel.
@MainActor
@Observable
final class PreviewOverlay {
    static let shared = PreviewOverlay()

    static let maxItems = 5
    private static let cardSpacing: CGFloat = 10
    /// Non-card chrome: the mode row (tallest with the Copy for AI button),
    /// the hairline divider, the batch buttons, and the gap to the first card.
    private static let batchBarHeight: CGFloat = 60
    /// Extra panel height for the savings pill row under the batch buttons.
    private static let savingsRowHeight: CGFloat = 24

    private enum Visibility {
        case shown, hiddenByUser, hiddenForEditor
    }

    private var visibility: Visibility = .shown
    var isPresented: Bool { visibility == .shown && !items.isEmpty }
    private(set) var items: [URL] = []
    private(set) var selection = DeckSelection()
    private(set) var savingItems: Set<URL> = []
    /// Savings of the most recent Agent Toolkit derivative batch, shown in
    /// the batch bar while Agent Mode is on. Cleared when any batch capture
    /// leaves the deck so the pill never describes stale cards.
    private(set) var agentSavings: DeckAgentSavings?
    /// Deck thumbnails keyed by URL and the card size they were decoded for,
    /// so a settings change re-renders instead of serving a stale scale.
    private var thumbnailCache: [ThumbnailKey: NSImage] = [:]
    private struct ThumbnailKey: Hashable {
        let url: URL
        let maxEdge: CGFloat
    }
    private var failedSaves: Set<URL> = []
    private var panel: NSPanel?
    private var focusedActions: Set<URL> = []
    private var dismissTasks: [URL: Task<Void, Never>] = [:]
    private var dismissDeadlines: [URL: ContinuousClock.Instant] = [:]
    private var dismissRemaining: [URL: Duration] = [:]
    private var dismissDurations: [URL: Duration] = [:]
    private var mouseInsidePanel = false
    private var pendingDisplayUpdate: Task<Void, Never>?
    private var targetScreen: NSScreen?
    private(set) var shareStatuses: [URL: TransferStatus] = [:]
    private var shareIDs: [URL: UUID] = [:]
    private var shareTasks: [URL: Task<Void, Never>] = [:]
    var toastURL: URL?
    private(set) var cardSize = AppPreferences.overlayCardSize
    private(set) var edgeMargin = AppPreferences.overlayEdgeMargin
    private(set) var position = AppPreferences.overlayPosition
    private var mouseMovedGlobalMonitor: Any?
    private var mouseMovedLocalMonitor: Any?
    private var escapeLocalMonitor: Any?
    private var panelGeneration: UInt = 0
    private var isBatchRunning = false

    var currentScreen: NSScreen? { targetScreen }

    var panelSize: CGSize {
        let size = cardSize
        let base = size.panelSize(margin: edgeMargin)
        let extraCards = CGFloat(max(items.count - 1, 0))
        let height = base.height
            + extraCards * (size.thumbnailSize.height + Self.cardSpacing)
            + (items.isEmpty ? 0 : Self.batchBarHeight + (showsAgentSavings ? Self.savingsRowHeight : 0))
        return CGSize(width: max(base.width, 212 + edgeMargin), height: DeckLayoutPlan(
            contentHeight: height, availableHeight: targetScreen?.visibleFrame.height ?? height
        ).panelHeight)
    }

    /// Whether the batch bar shows the Agent savings pill. Reading the
    /// toggle synchronously keeps the panel height in the same layout pass
    /// as the view's `@AppStorage`-driven pill.
    private var showsAgentSavings: Bool {
        (UserDefaults.standard.object(forKey: AgentToolkitSettings.enabledKey) as? Bool ?? false)
            && agentSavings != nil
    }

    private init() {}

    /// The long edge a card at the current size decodes for, with retina headroom.
    var thumbnailMaxEdge: CGFloat {
        max(cardSize.thumbnailSize.width, cardSize.thumbnailSize.height) * 2
    }

    func thumbnail(for url: URL) -> NSImage? {
        thumbnailCache[ThumbnailKey(url: url, maxEdge: thumbnailMaxEdge)]
    }

    func storeThumbnail(_ image: NSImage, for url: URL) {
        thumbnailCache[ThumbnailKey(url: url, maxEdge: thumbnailMaxEdge)] = image
    }

    func show(url: URL, on screen: NSScreen? = nil, automaticallyDismiss: Bool = true, thumbnail: NSImage? = nil) {
        refreshSettings()
        cancelScheduledDismiss(for: url)
        if let thumbnail { storeThumbnail(thumbnail, for: url) }
        items.removeAll { $0 == url }
        items.append(url)
        while items.count > Self.maxItems {
            // Keep active transfers in the deck; evict the oldest idle card.
            guard let evicted = items.first(where: { shareIDs[$0] == nil }) else { break }
            remove(evicted)
        }
        targetScreen = screen

        refreshPresentation()

        if automaticallyDismiss { scheduleDismiss(for: url) }
    }

    func remove(_ url: URL) {
        focusedActions.remove(url)
        failedSaves.remove(url)
        cancelShare(for: url)
        shareStatuses.removeValue(forKey: url)
        if toastURL == url { toastURL = nil }
        cancelScheduledDismiss(for: url)
        items.removeAll { $0 == url }
        selection.prune(to: items)
        if agentSavings?.urls.contains(url) == true { agentSavings = nil }
        thumbnailCache = thumbnailCache.filter { $0.key.url != url }
        if items.isEmpty {
            dismiss()
        } else {
            positionPanel()
        }
        discardAfterViewUpdate([url])
    }

    func dismiss() {
        visibility = .shown
        failedSaves.removeAll()
        agentSavings = nil
        for url in Array(shareIDs.keys) { cancelShare(for: url) }
        shareStatuses.removeAll()
        toastURL = nil
        dismissTasks.values.forEach { $0.cancel() }
        dismissTasks.removeAll()
        dismissDeadlines.removeAll()
        dismissRemaining.removeAll()
        dismissDurations.removeAll()
        focusedActions.removeAll()

        stopMouseTracking()
        let dismissedPanel = panel
        panel = nil
        items.removeAll()
        selection.clear()
        thumbnailCache.removeAll()
        Task { @MainActor in
            dismissedPanel?.orderOut(nil)
        }
    }

    func hideForEditor() {
        guard visibility == .shown else { return }
        visibility = .hiddenForEditor
        refreshPresentation()
    }

    func restoreAfterEditor() {
        guard visibility == .hiddenForEditor else { return }
        visibility = .shown
        refreshPresentation()
    }

    func toggleVisibility() {
        guard !items.isEmpty else { return }
        visibility = isPresented ? .hiddenByUser : .shown
        refreshPresentation()
    }

    func refreshPresentation() {
        let shouldShow = isPresented && !items.isEmpty
        if !shouldShow || panel?.screen != (targetScreen ?? ActiveDisplayResolver.screenForScreenshotCapture()) {
            teardownPanel()
        }
        guard isPresented, !items.isEmpty else {
            // A hidden deck keeps no pointer monitors, so no .mouseMoved events
            // are delivered while hidden; showing reinstalls them.
            stopMouseTracking()
            refreshDismissalDeadlines()
            return
        }
        // Create on the final display to preserve hit testing across mixed DPI screens.
        if panel == nil { createPanel() }
        positionPanel()
        panel?.orderFrontRegardless()
        // The deck becomes key only when no other BetterShot window holds
        // key state, so Esc clears the selection right after a capture
        // without ever stealing focus from the editor or Settings.
        if NSApp.keyWindow == nil { panel?.makeKey() }
        startMouseTrackingIfNeeded()
        updatePointerPresence()
        refreshDismissalDeadlines()
    }

    func clearAll() {
        let discardedItems = items
        dismiss()
        discardAfterViewUpdate(discardedItems)
    }

    private func discardAfterViewUpdate(_ urls: [URL]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for url in urls where !items.contains(url) {
                DeckStaging.discard(url)
            }
        }
    }

    var batchItems: [URL] { selection.batch(in: items) }

    func clearSelection() { selection.clear() }

    func select(_ url: URL, extending: Bool) {
        // Selecting makes the deck key, like a clicked palette, so Esc clears
        // the selection without tab-focusing a card first. The panel never
        // activates the app, so this only affects BetterShot's own windows.
        if let panel, !panel.isKeyWindow { panel.makeKey() }
        if extending { selection.extend(to: url, in: items) }
        else { selection.toggle(url) }
    }

    func copyForLLM() async {
        let urls = batchItems
        guard !urls.isEmpty, !isBatchRunning else { return }
        isBatchRunning = true
        refreshDismissalDeadlines()
        defer {
            isBatchRunning = false
            refreshDismissalDeadlines()
        }
        let defaults = UserDefaults.standard
        let edge = (defaults.object(forKey: AgentToolkitSettings.longEdgeKey) as? Int) ?? AgentToolkitSettings.defaultLongEdge
        let includeOCR = defaults.object(forKey: AgentToolkitSettings.includeOCRKey) as? Bool ?? true
        let metadata = defaults.bool(forKey: AgentToolkitSettings.includeMetadataKey)
        let target = defaults.string(forKey: AgentToolkitSettings.targetKey)
            .flatMap(AgentToolkitSettings.Target.init(persistedValue:)) ?? .generic
        let board = NSPasteboard.general
        let count = board.changeCount
        do {
            var items: [AgentCaptureBatch.Item] = []
            var originalBytes = 0
            var compactBytes = 0
            let images = urls.filter { !Self.isVideo($0) }
            if !images.isEmpty {
                let captures = try await AgentCaptureBatch.prepare(images, longEdge: edge > 0 ? edge : nil,
                                                                   includeOCR: includeOCR, target: target)
                for capture in captures {
                    originalBytes += capture.image.originalBytes
                    compactBytes += capture.image.compactBytes
                }
                items = captures.map(AgentCaptureBatch.Item.capture)
            }
            for url in urls where Self.isVideo(url) {
                let recording = try await compactRecording(for: url)
                originalBytes += recording.originalBytes
                compactBytes += recording.compactBytes
                items.append(.recording(recording))
            }
            guard AgentCaptureBatch.write(items, metadata: metadata, to: board, expecting: count) else {
                showBatchFailure("The clipboard changed or could not be written.")
                return
            }
            agentSavings = originalBytes > 0
                ? DeckAgentSavings(urls: urls, originalBytes: originalBytes, compactBytes: compactBytes)
                : nil
        } catch {
            showBatchFailure("One or more captures could not be prepared.")
        }
    }

    /// Resolves the same deliverable Save would use, then writes a compact
    /// MP4 derivative into the Agent Toolkit's own folder. The master, its
    /// session package, and any Studio export are never modified.
    private func compactRecording(for url: URL) async throws -> AgentCaptureBatch.Recording {
        let deliverable = try await RecordingDeliverable.resolve(for: url)
        // Duplicate-frame skipping is only safe when no compositor document
        // can hide a cursor, zoom, subtitle, or camera change between frames
        // that repeat pixel for pixel.
        let session = RecordingDeliverable.session(for: url)
        let untouchedMaster = session == nil || session?.effectiveEditDocument() == nil
        let destination = AgentDerivativeStore.videoDestination(forMaster: deliverable)
        let result = try await AgentVideoTranscoder.transcode(
            deliverable, in: destination.deletingLastPathComponent(), destination: destination,
            allowsDuplicateSkipping: untouchedMaster)
        return AgentCaptureBatch.Recording(url: result.url, originalBytes: result.originalBytes,
                                           compactBytes: result.compactBytes, codec: result.codec)
    }

    func copyBatch(paste: Bool) async {
        let urls = batchItems
        guard !urls.isEmpty, !isBatchRunning else { return }
        isBatchRunning = true
        refreshDismissalDeadlines()
        defer {
            isBatchRunning = false
            refreshDismissalDeadlines()
        }
        let destination = DeckPasteApplicationTracker.shared
        let events = SystemDeckPasteEvents()
        let owner = SystemDeckPasteboardOwner(pasteboard: .general)
        let count = owner.changeCount
        let target = destination.target
        if paste {
            guard !events.secureInput else {
                showBatchFailure("Secure Input is active.")
                return
            }
            guard events.accessibilityGranted else {
                showBatchFailure("Allow BetterShot in Privacy & Security → Accessibility.", accessibility: true)
                return
            }
        }

        do {
            let items = try await Task.detached(priority: .userInitiated) {
                try DeckBatchPasteboard.prepare(urls)
            }.value
            if paste {
                guard let target else {
                    showBatchFailure("Switch to the destination app and try again.")
                    return
                }
                let result = await DeckAutoPasteController(destination: destination, events: events,
                    clock: SystemDeckPasteClock(), pasteboard: owner).paste(items, to: target, expecting: count)
                switch result {
                case .pasted: break
                case .secureInput: showBatchFailure("Secure Input is active.")
                case .accessibilityRequired:
                    showBatchFailure("Allow BetterShot in Privacy & Security → Accessibility.", accessibility: true)
                case .interrupted: showBatchFailure("The destination or clipboard changed.")
                }
            } else if owner.write(items, expecting: count) == nil {
                showBatchFailure("The clipboard changed or could not be written.")
            }
        } catch {
            showBatchFailure("One or more captures could not be prepared.")
        }
    }

    private func showBatchFailure(_ reason: String, accessibility: Bool = false) {
        if accessibility {
            let alert = NSAlert()
            alert.messageText = "Paste requires Accessibility access"
            alert.informativeText = reason
            alert.addButton(withTitle: "Open Accessibility Settings")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        } else {
            ToastWindow.shared.show(isError: true, title: "Capture Deck", message: reason,
                                    systemIcon: "exclamationmark.triangle", on: targetScreen)
        }
    }

    func saveAll() {
        var savedCount = 0
        let snapshot = batchItems
        HistoryStore.shared.batchManifestUpdates {
            for url in snapshot where shareIDs[url] == nil {
                if Self.isVideo(url) {
                    save(url)
                } else if saveScreenshot(url) {
                    savedCount += 1
                    remove(url)
                }
            }
        }
        showSavedToast(count: savedCount)
    }

    func save(_ url: URL) {
        guard !savingItems.contains(url) else { return }
        if Self.isVideo(url) {
            savingItems.insert(url)
            cancelScheduledDismiss(for: url)
            let screen = targetScreen
            Task {
                defer { savingItems.remove(url) }
                do {
                    _ = try await RecordingDeliverable.saveToDefaultLocation(for: url)
                    guard items.contains(url) else { return }
                    remove(url)
                    ToastWindow.shared.show(message: "Recording saved!", on: screen)
                } catch {
                    ToastWindow.shared.show(
                        isError: true, title: "Couldn't save recording",
                        message: error.localizedDescription,
                        systemIcon: "exclamationmark.triangle",
                        on: screen
                    )
                }
            }
            return
        }
        guard saveScreenshot(url) else { return }
        showSavedToast(count: 1)
        remove(url)
    }

    private func saveScreenshot(_ url: URL) -> Bool {
        do {
            try ScreenshotFileActions.saveCapture(from: url)
            return true
        } catch {
            showSaveFailure(for: url)
            return false
        }
    }

    func copy(_ url: URL) {
        do {
            if Self.isVideo(url) { try VideoFileActions.copyToClipboard(from: url) }
            else { try ScreenshotFileActions.copyImageToClipboard(from: url) }
            remove(url)
        } catch {
            cancelScheduledDismiss(for: url)
            ToastWindow.shared.show(isError: true, title: "Copy Failed", message: error.localizedDescription,
                systemIcon: "exclamationmark.triangle", on: targetScreen)
        }
    }

    func showSaveFailure(for url: URL) {
        failedSaves.insert(url)
        cancelScheduledDismiss(for: url)
        ToastWindow.shared.show(isError: true, title: "Couldn’t save capture", message: "The capture is still in the deck. Check the save folder in General settings and try Save again.", systemIcon: "exclamationmark.triangle", on: targetScreen)
    }

    var hasStagedItems: Bool { items.contains { DeckStaging.isStaged($0) || Self.isVideo($0) } }

    static func isVideo(_ url: URL) -> Bool {
        CaptureKind.resolved(for: url) == .recording
    }

    private func showSavedToast(count: Int) {
        guard count > 0 else { return }
        ToastWindow.shared.show(
            message: count == 1 ? "Screenshot saved!" : "\(count) screenshots saved!",
            icon: NSImage(named: "AppIcon") ?? NSApp.applicationIconImage,
            on: targetScreen
        )
    }

    func cancelScheduledDismiss(for url: URL) {
        dismissTasks.removeValue(forKey: url)?.cancel()
        dismissDeadlines.removeValue(forKey: url)
        dismissRemaining.removeValue(forKey: url)
        dismissDurations.removeValue(forKey: url)
    }

    func refreshSettings() {
        cardSize = AppPreferences.overlayCardSize
        edgeMargin = AppPreferences.overlayEdgeMargin
        position = AppPreferences.overlayPosition
        positionPanel()
        for url in items {
            cancelScheduledDismiss(for: url)
            scheduleDismiss(for: url)
        }
    }

    func transferStatus(for url: URL) -> TransferStatus? {
        if let id = shareIDs[url], let progress = CloudUploader.shared.uploadProgress[id] {
            return .working(stage: .uploading, progress: progress)
        }
        return shareStatuses[url]
    }

    func share(_ url: URL) {
        guard shareIDs[url] == nil else { return }
        if !items.contains(url) { show(url: url, automaticallyDismiss: false) }
        cancelScheduledDismiss(for: url)
        toastURL = url
        guard CloudUploader.shared.canShare else {
            shareStatuses[url] = R2CredentialStore.shared.isConfigured
                ? .failed(headline: "Uploads are off",
                    message: "Turn on Upload when I share in Settings \u{2192} Sharing, then try again.", canRetry: true)
                : .failed(headline: "Set up cloud sharing",
                    message: "Add your cloud account in Settings \u{2192} Sharing, then try again.", canRetry: true)
            return
        }
        let savedURL = DeckStaging.retain(url)
        guard !DeckStaging.isStaged(savedURL) else {
            shareStatuses[url] = .failed(headline: "Couldn’t prepare capture",
                message: "The screenshot is still in the deck. Check available disk space and retry.", canRetry: true)
            return
        }
        let id = UUID()
        shareIDs[url] = id
        shareStatuses[url] = .working(stage: .processing, progress: nil)
        shareTasks[url] = Task {
            do {
                let uploadURL = try await RecordingDeliverable.resolve(for: savedURL)
                try Task.checkCancellation()
                let result = try await CloudUploader.shared.upload(
                    itemID: id, fileURL: uploadURL, named: ScreenshotFileActions.captureName(for: url))
                if let session = RecordingDeliverable.session(for: savedURL) {
                    await ScreenshotHistoryStore.shared.importRecordingSession(session)
                    ScreenshotHistoryStore.shared.setCloudURL(forSession: session, cloudURL: result.url)
                } else {
                    await ScreenshotHistoryStore.shared.setCloudURL(for: savedURL, cloudURL: result.url)
                }
                try Task.checkCancellation()
                guard shareIDs[url] == id, let link = URL(string: result.url) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.url, forType: .string)
                shareStatuses[url] = .linkReady(url: link)
            } catch {
                guard shareIDs[url] == id else { return }
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    shareStatuses.removeValue(forKey: url)
                } else {
                    shareStatuses[url] = .failed(headline: "Upload failed",
                        message: error.localizedDescription, canRetry: true)
                }
            }
            guard shareIDs[url] == id else { return }
            shareIDs.removeValue(forKey: url)
            shareTasks.removeValue(forKey: url)
            scheduleDismiss(for: url)
        }
    }

    func dismissShareStatus(for url: URL) {
        cancelShare(for: url)
        shareStatuses.removeValue(forKey: url)
        scheduleDismiss(for: url)
    }

    func cancelShare(for url: URL) {
        shareTasks.removeValue(forKey: url)?.cancel()
        if let id = shareIDs.removeValue(forKey: url) {
            CloudUploader.shared.cancelUpload(for: id)
            shareStatuses.removeValue(forKey: url)
        }
        if toastURL == url { toastURL = nil }
        scheduleDismiss(for: url)
    }

    private func teardownPanel() {
        stopMouseTracking()
        panel?.orderOut(nil)
        panel = nil
    }

    private func startMouseTrackingIfNeeded() {
        guard isPresented, mouseMovedLocalMonitor == nil else { return }
        mouseMovedGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMouseMoved() }
        }
        mouseMovedLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated { self?.handleMouseMoved() }
            return event
        }
        // Belt-and-suspenders next to the panel's cancelOperation: consume
        // Esc before the responder chain, but only when it targets the deck
        // panel itself, so other BetterShot windows keep their own Esc.
        escapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consume = MainActor.assumeIsolated {
                guard let self, event.keyCode == 53, event.window === self.panel else { return false }
                self.clearSelection()
                return true
            }
            return consume ? nil : event
        }
    }

    private func stopMouseTracking() {
        if let monitor = mouseMovedGlobalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = mouseMovedLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = escapeLocalMonitor { NSEvent.removeMonitor(monitor) }
        mouseMovedGlobalMonitor = nil
        mouseMovedLocalMonitor = nil
        escapeLocalMonitor = nil
        pendingDisplayUpdate?.cancel()
        pendingDisplayUpdate = nil
        mouseInsidePanel = false
    }

    private func updatePointerPresence() {
        let inside = panel?.frame.contains(NSEvent.mouseLocation) == true
        guard inside != mouseInsidePanel else { return }
        mouseInsidePanel = inside
        refreshDismissalDeadlines()
    }

    private func handleMouseMoved() {
        guard isPresented else { return }
        updatePointerPresence()
        guard AppPreferences.overlayFollowsMouse, pendingDisplayUpdate == nil,
              let screen = ActiveDisplayResolver.activeScreen(preferPointer: true),
              screen != targetScreen else { return }

        pendingDisplayUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard let self else { return }
            pendingDisplayUpdate = nil
            guard isPresented, AppPreferences.overlayFollowsMouse,
                  let current = ActiveDisplayResolver.activeScreen(preferPointer: true),
                  current != targetScreen else { return }
            targetScreen = current
            refreshPresentation()
        }
    }

    // MARK: - Panel Setup

    func openAnnotateEditor(for url: URL) {
        let savedURL = DeckStaging.retain(url)
        guard !DeckStaging.isStaged(savedURL) else {
            showSaveFailure(for: url)
            return
        }
        remove(url)
        PreviewPanelPresenter.shared.openEditor(for: savedURL)
    }

    func perform(_ tool: OverlayTool, for url: URL) {
        switch tool {
        case .pin:
            let savedURL = DeckStaging.retain(url)
            guard !DeckStaging.isStaged(savedURL) else {
                showSaveFailure(for: url)
                return
            }
            PinnedScreenshotController.shared.pin(url: savedURL, on: currentScreen)
            remove(url)
        case .dismiss:
            remove(url)
        case .edit:
            openAnnotateEditor(for: url)
        case .share:
            share(url)
        case .save:
            save(url)
        case .copy:
            copy(url)
        }
    }

    private func createPanel() {
        panelGeneration &+= 1
        let panel = PreviewDeckPanel(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 130),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("BetterShot.CaptureOverlay")
        panel.title = "Capture overlay"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false

        // Esc clears the selection whenever the panel is key, without a
        // focused card routing the responder chain first.
        panel.clearSelectionOnEscape = { [weak self] in self?.clearSelection() }

        let hostingView = NSHostingView(rootView: PreviewDeckView(overlay: self))
        panel.contentView = hostingView

        self.panel = panel
    }

    private func positionPanel() {
        // An explicit target (the screen a capture actually happened on)
        // always wins; only a nil target (re-showing a card with no capture
        // context, e.g. from History) falls through to the same follow-mouse
        // / pinned-display resolution a fresh capture would use.
        let screen = targetScreen ?? ActiveDisplayResolver.screenForScreenshotCapture()
        guard let panel, let screen else { return }
        targetScreen = screen // remember what we actually resolved, so live mouse-tracking can diff against it

        let screenFrame = screen.visibleFrame
        let panelSize = panelSize

        let x: CGFloat
        let y: CGFloat

        switch position {
        case .bottomRight:
            x = screenFrame.maxX - panelSize.width
            y = screenFrame.minY
        case .bottomLeft:
            x = screenFrame.minX
            y = screenFrame.minY
        }

        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: panelSize), display: true)
    }

    func setActionFocused(_ focused: Bool, for url: URL) {
        if focused { focusedActions.insert(url) }
        else { focusedActions.remove(url) }
        updateDismissalDeadline(for: url)
    }

    private func refreshDismissalDeadlines() {
        for url in items { updateDismissalDeadline(for: url) }
    }

    private func updateDismissalDeadline(for url: URL) {
        guard let delay = dismissDurations[url] else { return }
        // Matches the behavior of the poll this replaced: a hidden deck or a
        // running batch freezes the countdown, while hover and action focus
        // restart it at the full delay. Pausing is event-driven, so an idle
        // hidden deck schedules no wakeups at all.
        let frozen = !isPresented || isBatchRunning
        let restarts = !frozen && (mouseInsidePanel || focusedActions.contains(url))
        if frozen || restarts {
            if let deadline = dismissDeadlines.removeValue(forKey: url) {
                dismissRemaining[url] = restarts ? delay : max(.zero, ContinuousClock.now.duration(to: deadline))
                dismissTasks.removeValue(forKey: url)?.cancel()
            }
            return
        }
        guard dismissDeadlines[url] == nil else { return }
        let deadline = ContinuousClock.now.advanced(by: dismissRemaining[url] ?? delay)
        dismissDeadlines[url] = deadline
        dismissTasks[url] = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self, dismissDeadlines[url] == deadline else { return }
            remove(url)
        }
    }

    func scheduleDismiss(for url: URL) {
        cancelScheduledDismiss(for: url)
        guard items.contains(url), !failedSaves.contains(url), !savingItems.contains(url) else { return }
        let delay = AppPreferences.overlayDismissDelay
        guard AppPreferences.overlayDismisses(after: delay),
              (Self.isVideo(url) || !AppPreferences.keepInDeckUntilSaved || !DeckStaging.isStaged(url)),
              shareStatuses[url] == nil else { return }
        dismissRemaining[url] = .seconds(delay)
        dismissDurations[url] = .seconds(delay)
        updateDismissalDeadline(for: url)
    }

}

private final class PreviewDeckPanel: NSPanel {
    var clearSelectionOnEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Esc (and ⌘.) clears the deck selection whenever the panel is key.
    override func cancelOperation(_ sender: Any?) {
        if let clearSelectionOnEscape {
            clearSelectionOnEscape()
        } else {
            super.cancelOperation(sender)
        }
    }
}

// MARK: - Preview Deck SwiftUI View

private extension Animation {
    /// Crisp, interruptible spring for deck selection, badge, and elevation
    /// feedback. Re-targets mid-flight when clicks land faster than it settles.
    static var deckCrisp: Animation { .spring(response: 0.22, dampingFraction: 0.86) }
}

struct PreviewDeckView: View {
    let overlay: PreviewOverlay
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AgentToolkitSettings.enabledKey) private var agentEnabled = false
    @State private var visible = false

    private var pinnedLeft: Bool { overlay.position == .bottomLeft }

    /// Batch titles make each action's scope explicit: "All" when the whole
    /// deck is the target, the selected count otherwise, so an action never
    /// looks like it might act on a single card. Large cards fit the full
    /// "… All (N)" form; smaller cards drop the count to stay within the
    /// width the bar already used.
    private func batchTitle(_ verb: String) -> String {
        if overlay.selection.ordered.isEmpty {
            return overlay.cardSize == .large ? "\(verb) All (\(overlay.items.count))" : "\(verb) All"
        }
        return "\(verb) (\(overlay.batchItems.count))"
    }

    /// "Copy for AI (All 3)" for the whole deck, or the selected count.
    private var aiTitle: String {
        let scope = overlay.selection.ordered.isEmpty
            ? "All \(overlay.items.count)" : "\(overlay.batchItems.count)"
        return "Copy for AI (\(scope))"
    }

    var body: some View {
        VStack(alignment: pinnedLeft ? .leading : .trailing, spacing: 10) {
            VStack(alignment: pinnedLeft ? .leading : .trailing, spacing: 4) {
                HStack {
                    if agentEnabled {
                        deckButton(aiTitle) { Task { await overlay.copyForLLM() } }
                    }
                    Toggle("AI Mode", isOn: $agentEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
                        .accessibilityLabel("AI Mode")
                }
                // A hairline keeps the persistent mode separate from the
                // one-shot selection actions below it.
                Rectangle()
                    .fill(.white.opacity(0.14))
                    .frame(height: 0.5)
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                HStack(spacing: 4) {
                    deckButton(batchTitle("Copy")) { Task { await overlay.copyBatch(paste: false) } }
                    deckButton(batchTitle("Paste")) { Task { await overlay.copyBatch(paste: true) } }
                    deckButton(batchTitle("Save")) { overlay.saveAll() }
                        .disabled(!overlay.hasStagedItems)
                    deckButton("Clear") { overlay.clearSelection() }
                        .disabled(overlay.selection.ordered.isEmpty)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Capture Deck batch actions")
                if agentEnabled, let savings = overlay.agentSavings {
                    savingsPill(savings)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: overlay.agentSavings)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: agentEnabled)
            ViewThatFits(in: .vertical) {
                cards.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    cards
                }
                .scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: pinnedLeft ? .bottomLeading : .bottomTrailing)
        .padding(pinnedLeft ? [.leading, .bottom] : [.trailing, .bottom], overlay.edgeMargin)
        .frame(width: overlay.panelSize.width, height: overlay.panelSize.height)
        .onExitCommand { overlay.clearSelection() }
        .opacity(visible || reduceMotion ? 1 : 0)
        .scaleEffect(visible || reduceMotion ? 1 : 0.98, anchor: pinnedLeft ? .bottomLeading : .bottomTrailing)
        .onAppear {
            withAnimation(reduceMotion ? nil : Animation.deckCrisp) {
                visible = true
            }
        }
        .background {
            if let url = overlay.toastURL {
                TransferToast(status: overlay.transferStatus(for: url),
                    onCancel: { overlay.cancelShare(for: url) },
                    onRetry: { overlay.share(url) }, onDismiss: { overlay.toastURL = nil })
            }
        }
    }

    private var cards: some View {
        VStack(spacing: 10) {
            ForEach(overlay.items, id: \.self) { url in
                PreviewCardView(overlay: overlay, url: url, thumbnail: overlay.thumbnail(for: url))
            }
        }
    }

    private func deckButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(DeckCapsuleButtonStyle(reduceMotion: reduceMotion))
    }

    /// Compact readout of the last Agent Toolkit batch's byte savings, shown
    /// directly under the batch actions whenever Agent Mode is on.
    private func savingsPill(_ savings: DeckAgentSavings) -> some View {
        Group {
            if let summary = savings.summary {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(summary)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.black.opacity(0.55), in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(savings.accessibilitySummary ?? summary))
                .transition(.opacity)
            }
        }
    }
}

/// Deck chrome button: a plain capsule that adds subtle pressed feedback
/// without any default bezel, fading instead of scaling under Reduce Motion.
private struct DeckCapsuleButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.7 : 0.9))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.black.opacity(configuration.isPressed ? 0.7 : 0.55), in: Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(reduceMotion ? nil : Animation.deckCrisp, value: configuration.isPressed)
    }
}

// MARK: - Preview Card SwiftUI View

struct PreviewCardView: View {
    let overlay: PreviewOverlay
    let url: URL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    /// Transient 0.98 press pulse on selection clicks; stays 1 under
    /// Reduce Motion so the card never transforms.
    @State private var pressPulseScale: CGFloat = 1
    @FocusState private var hasFocus: Bool
    @FocusState private var focusedAction: String?
    @AppStorage(AppPreferences.overlayToolLayoutKey) private var layoutData = Data()
    @AppStorage(AppPreferences.overlayAlwaysShowActionsKey) private var alwaysShowActions = false

    @State private var thumbnail: NSImage?
    @State private var isLoadingThumbnail = true

    init(overlay: PreviewOverlay, url: URL, thumbnail: NSImage? = nil) {
        self.overlay = overlay
        self.url = url
        _thumbnail = State(initialValue: thumbnail)
    }

    private var size: OverlayCardSize { overlay.cardSize }
    private var cardSize: CGSize { size.thumbnailSize }
    private var controlScale: CGFloat { size.controlScale }

    private var isVideo: Bool { PreviewOverlay.isVideo(url) }
    private var showsActions: Bool { isHovered || alwaysShowActions || hasFocus || focusedAction != nil }

    var body: some View {
        Group {
            if let status = overlay.transferStatus(for: url) {
                TransferStatusCard(status: status,
                    onCancel: { overlay.cancelShare(for: url) },
                    onRetry: { overlay.share(url) },
                    onDismiss: { overlay.dismissShareStatus(for: url) }, compactSize: cardSize,
                    onSettings: CloudUploader.shared.canShare ? nil : {
                        SettingsWindowController.shared.open(section: .sharing)
                    })
            } else if let image = thumbnail {
                ZStack {
                    // onDrag/onTapGesture live on this base image, not on the
                    // ZStack as a whole: the hover buttons below are siblings
                    // drawn on top of it, and a drag-source recognizer
                    // spanning the whole card (buttons included) beats a
                    // physical mouse's tiny mouseDown-to-mouseUp jitter to
                    // the punch, starting a native drag under the Copy/Save
                    // buttons that snaps back on release — trackpad taps
                    // don't have enough movement to trigger it, which is why
                    // this only showed up with a mouse.
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: cardSize.width, height: cardSize.height)
                        .background(Color.black.opacity(0.9))
                        .clipped()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let flags = NSEvent.modifierFlags
                            if flags.contains(.shift) || flags.contains(.command) {
                                pulseSelectionPress()
                                overlay.select(url, extending: flags.contains(.shift))
                            } else {
                                openEditor()
                            }
                        }
                        .onDrag {
                            let retainedURL = DeckStaging.retain(url)
                            if !DeckStaging.isStaged(retainedURL),
                               let provider = try? ScreenshotFileActions.dragItemProvider(for: retainedURL, of: url) {
                                return provider
                            }
                            return NSItemProvider(object: image)
                        }

                    if isVideo {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 28 * controlScale))
                            .foregroundStyle(.white.opacity(0.9))
                            .shadow(radius: 4)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }

                    hoverOverlay()
                        .opacity(showsActions ? 1 : 0)
                        .allowsHitTesting(showsActions)
                        .accessibilityHidden(!showsActions)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showsActions)

                }
                .frame(width: cardSize.width, height: cardSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5)
                )
                .overlay(alignment: .topLeading) {
                    if let index = overlay.selection.ordered.firstIndex(of: url) {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(.white, lineWidth: 2)
                            .shadow(color: .black, radius: 2)
                            .overlay(alignment: .top) {
                                Text("\(index + 1)")
                                    .font(.caption.bold().monospacedDigit())
                                    .contentTransition(reduceMotion ? .identity : .numericText())
                                    .padding(5)
                                    .background(.black, in: Circle())
                                    .foregroundStyle(.white)
                                    .padding(.top, 4)
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.5).combined(with: .opacity))
                    }
                }
                // Hover elevation: a 2% lift plus the deeper shadow the panel
                // already keeps headroom for. Reduce Motion keeps the card
                // perfectly still and only lets the shadow strengthen.
                .shadow(color: .black.opacity(isHovered ? 0.32 : 0.25),
                        radius: isHovered ? 14 : 10, y: isHovered ? 6 : 4)
                .scaleEffect((reduceMotion ? 1 : (isHovered ? 1.02 : 1)) * pressPulseScale)
                .animation(reduceMotion ? nil : Animation.deckCrisp, value: isHovered)
                .onHover { hovering in
                    isHovered = hovering
                }
            } else {
                Button {
                    openEditor()
                } label: {
                    VStack(spacing: 8) {
                        if isLoadingThumbnail {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: isVideo ? "play.rectangle" : "photo")
                                .font(.title2)
                        }
                        Text(isLoadingThumbnail ? "Loading preview…" : "Open \(isVideo ? "recording" : "image")")
                            .font(.caption)
                    }
                    .frame(width: cardSize.width, height: cardSize.height)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isVideo ? "Open recording editor" : "Open image editor")
            }
        }
        .focusable()
        .focused($hasFocus)
        .onChange(of: focusedAction) {
            overlay.setActionFocused(focusedAction != nil, for: url)
        }
        .onDisappear { overlay.setActionFocused(false, for: url) }
        .onKeyPress(.return) {
            guard overlay.transferStatus(for: url) == nil else { return .ignored }
            openEditor()
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isVideo ? "Recording preview" : "Screenshot preview")
        .accessibilityValue(overlay.selection.ordered.firstIndex(of: url).map { "Selected, position \($0 + 1)" } ?? "Not selected")
        .accessibilityAction(named: Text(overlay.selection.ordered.contains(url) ? "Deselect" : "Select")) {
            overlay.select(url, extending: false)
        }
        .accessibilityAction(named: Text("Extend selection to this capture")) {
            overlay.select(url, extending: true)
        }
        .onKeyPress(.space) {
            overlay.select(url, extending: NSEvent.modifierFlags.contains(.shift))
            pulseSelectionPress()
            return .handled
        }
        .animation(reduceMotion ? nil : Animation.deckCrisp, value: overlay.selection.ordered)
        // Keyed by URL and the current card size, so a Settings change re-decodes
        // instead of serving the stale scale from the cache.
        .task(id: "\(url.path)#\(overlay.thumbnailMaxEdge)") { await loadThumbnail() }
        .disabled(overlay.savingItems.contains(url))
        .allowsHitTesting(!overlay.savingItems.contains(url))
        .overlay {
            if overlay.savingItems.contains(url) {
                ProgressView("Saving…")
                    .controlSize(.small)
                    .padding(8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func openEditor() {
        overlay.openAnnotateEditor(for: url)
    }

    /// Subtle pressed feedback for selection clicks: dip to 0.98 on the crisp
    /// deck spring, then settle back. Interruptible — a faster second click
    /// re-targets the running spring. Skipped entirely under Reduce Motion.
    private func pulseSelectionPress() {
        guard !reduceMotion else { return }
        withAnimation(Animation.deckCrisp) { pressPulseScale = 0.98 }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(140))
            withAnimation(Animation.deckCrisp) { pressPulseScale = 1 }
        }
    }

    private func loadThumbnail() async {
        if let cached = overlay.thumbnail(for: url) {
            thumbnail = cached
            isLoadingThumbnail = false
            return
        }
        // Both kinds go through the history store's decoder: it samples a bounded
        // thumbnail rather than the full bitmap, and it is nonisolated, so the
        // decode runs off the main actor instead of on the tick that just
        // finished rendering the capture.
        let source = HistoryStore.ThumbnailSource(
            url: url,
            kind: PreviewOverlay.isVideo(url) ? .recording : .screenshot
        )
        let sampleSize = overlay.thumbnailMaxEdge // retina headroom at the current card size
        isLoadingThumbnail = true
        let task = Task.detached(priority: .userInitiated) {
            HistoryStore.decodeThumbnail(source, maxSize: sampleSize)
        }
        let image = await task.value
        guard !Task.isCancelled else { return }
        if let image { overlay.storeThumbnail(image, for: url) }
        thumbnail = image
        isLoadingThumbnail = false
    }

    private func hoverOverlay() -> some View {
        ZStack {
            Color.black.opacity(0.28)
                .allowsHitTesting(false)
            OverlayToolArrangement(scale: controlScale) { slot in
                if let tool = OverlayToolLayout(data: layoutData).assignments[slot] {
                    Button { overlay.perform(tool, for: url) } label: {
                        OverlayToolLabel(tool: tool, slot: slot, scale: controlScale)
                    }
                    .buttonStyle(.plain)
                    .focused($focusedAction, equals: tool.rawValue)
                    .accessibilityLabel(tool.title)
                    .help(tool.title)
                }
            }
        }
    }

}
