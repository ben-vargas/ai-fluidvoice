import Foundation

nonisolated struct GrokSTTCredentialResolverDependencies {
    var authMode: @Sendable () -> GrokSTTAuthMode
    var apiKeyStore: any GrokSTTAPIKeyStoring
    var authStore: GrokCLIAuthStore
    var binaryLocator: any GrokCLIBinaryLocating
    var refresh: any GrokCLIRefreshing
    var refreshWaitBudget: TimeInterval
    var processEnvironment: @Sendable () -> [String: String]

    static func production() -> GrokSTTCredentialResolverDependencies {
        let fileSystem = GrokSTTFoundationFileSystem()
        let environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
        let homeDirectory: @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser }
        let now: @Sendable () -> Date = { Date() }
        return GrokSTTCredentialResolverDependencies(
            authMode: {
                SettingsStore.grokSTTAuthMode(fromStoredValue: UserDefaults.standard.string(
                    forKey: SettingsStore.grokSTTAuthModeDefaultsKey
                ))
            },
            apiKeyStore: GrokSTTSharedXAIKeyStore(),
            authStore: GrokCLIAuthStore(
                fileSystem: fileSystem,
                environment: environment,
                homeDirectory: homeDirectory,
                now: now
            ),
            binaryLocator: GrokCLIBinaryLocator(
                fileSystem: fileSystem,
                homeDirectory: homeDirectory,
                userOverride: {
                    UserDefaults.standard.string(forKey: SettingsStore.grokCLIBinaryPathDefaultsKey)
                }
            ),
            refresh: GrokCLIRefreshDelegate(),
            refreshWaitBudget: 8,
            processEnvironment: environment
        )
    }
}

