import Combine
import Foundation

/// How Grok Speech authenticates. Explicit: an error never switches modes, so billing never changes silently.
nonisolated enum GrokSTTAuthMode: String, CaseIterable, Identifiable {
    /// The xAI key saved under AI Providers (pay-as-you-go API billing).
    case apiKey
    /// The signed-in Grok CLI session in `~/.grok/auth.json` (subscription use).
    case grokCLISession

    var id: String {
        self.rawValue
    }

    var displayName: String {
        switch self {
        case .apiKey: return "xAI API key"
        case .grokCLISession: return "Grok CLI session"
        }
    }
}

extension SettingsStore {
    nonisolated static let grokSTTAuthModeDefaultsKey = "GrokSTTAuthMode"
    nonisolated static let grokCLIBinaryPathDefaultsKey = "GrokCLIBinaryPath"
    nonisolated static let grokSTTLanguageDefaultsKey = "SelectedGrokSTTLanguageCode"

    nonisolated static func grokSTTAuthMode(fromStoredValue value: String?) -> GrokSTTAuthMode {
        value.flatMap(GrokSTTAuthMode.init(rawValue:)) ?? .apiKey
    }

    /// Until the user picks, Grok Speech uses the saved xAI key, or else a Grok CLI session if one is on disk.
    nonisolated static func grokSTTAuthMode(fromStoredValue value: String?, hasAPIKey: Bool, hasCLISession: Bool) -> GrokSTTAuthMode {
        if let mode = value.flatMap(GrokSTTAuthMode.init(rawValue:)) {
            return mode
        }
        return !hasAPIKey && hasCLISession ? .grokCLISession : .apiKey
    }

    /// Cheap check for a Grok CLI session: the file exists. Parsing it is left to the credential resolver.
    nonisolated static var hasGrokCLISessionFile: Bool {
        let path = GrokCLIAuthStore().resolvePath()
        return !path.isEmpty && FileManager.default.fileExists(atPath: path)
    }

    var grokSTTAuthMode: GrokSTTAuthMode {
        get {
            if let stored = UserDefaults.standard.string(forKey: Self.grokSTTAuthModeDefaultsKey),
               let mode = GrokSTTAuthMode(rawValue: stored) { return mode }
            return Self.grokSTTAuthMode(
                fromStoredValue: nil,
                hasAPIKey: GrokSTTSharedXAIKeyStore().hasAPIKey,
                hasCLISession: Self.hasGrokCLISessionFile
            )
        }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.grokSTTAuthModeDefaultsKey)
        }
    }

    /// Saves the default sign-in once Grok Speech starts using it. The credential resolver reads only the saved
    /// choice, and saving it means adding an xAI key later never moves a Grok CLI user onto API billing.
    func saveGrokSTTAuthModeIfUnset() {
        guard UserDefaults.standard.string(forKey: Self.grokSTTAuthModeDefaultsKey) == nil else { return }
        let mode = self.grokSTTAuthMode
        let hasCredential = mode == .apiKey ? GrokSTTSharedXAIKeyStore().hasAPIKey : Self.hasGrokCLISessionFile
        guard hasCredential else { return }
        UserDefaults.standard.set(mode.rawValue, forKey: Self.grokSTTAuthModeDefaultsKey)
    }

    /// Optional absolute path to the `grok` CLI, used only to refresh an expired session.
    var grokCLIBinaryPath: String? {
        get {
            let value = UserDefaults.standard.string(forKey: Self.grokCLIBinaryPathDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value, !value.isEmpty else { return nil }
            return value
        }
        set {
            objectWillChange.send()
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: Self.grokCLIBinaryPathDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.grokCLIBinaryPathDefaultsKey)
            }
        }
    }

    /// xAI language code, or `nil` for Automatic. A first-time user gets English.
    var selectedGrokSTTLanguageCode: String? {
        get {
            guard let stored = UserDefaults.standard.string(forKey: Self.grokSTTLanguageDefaultsKey) else {
                return GrokSTTLanguage.defaultCode
            }
            guard stored != GrokSTTLanguage.automaticCode else { return nil }
            return GrokSTTLanguage.normalized(stored) ?? GrokSTTLanguage.defaultCode
        }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(
                newValue.flatMap(GrokSTTLanguage.normalized) ?? GrokSTTLanguage.automaticCode,
                forKey: Self.grokSTTLanguageDefaultsKey
            )
        }
    }
}

// MARK: - Settings backup

/// Grok Speech settings carried in a settings backup. Each value is what was saved, so `nil` means
/// "never set" and a restore leaves this Mac's value alone. No key or session token is ever included.
nonisolated struct GrokSTTBackupSettings: Codable, Equatable {
    var authMode: String?
    var cliBinaryPath: String?
    var languageCode: String?
}

extension SettingsStore {
    var grokSTTBackupSettings: GrokSTTBackupSettings {
        GrokSTTBackupSettings(
            authMode: UserDefaults.standard.string(forKey: Self.grokSTTAuthModeDefaultsKey),
            cliBinaryPath: self.grokCLIBinaryPath,
            languageCode: UserDefaults.standard.string(forKey: Self.grokSTTLanguageDefaultsKey)
        )
    }

    /// Restores only values the backup holds and this build understands.
    func restoreGrokSTT(_ backup: GrokSTTBackupSettings) {
        if let mode = backup.authMode.flatMap(GrokSTTAuthMode.init(rawValue:)) {
            self.grokSTTAuthMode = mode
        }
        if let path = backup.cliBinaryPath {
            self.grokCLIBinaryPath = path
        }
        if backup.languageCode == GrokSTTLanguage.automaticCode {
            self.selectedGrokSTTLanguageCode = nil
        } else if let code = backup.languageCode.flatMap(GrokSTTLanguage.normalized) {
            self.selectedGrokSTTLanguageCode = code
        }
    }
}
