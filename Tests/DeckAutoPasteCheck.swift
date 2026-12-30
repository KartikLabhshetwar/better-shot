import AppKit

@MainActor
private final class Harness: DeckPasteDestination, DeckPasteEvents, DeckPasteClock {
    var target: DeckPasteTarget?
    var secureInput = false
    var accessibilityGranted = true
    var activations = 0
    var posted: [pid_t] = []
    var didDwell: (() -> Void)?

    func activate(_ target: DeckPasteTarget) -> Bool {
        activations += 1
        return isCurrent(target)
    }

    func isCurrent(_ target: DeckPasteTarget) -> Bool { self.target == target }
    func isFrontmost(_ target: DeckPasteTarget) -> Bool { isCurrent(target) }

    func postPaste(to pid: pid_t) -> Bool {
        posted.append(pid)
        return true
    }

    func dwell() async throws { didDwell?() }
}

@main
struct DeckAutoPasteCheck {
    @MainActor
    static func main() async {
        let harness = Harness()
        let board = NSPasteboard(name: .init("BetterShot-DeckAutoPasteCheck-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let owner = SystemDeckPasteboardOwner(pasteboard: board)
        let controller = DeckAutoPasteController(destination: harness, events: harness,
                                                 clock: harness, pasteboard: owner)
        let snapshots = ["first", "second"].map { name in
            DeckBatchPasteboard.Snapshot(url: URL(fileURLWithPath: "/tmp/\(name).png"),
                                         bytes: Data(name.utf8), type: "public.png")
        }
        let native = DeckPasteTarget(pid: 123, bundleIdentifier: "example.native", generation: 1, sequential: false)
        harness.target = native
        let initialCount = board.changeCount
        harness.secureInput = true
        var result = await controller.paste(snapshots, to: native, expecting: initialCount)
        precondition(result == .secureInput && board.changeCount == initialCount && harness.activations == 0)
        harness.secureInput = false
        harness.accessibilityGranted = false
        result = await controller.paste(snapshots, to: native, expecting: initialCount)
        precondition(result == .accessibilityRequired && board.changeCount == initialCount && harness.activations == 0)
        harness.accessibilityGranted = true
        result = await controller.paste(snapshots, to: native, expecting: initialCount)
        precondition(result == .pasted && harness.posted == [native.pid])
        precondition(board.pasteboardItems?.compactMap { $0.string(forType: .fileURL) }
                     == snapshots.map { $0.url.absoluteString })

        let sequential = DeckPasteTarget(pid: 456, bundleIdentifier: "example.sequential", generation: 2, sequential: true)
        harness.target = sequential
        result = await controller.paste(snapshots, to: sequential, expecting: board.changeCount)
        precondition(result == .pasted && harness.posted.suffix(2) == [sequential.pid, sequential.pid])
        precondition(board.pasteboardItems?.count == 1)
        harness.didDwell = {
            board.clearContents()
            board.setString("external change", forType: .string)
        }
        result = await controller.paste(snapshots, to: sequential, expecting: board.changeCount)
        precondition(result == .interrupted && harness.posted.count == 4)
        precondition(board.string(forType: .string) == "external change")
        print("Native and sequential paste, permission guards, item order, and external clipboard ownership verified.")
    }
}
