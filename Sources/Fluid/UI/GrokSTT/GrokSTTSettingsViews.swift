import SwiftUI

/// The speech model page owns this value. Leaving the page discards it without changing billing.
struct GrokCredentialDraft: Equatable {
    var mode: GrokSTTAuthMode
    var cliPath: String

    init(settings: SettingsStore) {
        self.mode = settings.grokSTTAuthMode
        self.cliPath = settings.grokCLIBinaryPath ?? ""
    }

    func isReady(hasKey: @autoclosure () -> Bool, cliStatus: GrokCLISessionStatus) -> Bool {
        self.mode == .apiKey ? hasKey() : cliStatus.canAttemptSignIn
    }

    /// Whether applying this would change anything. The CLI path only counts in CLI mode.
    func changes(_ settings: SettingsStore) -> Bool {
        guard self.mode == settings.grokSTTAuthMode else { return true }
        return self.mode == .grokCLISession
            && self.cliPath.trimmingCharacters(in: .whitespacesAndNewlines) != (settings.grokCLIBinaryPath ?? "")
    }

    func apply(to settings: SettingsStore) {
        settings.grokSTTAuthMode = self.mode
        if self.mode == .grokCLISession { settings.grokCLIBinaryPath = self.cliPath }
    }
}

/// Credentials for Grok Speech, shown on the speech model page while Grok is chosen there.
/// The API key itself lives under AI Providers; this only picks how Grok Speech signs in.
struct GrokSTTCredentialsPanel: View {
    let theme: AppTheme
    @Binding var draft: GrokCredentialDraft
    var onCLIStatusChange: (GrokCLISessionStatus) -> Void = { _ in }

    @State private var cliStatus: GrokCLISessionStatus = .missing
    @State private var statusRequest = UUID()

    /// Cheap check for the Activate button: no network, and no auth.json parse on each render.
    static func canActivate(_ model: SettingsStore.SpeechModel) -> Bool {
        guard model == .grokSTT else { return true }
        switch SettingsStore.shared.grokSTTAuthMode {
        case .apiKey:
            return GrokSTTSharedXAIKeyStore().hasAPIKey
        case .grokCLISession:
            return SettingsStore.hasGrokCLISessionFile
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Sign in with", selection: self.$draft.mode) {
                ForEach(GrokSTTAuthMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)

            switch self.draft.mode {
            case .apiKey:
                self.statusRow(
                    isReady: GrokSTTSharedXAIKeyStore().hasAPIKey,
                    readyText: GrokSTTSettingsCopy.apiKeyConfigured,
                    missingText: GrokSTTSettingsCopy.apiKeyMissing
                )
                self.note(GrokSTTSettingsCopy.apiKeyBilling + " " + GrokSTTSettingsCopy.sharedKeyRemoval)
            case .grokCLISession:
                HStack {
                    self.statusRow(isReady: self.cliStatusIsReady, readyText: self.cliStatusText, missingText: self.cliStatusText)
                    Button("Recheck") { self.refreshCLIStatus() }
                        .controlSize(.small)
                        .help("Read your sign-in status again after running grok in Terminal.")
                }
                self.note(GrokSTTSettingsCopy.cliSessionExperimental)
                if self.showsCursorSession { self.note(GrokSTTSettingsCopy.cursorSession) }
                TextField("grok CLI path (optional, for session refresh)", text: self.$draft.cliPath)
                    .textFieldStyle(.roundedBorder)
                    .font(self.theme.typography.bodySmall)
                    .frame(maxWidth: 420)
            }

            self.note(GrokSTTSettingsCopy.clientKeyDeviation)
            if !self.showsCursorSession { self.note(GrokSTTSettingsCopy.meetingLanguageFallback) }
        }
        .padding(.top, 4)
        .onAppear {
            self.refreshCLIStatus()
        }
        .onChange(of: self.draft.mode) { _, _ in self.refreshCLIStatus() }
        .onDisappear { self.statusRequest = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            self.refreshCLIStatus()
        }
    }

    private var showsCursorSession: Bool {
        if self.draft.mode == .grokCLISession, case .available(_, _, viaCursor: true) = self.cliStatus { return true }
        return false
    }

    private var cliStatusIsReady: Bool {
        if case .available(_, expired: false, _) = self.cliStatus { return true }
        return false
    }

    private var cliStatusText: String {
        switch self.cliStatus {
        case .missing:
            return "No Grok CLI session found. Sign in with the grok CLI (or Grok Build) first."
        case .unreadable, .parseFailed:
            return "Couldn't read your Grok CLI session file."
        case .empty:
            return "Your Grok CLI session file has no usable sign-in."
        case let .available(email, expired, viaCursor):
            let account = email.map { " for \($0)" } ?? ""
            let origin = viaCursor ? ", signed in through Cursor" : ""
            return expired
                ? "Session found\(account)\(origin), but it has expired. FluidVoice will try to refresh it with the grok CLI."
                : "Session found\(account)\(origin)."
        }
    }

    private func refreshCLIStatus() {
        let request = UUID()
        self.statusRequest = request
        self.onCLIStatusChange(.missing)
        guard self.draft.mode == .grokCLISession else { return }
        Task { @MainActor in
            let status = await Task.detached(priority: .userInitiated) { GrokCLIAuthStore().sessionStatus() }.value
            guard self.statusRequest == request else { return }
            self.cliStatus = status
            self.onCLIStatusChange(status)
        }
    }

    private func statusRow(isReady: Bool, readyText: String, missingText: String) -> some View {
        Label(
            isReady ? readyText : missingText,
            systemImage: isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
        .font(self.theme.typography.bodySmall)
        .foregroundStyle(isReady ? Color.fluidGreen : .orange)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(self.theme.typography.caption)
            .foregroundStyle(self.theme.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}
