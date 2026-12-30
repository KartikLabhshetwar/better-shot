import AppKit
import UniformTypeIdentifiers

/// Prepares ordered Agent Toolkit paste payloads: compact image parts with
/// optional on-device text, plus compact recording derivatives.
enum AgentCaptureBatch {
    struct Capture: Sendable {
        let image: AgentImageEncoder.Result
        let text: String
    }

    /// A compact MP4 derived from a recording master. The master, its
    /// session package, and any Studio export are never modified.
    struct Recording: Sendable {
        let url: URL
        let originalBytes: Int
        let compactBytes: Int
        let codec: String
    }

    enum Item: Sendable {
        case capture(Capture)
        case recording(Recording)
    }

    /// Prepares captures in click order with at most two workers, so Vision
    /// and ImageIO peak memory stays bounded on large selections. Text is
    /// recognized on the raw capture before lossy encoding, the same order
    /// the parts are written in.
    nonisolated static func prepare(_ urls: [URL], longEdge: Int?, includeOCR: Bool,
                                    target: AgentToolkitSettings.Target = .generic) async throws -> [Capture] {
        guard !urls.isEmpty else { return [] }
        guard urls.count > 1 else { return [try capture(for: urls[0], longEdge: longEdge,
                                                        includeOCR: includeOCR, target: target)] }

        return try await withThrowingTaskGroup(of: [(Int, Capture)].self) { group in
            for parity in 0..<2 {
                let indices = urls.indices.filter { $0 % 2 == parity }
                group.addTask {
                    try indices.map { index in
                        (index, try capture(for: urls[index], longEdge: longEdge,
                                            includeOCR: includeOCR, target: target))
                    }
                }
            }
            var byIndex: [Int: Capture] = [:]
            byIndex.reserveCapacity(urls.count)
            for try await chunk in group {
                for (index, capture) in chunk { byIndex[index] = capture }
            }
            return urls.indices.map { byIndex[$0]! }
        }
    }

    nonisolated private static func capture(for url: URL, longEdge: Int?, includeOCR: Bool,
                                            target: AgentToolkitSettings.Target) throws -> Capture {
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let text = includeOCR ? try AgentOCRRecognizer.recognize(bytes) : ""
        return Capture(image: try AgentImageEncoder.encode(bytes, longEdge: longEdge, target: target), text: text)
    }

    /// Deterministic Markdown summary first, then image parts in order, then
    /// recording files. Truncation is reported instead of silently dropped.
    @MainActor
    static func write(_ items: [Item], metadata: Bool, to pasteboard: NSPasteboard,
                      expecting expected: Int) -> Bool {
        guard !items.isEmpty, pasteboard.changeCount == expected else { return false }
        var entries: [NSPasteboardItem] = []
        var files: [NSURL] = []
        var sections: [String] = []

        for (index, item) in items.enumerated() {
            switch item {
            case .capture(let capture):
                let total = capture.image.parts.count + capture.image.skippedParts
                var section = "## Capture \(index + 1)"
                if !capture.text.isEmpty { section += "\n\n" + capture.text }
                if metadata {
                    section += "\n\nBytes: \(capture.image.originalBytes) original, \(capture.image.compactBytes) compact."
                }
                if capture.image.skippedParts > 0 {
                    section += "\n\nTruncated: \(capture.image.skippedParts) of \(total) image parts omitted."
                }
                sections.append(section)
                for (partIndex, part) in capture.image.parts.enumerated() {
                    let entry = NSPasteboardItem()
                    entry.setData(part.bytes, forType: .init(part.type))
                    if total > 1 {
                        entry.setString("Capture \(index + 1), part \(partIndex + 1) of \(total)", forType: .string)
                    }
                    entries.append(entry)
                }
            case .recording(let recording):
                var section = "## Recording \(index + 1)"
                if metadata {
                    section += "\n\nBytes: \(recording.originalBytes) original, \(recording.compactBytes) compact (\(recording.codec))."
                } else {
                    section += "\n\n\(recording.compactBytes) bytes compact (\(recording.codec))."
                }
                sections.append(section)
                files.append(recording.url as NSURL)
            }
        }

        guard pasteboard.changeCount == expected else { return false }
        let text = NSPasteboardItem()
        text.setString(sections.joined(separator: "\n\n"), forType: .string)
        pasteboard.clearContents()
        var objects: [any NSPasteboardWriting] = [text]
        objects.append(contentsOf: entries)
        objects.append(contentsOf: files)
        return pasteboard.writeObjects(objects)
    }
}
