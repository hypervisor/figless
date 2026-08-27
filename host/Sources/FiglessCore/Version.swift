import Foundation

public enum FiglessVersion {
    public static let current = "0.1.0"

    /// Bumped when the zsh integration's wire protocol changes in a way the app
    /// cares about. `figless doctor` compares this against what a connected
    /// shell reported so a stale `.zshrc` shows up as a diagnostic rather than
    /// as mysteriously broken completion.
    public static let shellIntegration = "3"
}
