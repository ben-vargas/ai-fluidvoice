import Foundation

nonisolated protocol GrokSTTCredentialResolving: Sendable {
    /// True when the *selected mode's* credential source is configured
    /// (API-key mode: the xAI key from AI Providers is present; CLI-session mode: store readable with a `key`).
    /// Must not become false merely because the token is expired or the network is down.
    @MainActor var isSourceConfigured: Bool { get }

    /// True when requests will go to Cursor. Reads the CLI's session file, so not for every preview tick.
    var usesCursorSession: Bool { get }

    func resolveCredential() async throws -> GrokSTTCredential

    /// 401 recovery for CLI sessions: one other unexpired entry. Never refresh. Never used for API keys.
    func resolveCredentialAfterUnauthorized(rejectedBearerFingerprint: String) async throws -> GrokSTTCredential
}

nonisolated extension GrokSTTCredentialResolving {
    var usesCursorSession: Bool {
        false
    }
}
