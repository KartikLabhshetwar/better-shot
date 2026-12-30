import AppKit
import UniformTypeIdentifiers

enum DeckBatchPasteboard {
    struct Snapshot: Sendable {
        let url: URL
        let bytes: Data
        let type: String
    }

    nonisolated static func prepare(_ urls: [URL]) throws -> [Snapshot] {
        try urls.map { url in
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("BetterShot-Clipboard", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let snapshot = directory.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.copyItem(at: url, to: snapshot)
            let bytes = try Data(contentsOf: snapshot, options: .mappedIfSafe)
            let type = UTType(filenameExtension: url.pathExtension)?.identifier ?? UTType.data.identifier
            return Snapshot(url: snapshot, bytes: bytes, type: type)
        }
    }

    @MainActor
    static func write(_ snapshots: [Snapshot], to pasteboard: NSPasteboard, expecting changeCount: Int) -> Int? {
        guard !snapshots.isEmpty, pasteboard.changeCount == changeCount else { return nil }
        let items = snapshots.map { snapshot in
            let item = NSPasteboardItem()
            item.setString(snapshot.url.absoluteString, forType: .fileURL)
            if UTType(snapshot.type)?.conforms(to: .image) == true {
                item.setData(snapshot.bytes, forType: .init(snapshot.type))
                if snapshot.type != UTType.tiff.identifier {
                    item.setDataProvider(TIFFProvider(bytes: snapshot.bytes), forTypes: [.tiff])
                }
            }
            return item
        }
        guard pasteboard.changeCount == changeCount else { return nil }
        let ownedChangeCount = pasteboard.clearContents()
        return pasteboard.writeObjects(items) ? ownedChangeCount : nil
    }
}

private final class TIFFProvider: NSObject, NSPasteboardItemDataProvider {
    private let bytes: Data

    nonisolated init(bytes: Data) {
        self.bytes = bytes
    }

    nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                               provideDataForType type: NSPasteboard.PasteboardType) {
        if let tiff = NSBitmapImageRep(data: bytes)?.tiffRepresentation {
            item.setData(tiff, forType: type)
        }
    }
}
