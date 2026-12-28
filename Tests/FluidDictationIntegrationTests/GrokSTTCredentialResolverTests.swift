@testable import FluidVoice_Debug
import XCTest

final class GrokSTTCredentialResolverTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/test")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let authPath = "/Users/test/.grok/auth.json"

    func testAPIKeyModeNeverReadsCLIStore() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.explodeOnRead = true
        let apiKeys = InMemoryGrokSTTAPIKeyStore(key: "xai-stt-test-key")
        let resolver = self.makeResolver(
            mode: .apiKey,
            apiKeys: apiKeys,
            files: files,
            refresh: CountingGrokCLIRefresh()
        )
        let credential = try await resolver.resolveCredential()
        XCTAssertEqual(credential.source, .apiKey)
        XCTAssertEqual(credential.bearer, "xai-stt-test-key")
        XCTAssertNil(credential.expiresAt)
    }

    func testCLIModeDoesNotFallBackToAPIKey() async {
        let files = MemoryGrokSTTFileSystem()
        let apiKeys = InMemoryGrokSTTAPIKeyStore(key: "xai-stt-test-key")
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: apiKeys,
            files: files,
            refresh: CountingGrokCLIRefresh()
        )
        do {
            _ = try await resolver.resolveCredential()
            XCTFail("CLI mode must not silently use the API key")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .noCredentialConfigured)
        }
    }

    func testAPIKeyMode401RecoveryDoesNotSwitchToCLI() async {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.sessionJSON(key: "cli-bearer", expiresFromNow: 3600)
        let apiKeys = InMemoryGrokSTTAPIKeyStore(key: "xai-stt-test-key")
        let resolver = self.makeResolver(
            mode: .apiKey,
            apiKeys: apiKeys,
            files: files,
            refresh: CountingGrokCLIRefresh()
        )
        do {
            _ = try await resolver.resolveCredentialAfterUnauthorized(
                rejectedBearerFingerprint: GrokSTTCredential.fingerprint("xai-stt-test-key")
            )
            XCTFail("API key mode must not recover via CLI")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .unauthorized)
        }
    }

    func testUnauthorizedPicksOneAlternateAndNeverRefreshes() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.twoSessionJSON()
        let refresh = CountingGrokCLIRefresh()
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: refresh
        )
        let credential = try await resolver.resolveCredentialAfterUnauthorized(
            rejectedBearerFingerprint: GrokSTTCredential.fingerprint("first-bearer")
        )
        XCTAssertEqual(credential.source, .grokCLISession)
        XCTAssertEqual(credential.bearer, "second-bearer")
        XCTAssertEqual(refresh.spawnCount, 0)
    }

    func testUnauthorizedRecoveryPicksUnexpiredAlternateOverExpiredSelfConsistent() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.rejectedExpiredConsistentAndLiveMismatchedJSON()
        let refresh = CountingGrokCLIRefresh()
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: refresh
        )
        let credential = try await resolver.resolveCredentialAfterUnauthorized(
            rejectedBearerFingerprint: GrokSTTCredential.fingerprint("rejected-bearer")
        )
        XCTAssertEqual(credential.source, .grokCLISession)
        XCTAssertEqual(credential.bearer, "live-mismatch")
        // The next request keeps the one that works instead of refreshing the expired one.
        let next = try await resolver.resolveCredential()
        XCTAssertEqual(next.bearer, "live-mismatch")
        XCTAssertEqual(refresh.spawnCount, 0)
    }

    func testRefreshIsSingleFlightAndNeverTerminates() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.sessionJSON(key: "expired-bearer", expiresFromNow: 100)
        files.executables.insert("/Users/test/.grok/bin/grok")
        let refresh = CountingGrokCLIRefresh()
        refresh.delay = 0.25
        refresh.onRefresh = { files.files[self.authPath] = self.sessionJSON(key: "fresh-bearer", expiresFromNow: 3600) }
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: refresh,
            refreshWaitBudget: 2
        )

        async let first = resolver.resolveCredential()
        async let second = resolver.resolveCredential()
        let credentials = try await [first, second]
        XCTAssertEqual(Set(credentials.map(\.bearer)), ["fresh-bearer"])
        XCTAssertEqual(refresh.spawnCount, 1)
        XCTAssertFalse(refresh.terminateCalled)
    }

    func testRefreshTimeoutLeavesChildRunning() async {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.sessionJSON(key: "expired-bearer", expiresFromNow: 100)
        files.executables.insert("/Users/test/.grok/bin/grok")
        let refresh = CountingGrokCLIRefresh()
        refresh.delay = 2
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: refresh,
            refreshWaitBudget: 0.05
        )
        do {
            _ = try await resolver.resolveCredential()
            XCTFail("Expected refreshInProgress")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .refreshInProgress)
        }
        XCTAssertEqual(refresh.spawnCount, 1)
        XCTAssertTrue(refresh.isRunning)
        XCTAssertFalse(refresh.terminateCalled)
    }

    @MainActor
    func testIsSourceConfiguredWithExpiredStoreOrAPIKey() {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.sessionJSON(key: "expired-bearer", expiresFromNow: 100)
        let withStore = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: CountingGrokCLIRefresh()
        )
        XCTAssertTrue(withStore.isSourceConfigured)

        let withKey = self.makeResolver(
            mode: .apiKey,
            apiKeys: InMemoryGrokSTTAPIKeyStore(key: "xai-stt-test-key"),
            files: MemoryGrokSTTFileSystem(),
            refresh: CountingGrokCLIRefresh()
        )
        XCTAssertTrue(withKey.isSourceConfigured)

        let neither = self.makeResolver(
            mode: .apiKey,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: MemoryGrokSTTFileSystem(),
            refresh: CountingGrokCLIRefresh()
        )
        XCTAssertFalse(neither.isSourceConfigured)
    }

    @MainActor
    func testIsSourceConfiguredIgnoresTheOtherMode() {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.sessionJSON(key: "cli-bearer", expiresFromNow: 3600)

        let apiKeyModeStoreOnly = self.makeResolver(
            mode: .apiKey,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: CountingGrokCLIRefresh()
        )
        XCTAssertFalse(apiKeyModeStoreOnly.isSourceConfigured)

        let cliModeKeyOnly = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(key: "xai-stt-test-key"),
            files: MemoryGrokSTTFileSystem(),
            refresh: CountingGrokCLIRefresh()
        )
        XCTAssertFalse(cliModeKeyOnly.isSourceConfigured)
    }

    func testExpiredSelfConsistentTriggersRefreshInsteadOfMismatchedLiveEntry() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.expiredConsistentAndLiveMismatchedJSON()
        files.executables.insert("/Users/test/.grok/bin/grok")
        let refresh = CountingGrokCLIRefresh()
        refresh.onRefresh = {
            files.files[self.authPath] = self.sessionJSON(key: "fresh-consistent", expiresFromNow: 3600)
        }
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: refresh
        )
        let credential = try await resolver.resolveCredential()
        XCTAssertEqual(credential.bearer, "fresh-consistent")
        XCTAssertEqual(credential.source, .grokCLISession)
        XCTAssertEqual(refresh.spawnCount, 1)
    }

    /// A current CLI can answer the refresh of an old xAI sign-in with a Cursor one.
    func testRefreshThatEndsInACursorSessionIsUsedAsOne() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = self.sessionJSON(key: "old-xai", expiresFromNow: -3600)
        files.executables.insert("/Users/test/.grok/bin/grok")
        let refresh = CountingGrokCLIRefresh()
        refresh.onRefresh = {
            files.files[self.authPath] = Data(#"{"cursor::session":{"key":"cursor-token","oidc_issuer":"https://cursor.com"}}"#.utf8)
        }
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: refresh
        )
        XCTAssertFalse(resolver.usesCursorSession)
        let credential = try await resolver.resolveCredential()
        XCTAssertEqual(credential.bearer, "cursor-token")
        XCTAssertTrue(credential.service.isCursor)
        XCTAssertTrue(resolver.usesCursorSession)
    }

    /// Both sign-ins stay in the file, so the next request must not start with the refused one again.
    func testRefusedXAISignInGivesWayToTheCursorOne() async throws {
        let files = MemoryGrokSTTFileSystem()
        let cursor = #"{"cursor::session":{"key":"cursor-token","oidc_issuer":"https://cursor.com"},"#
        let both = { (xai: String) in
            Data(cursor.utf8) + self.sessionJSON(key: xai, expiresFromNow: 3600).drop { $0 != UInt8(ascii: "\"") }
        }
        files.files[self.authPath] = both("refused")
        let resolver = self.makeResolver(
            mode: .grokCLISession,
            apiKeys: InMemoryGrokSTTAPIKeyStore(),
            files: files,
            refresh: CountingGrokCLIRefresh()
        )
        let first = try await resolver.resolveCredential()
        XCTAssertEqual(first.bearer, "refused")
        XCTAssertFalse(resolver.usesCursorSession)

        let recovered = try await resolver.resolveCredentialAfterUnauthorized(rejectedBearerFingerprint: first.bearerFingerprint)
        XCTAssertTrue(recovered.service.isCursor)
        XCTAssertTrue(resolver.usesCursorSession)
        let next = try await resolver.resolveCredential()
        XCTAssertEqual(next.bearer, "cursor-token")

        // Cursor refusing its own doesn't bring back the one xAI refused, so meetings stay on this Mac.
        do {
            _ = try await resolver.resolveCredentialAfterUnauthorized(rejectedBearerFingerprint: next.bearerFingerprint)
            XCTFail("both were refused")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .unauthorized)
        }
        XCTAssertTrue(resolver.usesCursorSession)

        // A new xAI sign-in is preferred again, and a refused one is still tried when nothing else is left.
        files.files[self.authPath] = both("renewed")
        XCTAssertFalse(resolver.usesCursorSession)
        files.files[self.authPath] = self.sessionJSON(key: "refused", expiresFromNow: 3600)
        let only = try await resolver.resolveCredential()
        XCTAssertEqual(only.bearer, "refused")
    }

    /// xAI can refuse a sign-in for a moment. It must stay usable once the other one can't be renewed.
    func testRefusedSignInIsTheLastResort() async throws {
        let files = MemoryGrokSTTFileSystem()
        let session = { (key: String, client: String, expires: TimeInterval) in
            String(bytes: self.sessionJSON(key: key, expiresFromNow: expires), encoding: .utf8)?
                .replacingOccurrences(of: "client-a", with: client).dropFirst().dropLast(2) ?? ""
        }
        let write = { (sessions: [Substring]) in
            files.files[self.authPath] = Data("{\(sessions.joined(separator: ","))}".utf8)
        }
        files.executables.insert("/Users/test/.grok/bin/grok")
        let refresh = CountingGrokCLIRefresh()
        let resolver = self.makeResolver(
            mode: .grokCLISession, apiKeys: InMemoryGrokSTTAPIKeyStore(), files: files, refresh: refresh
        )
        write([session("first", "one", 3600), session("second", "two", 3600)])
        let recovered = try await resolver.resolveCredentialAfterUnauthorized(
            rejectedBearerFingerprint: GrokSTTCredential.fingerprint("first")
        )
        XCTAssertEqual(recovered.bearer, "second")

        // The other one expires, and the CLI doesn't renew it.
        write([session("first", "one", 3600), session("second", "two", -60)])
        let unrenewed = try await resolver.resolveCredential()
        XCTAssertEqual(unrenewed.bearer, "first")
        XCTAssertEqual(refresh.spawnCount, 1)

        // Or the CLI is gone.
        files.executables = []
        let withoutCLI = try await resolver.resolveCredential()
        XCTAssertEqual(withoutCLI.bearer, "first")
        XCTAssertEqual(refresh.spawnCount, 1)

        // Or the CLI removes the other one. With only refused ones left, the refusal is forgotten.
        files.executables = ["/Users/test/.grok/bin/grok"]
        refresh.onRefresh = { write([session("first", "one", 3600)]) }
        let removed = try await resolver.resolveCredential()
        XCTAssertEqual(removed.bearer, "first")
        XCTAssertEqual(refresh.spawnCount, 2)
        write([session("first", "one", 3600), session("second", "two", -60)])
        let remembered = try await resolver.resolveCredential()
        XCTAssertEqual(remembered.bearer, "first")
        XCTAssertEqual(refresh.spawnCount, 2)
    }

    /// Normal selection passes over a live xAI entry behind an expired one, so recovery must not find it either.
    func testRefusedCursorSignInDoesNotRecoverToXAI() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = Data(#"{"cursor::session":{"key":"cursor-token","oidc_issuer":"https://cursor.com"},"#.utf8)
            + self.expiredConsistentAndLiveMismatchedJSON().drop { $0 != UInt8(ascii: "\"") }
        let resolver = self.makeResolver(
            mode: .grokCLISession, apiKeys: InMemoryGrokSTTAPIKeyStore(), files: files, refresh: CountingGrokCLIRefresh()
        )
        let credential = try await resolver.resolveCredential()
        XCTAssertEqual(credential.bearer, "cursor-token")
        do {
            let next = try await resolver.resolveCredentialAfterUnauthorized(rejectedBearerFingerprint: credential.bearerFingerprint)
            XCTFail("recovered to \(next.service)")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .unauthorized)
        }
        XCTAssertTrue(resolver.usesCursorSession)
    }

    /// The file notice and the preview go by `usesCursorSession`, so a request must not go to xAI while it is true.
    func testRefusedXAISignInDoesNotReplaceAnExpiredCursorOne() async throws {
        let files = MemoryGrokSTTFileSystem()
        let write = { (expires: TimeInterval) in
            let date = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(expires))
            files.files[self.authPath] =
                Data(#"{"cursor::session":{"key":"cursor-token","oidc_issuer":"https://cursor.com","expires_at":"\#(date)"},"#.utf8)
                    + self.sessionJSON(key: "refused", expiresFromNow: 3600).drop { $0 != UInt8(ascii: "\"") }
        }
        write(3600)
        let resolver = self.makeResolver(
            mode: .grokCLISession, apiKeys: InMemoryGrokSTTAPIKeyStore(), files: files, refresh: CountingGrokCLIRefresh()
        )
        _ = try await resolver.resolveCredentialAfterUnauthorized(rejectedBearerFingerprint: GrokSTTCredential.fingerprint("refused"))
        write(-60)
        for executables in [[], ["/Users/test/.grok/bin/grok"]] as [Set<String>] {
            files.executables = executables
            XCTAssertTrue(resolver.usesCursorSession)
            do {
                let credential = try await resolver.resolveCredential()
                XCTFail("sent to \(credential.service)")
            } catch {
                XCTAssertTrue(error is GrokSTTError)
            }
        }
    }

    /// The whole path of a live preview whose xAI sign-in is refused: socket, recovery, Cursor.
    @MainActor
    func testRefusedXAISignInMovesTheLivePreviewToCursor() async throws {
        let files = MemoryGrokSTTFileSystem()
        files.files[self.authPath] = Data(#"{"cursor::session":{"key":"cursor-token","oidc_issuer":"https://cursor.com"},"#.utf8)
            + self.sessionJSON(key: "refused", expiresFromNow: 3600).drop { $0 != UInt8(ascii: "\"") }
        let transport = FakeGrokSTTWebSocketTransport()
        transport.enqueueConnectFailure(GrokSTTError.unauthorized)
        let http = CursorHTTP(replies: ["live"])
        let provider = GrokSTTProvider(
            resolver: self.makeResolver(
                mode: .grokCLISession,
                apiKeys: InMemoryGrokSTTAPIKeyStore(),
                files: files,
                refresh: CountingGrokCLIRefresh()
            ),
            transport: transport,
            http: http
        )
        provider.recordingSessionWillStart()
        var text = ""
        for _ in 0..<300 where text.isEmpty {
            text = try await provider.transcribeStreaming([Float](repeating: 0.3, count: 16_000)).text
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        provider.recordingSessionDidCancel()
        XCTAssertEqual(text, "live")
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer cursor-token")
    }

    func testRefreshSpawnsSessionsListOnly() async throws {
        let spy = SpyGrokCLIProcessLauncher()
        let delegate = GrokCLIRefreshDelegate(launcher: spy)
        try await delegate.refreshSession(
            executable: URL(fileURLWithPath: "/usr/bin/true"),
            authPath: "/tmp/auth.json",
            environment: ["PATH": "/usr/bin"]
        )
        XCTAssertEqual(spy.requests.count, 1)
        XCTAssertEqual(spy.requests[0].arguments, ["sessions", "list", "-n", "1"])
        XCTAssertEqual(spy.requests[0].environment["GROK_AUTH_PATH"], "/tmp/auth.json")
        XCTAssertTrue(spy.requests[0].executable.path.hasPrefix("/"))
        XCTAssertNotEqual(spy.requests[0].executable.path, "grok")
        XCTAssertFalse(spy.terminateCalled)
    }

    func testErrorsRedactTokensAndRestrictUserInfo() {
        let cases: [GrokSTTError] = [
            .noCredentialConfigured,
            .grokCLINotFound,
            .grokStoreUnreadable,
            .grokStoreParseFailed,
            .grokSessionExpired,
            .refreshInProgress,
            .unauthorized,
            .forbidden,
            .rateLimited(retryAfter: 2),
            .timeout,
            .offline,
            .server(status: 401, message: "Bearer supersecret-token-value-12345678901234567890"),
            .socketClosed(code: 1006),
            .emptyTranscript,
            .cancelled,
            .invalidAudio,
            .fileTooLarge,
            .unsupportedFile,
            .dictionaryTrainingUnsupported,
            .videoUploadForbidden,
        ]
        for error in cases {
            let nsError = error.asNSError()
            XCTAssertEqual(Array(nsError.userInfo.keys), [NSLocalizedDescriptionKey])
            let texts = [
                nsError.localizedDescription,
                String(describing: error),
                String(reflecting: error),
            ]
            for text in texts {
                XCTAssertFalse(text.localizedCaseInsensitiveContains("Bearer"), text)
                XCTAssertFalse(text.contains("supersecret-token-value"), text)
                XCTAssertFalse(text.localizedCaseInsensitiveContains("refresh_token"), text)
            }
            XCTAssertEqual(nsError.domain, GrokSTTError.nsErrorDomain)
            XCTAssertEqual(nsError.code, error.numericCode)
            if case let .server(_, stored) = error {
                XCTAssertFalse(stored.value.localizedCaseInsensitiveContains("Bearer"), stored.value)
                XCTAssertFalse(stored.value.contains("supersecret-token-value"), stored.value)
            }
        }

        let credentialPayloads: [String] = [
            "Bearer supersecret-token-value-12345678901234567890",
            #""key": "sk-live-secret-value""#,
            "Cookie: session=abc123; auth=xyz-credential",
            #"{"https://auth.x.ai::client-a":{"key":"cli-store-secret","oidc_issuer":"https://auth.x.ai","oidc_client_id":"client-a"}}"#,
        ]
        for payload in credentialPayloads {
            self.assertServerPayloadRedacted(
                GrokSTTError.server(status: 503, message: GrokSTTSanitizedMessage(payload)),
                secrets: [
                    "Bearer",
                    "supersecret-token-value",
                    "sk-live-secret-value",
                    "session=abc123",
                    "cli-store-secret",
                    "oidc_issuer",
                ]
            )
            self.assertServerPayloadRedacted(
                GrokSTTError.fromHTTPStatus(503, message: payload),
                secrets: [
                    "Bearer",
                    "supersecret-token-value",
                    "sk-live-secret-value",
                    "session=abc123",
                    "cli-store-secret",
                    "oidc_issuer",
                ]
            )
        }
    }

    private func assertServerPayloadRedacted(_ error: GrokSTTError, secrets: [String]) {
        guard case let .server(_, stored) = error else {
            return XCTFail("expected .server, got \(error)")
        }
        let surfaces = [
            stored.value,
            String(describing: stored),
            String(reflecting: stored),
            String(describing: error),
            String(reflecting: error),
            error.asNSError().localizedDescription,
        ]
        for text in surfaces {
            for needle in secrets {
                XCTAssertFalse(
                    text.localizedCaseInsensitiveContains(needle),
                    "payload leaked \(needle) via \(text)"
                )
            }
        }
    }

    func testCredentialReflectionDoesNotLeakBearer() {
        let bearer = "xai-secret-bearer-value-12345678901234567890"
        let credential = GrokSTTCredential(
            bearer: bearer,
            source: .grokCLISession,
            expiresAt: Date(timeIntervalSince1970: 1_700_000_000),
            accountLabel: "me@example.com"
        )
        let surfaces = [
            String(describing: credential),
            String(reflecting: credential),
            credential.description,
            credential.debugDescription,
        ]
        for text in surfaces {
            XCTAssertFalse(text.contains(bearer), text)
            XCTAssertFalse(text.contains(credential.bearerFingerprint), text)
            XCTAssertFalse(text.localizedCaseInsensitiveContains("Bearer"), text)
            XCTAssertTrue(text.contains("grokCLISession"), text)
        }
    }

    func testForbiddenHasNoRetryHelper() {
        XCTAssertEqual(GrokSTTError.fromHTTPStatus(403), .forbidden)
        XCTAssertEqual(GrokSTTError.fromHTTPStatus(401), .unauthorized)
        XCTAssertEqual(GrokSTTError.fromHTTPStatus(429, retryAfter: 5), .rateLimited(retryAfter: 5))
    }

    private func makeResolver(
        mode: GrokSTTAuthMode,
        apiKeys: InMemoryGrokSTTAPIKeyStore,
        files: MemoryGrokSTTFileSystem,
        refresh: CountingGrokCLIRefresh,
        refreshWaitBudget: TimeInterval = 8
    ) -> GrokSTTCredentialResolver {
        let environment = ["HOME": self.home.path]
        let store = GrokCLIAuthStore(
            fileSystem: files,
            environment: { environment },
            homeDirectory: { self.home },
            now: { self.now }
        )
        let locator = GrokCLIBinaryLocator(
            fileSystem: files,
            homeDirectory: { self.home },
            userOverride: { nil }
        )
        return GrokSTTCredentialResolver(
            dependencies: GrokSTTCredentialResolverDependencies(
                authMode: { mode },
                apiKeyStore: apiKeys,
                authStore: store,
                binaryLocator: locator,
                refresh: refresh,
                refreshWaitBudget: refreshWaitBudget,
                processEnvironment: { environment }
            )
        )
    }

    private func sessionJSON(key: String, expiresFromNow: TimeInterval) -> Data {
        let expires = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(expiresFromNow))
        let json = """
        {
          "https://auth.x.ai::client-a": {
            "key": "\(key)",
            "expires_at": "\(expires)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client-a",
            "email": "user@example.com"
          }
        }
        """
        return Data(json.utf8)
    }

    private func rejectedExpiredConsistentAndLiveMismatchedJSON() -> Data {
        let expired = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(100))
        let live = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(3600))
        let json = """
        {
          "https://auth.x.ai::rejected": {
            "key": "rejected-bearer",
            "expires_at": "\(live)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "rejected"
          },
          "https://auth.x.ai::client-a": {
            "key": "expired-consistent",
            "expires_at": "\(expired)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client-a"
          },
          "mismatch-scope": {
            "key": "live-mismatch",
            "expires_at": "\(live)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client-b"
          }
        }
        """
        return Data(json.utf8)
    }

    private func expiredConsistentAndLiveMismatchedJSON() -> Data {
        let expired = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(100))
        let live = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(3600))
        let json = """
        {
          "https://auth.x.ai::client-a": {
            "key": "expired-consistent",
            "expires_at": "\(expired)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client-a"
          },
          "mismatch-scope": {
            "key": "live-mismatch",
            "expires_at": "\(live)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client-b"
          }
        }
        """
        return Data(json.utf8)
    }

    private func twoSessionJSON() -> Data {
        let expires = ISO8601DateFormatter().string(from: self.now.addingTimeInterval(3600))
        let json = """
        {
          "https://auth.x.ai::client-a": {
            "key": "first-bearer",
            "expires_at": "\(expires)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client-a"
          },
          "https://auth.x.ai::client-b": {
            "key": "second-bearer",
            "expires_at": "\(expires)",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client-b"
          }
        }
        """
        return Data(json.utf8)
    }
}