/// v1 credential resolver. Explicit auth mode: API key XOR Grok CLI session. Errors never switch billing modes.
final nonisolated class GrokSTTCredentialResolver: GrokSTTCredentialResolving, @unchecked Sendable {
    static let shared = GrokSTTCredentialResolver()

    private let dependencies: GrokSTTCredentialResolverDependencies
    private let lock = NSLock()
    private var inFlightRefresh: Task<Void, Error>?
    private var inFlightRefreshID: UUID?
    /// xAI sign-ins that xAI refused although they hadn't expired. Avoided while the file has another one.
    /// Refused Cursor ones aren't kept: forgetting them can only leave a meeting on this Mac.
    private var refusedByXAI: Set<String> = []

    init(dependencies: GrokSTTCredentialResolverDependencies = .production()) {
        self.dependencies = dependencies
    }

    @MainActor
    var isSourceConfigured: Bool {
        switch self.dependencies.authMode() {
        case .apiKey:
            return self.dependencies.apiKeyStore.hasAPIKey
        case .grokCLISession:
            return self.dependencies.authStore.hasReadableKey()
        }
    }

    var usesCursorSession: Bool {
        guard self.dependencies.authMode() == .grokCLISession else { return false }
        guard let entries = try? self.dependencies.authStore.loadEntries() else { return false }
        return self.pick(from: entries)?.service.isCursor == true
    }

    func resolveCredential() async throws -> GrokSTTCredential {
        let credential: GrokSTTCredential
        switch self.dependencies.authMode() {
        case .apiKey:
            credential = try await self.resolveAPIKey()
        case .grokCLISession:
            credential = try await self.resolveCLISession()
        }
        GrokSTTLog.info("credentialSource=\(credential.source.rawValue) service=\(credential.service.isCursor ? "cursor" : "xai")")
        return credential
    }

    func resolveCredentialAfterUnauthorized(rejectedBearerFingerprint: String) async throws -> GrokSTTCredential {
        guard self.dependencies.authMode() == .grokCLISession else {
            throw GrokSTTError.unauthorized
        }
        // Recovery uses only sign-ins that haven't expired: it never waits for a refresh.
        let store = self.dependencies.authStore
        let entries = try self.loadEntries()
        if entries.contains(where: { !$0.service.isCursor && Self.matches($0, [rejectedBearerFingerprint]) }) {
            self.lock.withLock { _ = self.refusedByXAI.insert(rejectedBearerFingerprint) }
        }
        let refused = self.lock.withLock { self.refusedByXAI }
        let usable = entries.filter { !$0.isExpired && !Self.matches($0, refused) }
        guard let picked = store.pick(from: usable, previousKeys: [:], exclude: rejectedBearerFingerprint) else {
            throw GrokSTTError.unauthorized
        }
        // Settings name Cursor while it is the preferred sign-in, so its refusal must not send audio to xAI.
        guard picked.service.isCursor || self.pick(from: entries)?.service.isCursor != true else {
            throw GrokSTTError.unauthorized
        }
        return store.credential(from: picked)
    }

    /// The store's choice among the sign-ins xAI hasn't refused, if there are any. With a refused one set aside,
    /// one that works now comes before one that needs a refresh.
    private func pick(from entries: [GrokCLIAuthLoadedEntry], previousKeys: [String: String] = [:]) -> GrokCLIAuthLoadedEntry? {
        let refused = self.lock.withLock { self.refusedByXAI }
        var usable = entries.filter { !Self.matches($0, refused) }
        if usable.isEmpty {
            usable = entries
        } else if usable.count < entries.count, usable.contains(where: { !$0.isExpired }) {
            usable.removeAll(where: \.isExpired)
        }
        return self.dependencies.authStore.pick(from: usable, previousKeys: previousKeys, exclude: nil)
    }

    private static func matches(_ entry: GrokCLIAuthLoadedEntry, _ fingerprints: Set<String>) -> Bool {
        fingerprints.contains { GrokSTTCredential.matchesRejectedBearer(entry.entry.key, rejected: $0) }
    }

    private func resolveAPIKey() async throws -> GrokSTTCredential {
        guard let key = await self.dependencies.apiKeyStore.loadAPIKey(), !key.isEmpty else {
            throw GrokSTTError.noCredentialConfigured
        }
        return GrokSTTCredential(
            bearer: key,
            source: .apiKey,
            expiresAt: nil,
            accountLabel: nil
        )
    }

    private func loadEntries() throws -> [GrokCLIAuthLoadedEntry] {
        do {
            return try self.dependencies.authStore.loadEntries()
        } catch let error as GrokSTTError where error == .grokStoreParseFailed || error == .grokStoreUnreadable {
            throw error
        } catch {
            throw GrokSTTError.noCredentialConfigured
        }
    }

    private func resolveCLISession() async throws -> GrokSTTCredential {
        let store = self.dependencies.authStore
        let entries = try self.loadEntries()
        guard let picked = self.pick(from: entries) else { throw GrokSTTError.noCredentialConfigured }
        self.forgetRefusals(ifUsing: picked)
        if !picked.isExpired {
            return store.credential(from: picked)
        }

        let previous = store.keySnapshot(from: entries)
        do {
            try await self.refreshCLISession(authPath: store.resolvePath())
        } catch {
            guard let refused = self.liveRefusedEntry(in: entries) else { throw error }
            return store.credential(from: refused)
        }

        let refreshed = (try? store.loadEntries()) ?? []
        if let next = self.pick(from: refreshed, previousKeys: previous), !next.isExpired {
            self.forgetRefusals(ifUsing: next)
            return store.credential(from: next)
        }
        guard let refused = self.liveRefusedEntry(in: refreshed) else { throw GrokSTTError.grokSessionExpired }
        return store.credential(from: refused)
    }

    /// `pick` returns a refused sign-in only when every one was refused, so they all get another chance.
    private func forgetRefusals(ifUsing entry: GrokCLIAuthLoadedEntry) {
        self.lock.withLock {
            if Self.matches(entry, self.refusedByXAI) { self.refusedByXAI = [] }
        }
    }

    /// The last resort when nothing else can be renewed. xAI may have refused it only for a moment. Not with a
    /// Cursor sign-in in the file: everything else then expects audio to go to Cursor.
    private func liveRefusedEntry(in entries: [GrokCLIAuthLoadedEntry]) -> GrokCLIAuthLoadedEntry? {
        guard !entries.contains(where: \.service.isCursor) else { return nil }
        let refused = self.lock.withLock { self.refusedByXAI }
        let live = entries.filter { !$0.isExpired && Self.matches($0, refused) }
        return self.dependencies.authStore.pick(from: live, previousKeys: [:], exclude: nil)
    }

    private func refreshCLISession(authPath: String) async throws {
        let task: Task<Void, Error> = self.lock.withLock {
            if let inFlight = self.inFlightRefresh {
                return inFlight
            }
            let spawned = Task<Void, Error>.detached { [dependencies] in
                let executable = try dependencies.binaryLocator.locate()
                try await dependencies.refresh.refreshSession(
                    executable: executable,
                    authPath: authPath,
                    environment: dependencies.processEnvironment()
                )
            }
            let refreshID = UUID()
            self.inFlightRefresh = spawned
            self.inFlightRefreshID = refreshID
            Task.detached { [weak self] in
                _ = try? await spawned.value
                guard let self else { return }
                self.lock.withLock {
                    guard self.inFlightRefreshID == refreshID else { return }
                    self.inFlightRefresh = nil
                    self.inFlightRefreshID = nil
                }
            }
            return spawned
        }

        try await self.awaitRefresh(task)
    }

    private func awaitRefresh(_ task: Task<Void, Error>) async throws {
        let budget = max(self.dependencies.refreshWaitBudget, 0)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = FirstWinsResumeBox()
            Task.detached {
                do {
                    try await task.value
                    box.resume(continuation, result: .success(()))
                } catch {
                    box.resume(continuation, result: .failure(error))
                }
            }
            Task.detached {
                let nanoseconds = UInt64(budget * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                box.resume(continuation, result: .failure(GrokSTTError.refreshInProgress))
            }
        }
    }
}

private final nonisolated class FirstWinsResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<Void, Error>, result: Result<Void, Error>) {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.resumed else { return }
        self.resumed = true
        continuation.resume(with: result)
    }
}
