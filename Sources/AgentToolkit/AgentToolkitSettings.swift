import Foundation
import UniformTypeIdentifiers

/// Off-by-default preferences for the Agent Toolkit, which prepares compact
/// derived copies of captures for language-model paste targets. Agent output
/// never rewrites raw masters, the library, or normal exports.
enum AgentToolkitSettings {
    static let enabledKey = "agentToolkit.enabled"
    static let longEdgeKey = "agentToolkit.longEdge"
    static let includeOCRKey = "agentToolkit.includeOCR"
    static let includeMetadataKey = "agentToolkit.includeMetadata"
    static let targetKey = "agentToolkit.target"

    static let defaultLongEdge = 1568

    /// Paste destinations for the Agent Toolkit. Raw values are stable
    /// lowercase storage IDs, never shown to users; `displayName` is the
    /// user-facing name. Builds before storage IDs persisted the display
    /// name, so reads migrate through `init(persistedValue:)`.
    enum Target: String, CaseIterable {
        case generic = "generic"
        case claude = "claude"
        case codex = "codex"
        case gemini = "gemini"
        case custom = "custom"

        /// User-facing name in Settings and the deck.
        var displayName: String {
            switch self {
            case .generic: "Generic AI"
            case .claude: "Claude"
            case .codex: "Codex"
            case .gemini: "Gemini"
            case .custom: "Custom"
            }
        }

        /// Display names persisted by builds before stable storage IDs.
        private static let legacyPersistedNames: [String: Target] = [
            "Generic LLM": .generic,
            "Claude": .claude,
            "Codex": .codex,
            "Gemini": .gemini,
            "Custom": .custom
        ]

        /// Resolves a persisted value: a stable storage ID directly, or a
        /// legacy display name migrated to its case. Unknown values are nil.
        init?(persistedValue: String) {
            if let matched = Self(rawValue: persistedValue) ?? Self.legacyPersistedNames[persistedValue] {
                self = matched
            } else {
                return nil
            }
        }

        /// Containers beyond JPEG and PNG that this destination reliably
        /// accepts. JPEG and PNG are always tried when ImageIO can write them;
        /// these are offered only when the destination also takes them.
        nonisolated var additionalCodecs: [UTType] {
            switch self {
            case .generic: []
            case .claude, .codex: [.webP]
            case .gemini, .custom: [.webP, .heic]
            }
        }
    }
}