final class InMemoryGrokSTTAPIKeyStore: GrokSTTAPIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let key: String?

    init(key: String? = nil) {
        self.key = key
    }

    func loadAPIKey() async -> String? {
        self.lock.withLock { self.key }
    }

    var hasAPIKey: Bool {
        self.lock.withLock { self.key != nil }
    }
}

final class CountingGrokCLIRefresh: GrokCLIRefreshing, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var spawnCount = 0
    private(set) var isRunning = false
    private(set) var terminateCalled = false
    var delay: TimeInterval = 0
    var onRefresh: (() -> Void)?

    func refreshSession(executable: URL, authPath: String, environment: [String: String]) async throws {
        _ = authPath
        _ = environment
        XCTAssertTrue(executable.path.hasPrefix("/"))
        XCTAssertNotEqual(executable.path, "grok")
        self.lock.withLock {
            self.spawnCount += 1
            self.isRunning = true
        }
        if self.delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(self.delay * 1_000_000_000))
        }
        self.onRefresh?()
        self.lock.withLock { self.isRunning = false }
    }
}

final class SpyGrokCLIProcessLauncher: GrokCLIProcessLaunching, @unchecked Sendable {
    var requests: [GrokCLIProcessRequest] = []
    var terminateCalled = false

    func launch(_ request: GrokCLIProcessRequest) throws -> any GrokCLILaunchedProcess {
        self.requests.append(request)
        return ImmediateGrokCLIProcess()
    }
}

private struct ImmediateGrokCLIProcess: GrokCLILaunchedProcess {
    func waitUntilExit() async {}
}
