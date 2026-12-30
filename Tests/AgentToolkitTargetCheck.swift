import Foundation

@main
struct AgentToolkitTargetCheck {
    static func main() {
        // Storage IDs are stable and lowercase, never shown to users.
        precondition(AgentToolkitSettings.Target.allCases.count == 5)
        precondition(AgentToolkitSettings.Target.generic.rawValue == "generic")
        precondition(AgentToolkitSettings.Target.claude.rawValue == "claude")
        precondition(AgentToolkitSettings.Target.codex.rawValue == "codex")
        precondition(AgentToolkitSettings.Target.gemini.rawValue == "gemini")
        precondition(AgentToolkitSettings.Target.custom.rawValue == "custom")
        precondition(Set(AgentToolkitSettings.Target.allCases.map(\.rawValue)).count == 5,
                     "storage IDs must be unique")

        // Display names are user-facing and separate from storage.
        precondition(AgentToolkitSettings.Target.generic.displayName == "Generic AI")
        precondition(AgentToolkitSettings.Target.claude.displayName == "Claude")
        precondition(AgentToolkitSettings.Target.codex.displayName == "Codex")
        precondition(AgentToolkitSettings.Target.gemini.displayName == "Gemini")
        precondition(AgentToolkitSettings.Target.custom.displayName == "Custom")

        // Current builds round-trip their own storage IDs.
        for target in AgentToolkitSettings.Target.allCases {
            precondition(AgentToolkitSettings.Target(persistedValue: target.rawValue) == target,
                         "storage ID \(target.rawValue) must resolve back to its case")
        }

        // Legacy display-string values migrate to the right case on read.
        precondition(AgentToolkitSettings.Target(persistedValue: "Generic LLM") == .generic)
        precondition(AgentToolkitSettings.Target(persistedValue: "Claude") == .claude)
        precondition(AgentToolkitSettings.Target(persistedValue: "Codex") == .codex)
        precondition(AgentToolkitSettings.Target(persistedValue: "Gemini") == .gemini)
        precondition(AgentToolkitSettings.Target(persistedValue: "Custom") == .custom)

        // Legacy values normalize to canonical lowercase storage IDs on write-back.
        precondition(AgentToolkitSettings.Target(persistedValue: "Generic LLM")?.rawValue == "generic")
        precondition(AgentToolkitSettings.Target(persistedValue: "Claude")?.rawValue == "claude")

        // Unknown values stay nil so callers fall back to the default.
        precondition(AgentToolkitSettings.Target(persistedValue: "GPT") == nil)
        precondition(AgentToolkitSettings.Target(persistedValue: "") == nil)

        print("Agent targets: stable IDs, display names, and legacy persisted-value migration verified.")
    }
}
