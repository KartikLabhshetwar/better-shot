import AppKit
import Carbon

@MainActor
final class DeckPasteApplicationTracker: DeckPasteDestination {
    static let shared = DeckPasteApplicationTracker()

    private(set) var target: DeckPasteTarget?
    private var generation: UInt = 0
    private var trackedApplication: NSRunningApplication?
    private var monitor: NSObjectProtocol?

    func start() {
        guard monitor == nil else { return }
        record(NSWorkspace.shared.frontmostApplication)
        monitor = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.record(app) }
        }
    }

    private func record(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let identifier = app.bundleIdentifier else { return }
        if let trackedApplication, !trackedApplication.isTerminated,
           trackedApplication.processIdentifier == app.processIdentifier,
           trackedApplication.bundleIdentifier == identifier,
           trackedApplication.launchDate == app.launchDate { return }
        trackedApplication = app
        generation &+= 1
        let frameworks = app.bundleURL?.appendingPathComponent("Contents/Frameworks")
        let names = frameworks.flatMap {
            try? FileManager.default.contentsOfDirectory(atPath: $0.path)
        } ?? []
        let sequential = names.contains { name in
            name == "Electron Framework.framework" || name == "Chromium Embedded Framework.framework"
                || name == "Google Chrome Framework.framework" || name == "Chromium Framework.framework"
        }
        target = DeckPasteTarget(pid: app.processIdentifier, bundleIdentifier: identifier,
                                 generation: generation, sequential: sequential)
    }

    private func runningApplication(_ target: DeckPasteTarget) -> NSRunningApplication? {
        guard self.target == target, let trackedApplication, !trackedApplication.isTerminated,
              let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated,
              app.bundleIdentifier == target.bundleIdentifier,
              app.launchDate == trackedApplication.launchDate else { return nil }
        return app
    }

    func isCurrent(_ target: DeckPasteTarget) -> Bool { runningApplication(target) != nil }

    func isFrontmost(_ target: DeckPasteTarget) -> Bool {
        let frontmost = NSWorkspace.shared.frontmostApplication
        return isCurrent(target) && frontmost?.processIdentifier == target.pid
            && frontmost?.bundleIdentifier == target.bundleIdentifier
    }

    func activate(_ target: DeckPasteTarget) -> Bool {
        guard let app = runningApplication(target) else { return false }
        return isFrontmost(target) || app.activate(options: [])
    }
}

struct SystemDeckPasteEvents: DeckPasteEvents {
    var secureInput: Bool { IsSecureEventInputEnabled() }
    var accessibilityGranted: Bool { AXIsProcessTrusted() }

    func postPaste(to pid: pid_t) -> Bool {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }
}

struct SystemDeckPasteClock: DeckPasteClock {
    func dwell() async throws { try await Task.sleep(for: .milliseconds(200)) }
}

struct SystemDeckPasteboardOwner: DeckPasteboardOwner {
    let pasteboard: NSPasteboard

    var changeCount: Int { pasteboard.changeCount }

    func write(_ items: [DeckBatchPasteboard.Snapshot], expecting count: Int) -> Int? {
        DeckBatchPasteboard.write(items, to: pasteboard, expecting: count)
    }
}
