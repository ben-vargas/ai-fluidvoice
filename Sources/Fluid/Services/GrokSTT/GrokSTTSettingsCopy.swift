import Foundation

/// Voice Engine copy for Grok Speech (xAI), kept in one place so the settings UI and tests agree.
nonisolated enum GrokSTTSettingsCopy {
    static let badge = "Cloud · Experimental"

    static var languageSupport: String {
        "\(GrokSTTLanguage.codes.count) Languages (Select or Auto)"
    }

    static let cardDescription =
        "Live cloud dictation from xAI. Dictation and file audio is sent to xAI (api.x.ai/v1/stt), or to Cursor if that " +
        "is how the grok CLI signed you in. Meeting audio goes to xAI, or stays on this Mac with a Cursor sign-in. " +
        "This is opt-in and not local-first."

    static let meetingLanguageFallback =
        "Meetings in a language Grok doesn't support are transcribed on this Mac instead."

    static let apiKeyConfigured = "Using the xAI key saved under Cloud AI Providers."
    static let apiKeyMissing = "No xAI key yet. Add one under Cloud AI Providers, then come back to activate."

    static let apiKeyBilling =
        "Billed to your xAI API account at xAI's published speech-to-text rates."

    static let sharedKeyRemoval =
        "Removing the xAI provider under Cloud AI Providers also turns off Grok Speech."

    static let cliSessionExperimental =
        "Uses your signed-in Grok CLI session (~/.grok/auth.json), read-only. xAI does not document this token for " +
        "speech-to-text, so it may stop working. FluidVoice never writes that file."

    static let cursorSession =
        "The grok CLI signed you in through Cursor, so dictation and file audio is sent to Cursor (api2.cursor.sh) " +
        "instead of xAI. Meetings are transcribed on this Mac, and Custom Dictionary words aren't sent as hints."

    @MainActor
    static var fileUpload: String {
        // Renewing the CLI's sign-in during the upload can change the service.
        let destination = if GrokSTTSavedSignIn.usesCursor {
            "Cursor (or to xAI, if the grok CLI signs you in there)"
        } else if SettingsStore.shared.grokSTTAuthMode == .grokCLISession {
            "xAI (or to Cursor, if that is how the grok CLI signs you in)"
        } else {
            "xAI"
        }
        return "Grok will send the audio to \(destination) for transcription. Speaker labeling runs on this Mac."
    }

    static let dictionaryTraining =
        "Grok can't learn from recordings. With an xAI sign-in it uses your saved words as hints. Type the wrong versions here, or " +
        "switch to a local speech model to record your pronunciation."

    static let clientKeyDeviation =
        "xAI recommends proxying WebSockets instead of using keys in client apps. FluidVoice sends your own key or " +
        "CLI token directly from this Mac. Don't use a team-shared key."
}

extension DictionaryWordWizardStep {
    /// Learning from recordings needs a local engine; with a cloud engine the word is typed instead.
    func available(with model: SettingsStore.SpeechModel) -> DictionaryWordWizardStep {
        self == .recording && model.isCloudEngine ? .manual : self
    }

    /// Where to be when this step may have stopped being available: here, or back at the word.
    func orSpelling(with model: SettingsStore.SpeechModel) -> DictionaryWordWizardStep {
        self.available(with: model) == self ? self : .spelling
    }
}
