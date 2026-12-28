/// Only commands with a special PTY format need a recipe. The host must
/// also match the driver's own compiled manifest before sending any keys.
package enum AgentSetupRecipe: String, Sendable, CaseIterable {
    case singleKeyInstall = "curl -fsSL https://pi.dev/install.sh | sh"
    case installerBar = "curl -fsSL https://opencode.ai/install | bash"
    case nativeUpgrade = "kimi upgrade --yes"
    case transferUpdate = "devin update"
    case percentUpdate = "kiro-cli update"
    case versionUpdate = "agy update"

    package var redrawsUpdate: Bool {
        self == .transferUpdate || self == .percentUpdate || self == .nativeUpgrade
    }
}
