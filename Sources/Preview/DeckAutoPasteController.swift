import AppKit
import Carbon

@MainActor
protocol DeckPasteDestination {
    var target: DeckPasteTarget? { get }
    func activate(_ target: DeckPasteTarget) -> Bool
    func isCurrent(_ target: DeckPasteTarget) -> Bool
    func isFrontmost(_ target: DeckPasteTarget) -> Bool
}

struct DeckPasteTarget: Equatable {
    let pid: pid_t
    let bundleIdentifier: String
    let generation: UInt
    let sequential: Bool
}

@MainActor
protocol DeckPasteEvents {
    var secureInput: Bool { get }
    var accessibilityGranted: Bool { get }
    func postPaste(to pid: pid_t) -> Bool
}

@MainActor
protocol DeckPasteClock {
    func dwell() async throws
}

@MainActor
protocol DeckPasteboardOwner {
    var changeCount: Int { get }
    func write(_ items: [DeckBatchPasteboard.Snapshot], expecting count: Int) -> Int?
}

@MainActor
struct DeckAutoPasteController {
    enum Result: Equatable {
        case pasted, secureInput, accessibilityRequired, interrupted
    }

    let destination: any DeckPasteDestination
    let events: any DeckPasteEvents
    let clock: any DeckPasteClock
    let pasteboard: any DeckPasteboardOwner

    func paste(_ items: [DeckBatchPasteboard.Snapshot], to target: DeckPasteTarget,
               expecting count: Int) async -> Result {
        if events.secureInput { return .secureInput }
        if !events.accessibilityGranted { return .accessibilityRequired }
        guard !items.isEmpty, destination.isCurrent(target), pasteboard.changeCount == count,
              destination.activate(target) else { return .interrupted }

        if !destination.isFrontmost(target) {
            for _ in 0..<4 {
                do { try await clock.dwell() } catch { return .interrupted }
                if destination.isFrontmost(target) { break }
                guard destination.isCurrent(target), pasteboard.changeCount == count else { return .interrupted }
            }
        }

        var expected = count
        let groups = target.sequential ? items.map { [$0] } : [items]
        for (index, group) in groups.enumerated() {
            if events.secureInput { return .secureInput }
            if !events.accessibilityGranted { return .accessibilityRequired }
            guard !Task.isCancelled, destination.isCurrent(target), destination.isFrontmost(target),
                  pasteboard.changeCount == expected,
                  let written = pasteboard.write(group, expecting: expected),
                  pasteboard.changeCount == written,
                  destination.isCurrent(target), destination.isFrontmost(target),
                  !events.secureInput, events.accessibilityGranted,
                  events.postPaste(to: target.pid) else { return .interrupted }
            expected = written
            if index < groups.count - 1 {
                do { try await clock.dwell() } catch { return .interrupted }
            }
        }
        return .pasted
    }
}
