import Foundation

/// Stable homes for Agent Toolkit derivatives. They are new files derived
/// from a master, never rewrites of it, and they outlive the capture deck so
/// a pasted file reference keeps working after the card is dismissed.
enum AgentDerivativeStore {
    nonisolated static let directory: URL = {
        if ProcessInfo.processInfo.environment["BETTERSHOT_TESTING"] == "1" {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("BetterShotAgentTests-\(UUID().uuidString)")
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("BetterShot/agent", isDirectory: true)
    }()

    /// One compact MP4 name per master; a later copy of the same master
    /// replaces the earlier derivative instead of accumulating files.
    nonisolated static func videoDestination(forMaster master: URL) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = master.deletingPathExtension().lastPathComponent + "-agent"
        let candidate = directory.appendingPathComponent(base).appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: candidate)
        return candidate
    }
}
