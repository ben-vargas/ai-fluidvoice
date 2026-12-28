import AVFoundation
@testable import FluidVoice_Debug
import XCTest

/// The grok CLI can sign in through Cursor. That token works only at Cursor, whose transcription
/// takes whole clips.
final class GrokCursorTranscriptionTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/test")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    // swiftlint:disable:next force_unwrapping
    private let origin = URL(string: "https://api2.cursor.sh")!

    // MARK: - Session file

    func testCursorSessionIsBoundToCursor() throws {
        let entry = try XCTUnwrap(self.store([self.cursorEntry()]).preferredEntry())
        XCTAssertEqual(entry.service, .cursor(origin: self.origin))
        let credential = self.store([]).credential(from: entry)
        XCTAssertEqual(credential.service, .cursor(origin: self.origin))
        XCTAssertEqual(credential.source, .grokCLISession)
        XCTAssertEqual(
            self.store([self.cursorEntry()]).sessionStatus(),
            .available(email: nil, expired: false, viaCursor: true)
        )
    }

    func testMissingOriginUsesCursorsPublicOne() throws {
        let entry = try XCTUnwrap(self.store([self.cursorEntry(origin: nil)]).preferredEntry())
        XCTAssertEqual(entry.service, .cursor(origin: self.origin))
    }

    func testUnusableCursorEntriesAreIgnored() {
        // An origin that isn't Cursor's must not receive the token.
        for origin in ["https://example.com", "http://api2.cursor.sh", "https://cursor.sh.example.com", "https://evilcursor.sh"] {
            XCTAssertNil(self.store([self.cursorEntry(origin: origin)]).preferredEntry(), origin)
        }
        // A pasted Cursor or xAI key isn't a subscription session.
        for scope in ["cursor::api_key", "cursor::xai_api_key"] {
            XCTAssertEqual(self.store([self.cursorEntry(scope: scope)]).sessionStatus(), .empty, scope)
        }
        // A Cursor token under another name is still not xAI's, and mixed signals belong to neither.
        XCTAssertNil(self.store([self.cursorEntry(scope: "https://cursor.com::client")]).preferredEntry())
        XCTAssertNil(self.store([self.cursorEntry(issuer: "https://auth.x.ai")]).preferredEntry())
        XCTAssertNil(self.store([self.cursorEntry(issuer: "https://auth.x.ai", origin: nil)]).preferredEntry())
        for (field, value) in [("api_origin", "https://api2.cursor.sh"), ("oidc_issuer", "https://auth.cursor.sh")] {
            var xai = self.xaiEntry(expiresIn: 3600)
            xai.value[field] = value
            XCTAssertNil(self.store([xai]).preferredEntry(), field)
        }
        XCTAssertNil(GrokCursorTranscription.service(scopeKey: "https://cursor.com::client", issuer: nil, apiOrigin: nil))
        XCTAssertEqual(GrokCursorTranscription.service(scopeKey: "https://auth.x.ai::client", issuer: nil, apiOrigin: nil), .xai)
    }

    /// This sign-in mode is for subscriptions: an API key in the same file must not be billed.
    func testStoredAPIKeyIsNeverUsed() throws {
        var key = self.xaiEntry(expiresIn: 3600)
        key.scope = "xai::api_key"
        XCTAssertEqual(self.store([key]).sessionStatus(), .empty)
        XCTAssertTrue(try XCTUnwrap(self.store([key, self.cursorEntry()]).preferredEntry()).service.isCursor)
        var renamed = self.xaiEntry(expiresIn: 3600)
        for mode in ["api_key", "api-key", "ApiKey"] {
            renamed.value["auth_mode"] = mode
            XCTAssertEqual(self.store([renamed]).sessionStatus(), .empty, mode)
        }
    }

    func testLiveXAISessionIsPreferredAndExpiredOneIsNot() throws {
        let live = self.store([self.cursorEntry(), self.xaiEntry(expiresIn: 3600)])
        XCTAssertEqual(try XCTUnwrap(live.preferredEntry()).service, .xai)
        let expired = self.store([self.xaiEntry(expiresIn: -3600), self.cursorEntry()])
        XCTAssertTrue(try XCTUnwrap(expired.preferredEntry()).service.isCursor)
        // With both expired, refreshing the xAI one comes first.
        let both = self.store([self.cursorEntry(expiresIn: -3600), self.xaiEntry(expiresIn: -3600)])
        XCTAssertEqual(try XCTUnwrap(both.preferredEntry()).service, .xai)
        // A Cursor session due for renewal doesn't bring back an xAI one that ended long ago.
        let renewal = self.store([self.xaiEntry(expiresIn: -86_400), self.cursorEntry(expiresIn: 60)])
        XCTAssertTrue(try XCTUnwrap(renewal.preferredEntry()).isExpired)
        XCTAssertTrue(try XCTUnwrap(renewal.preferredEntry()).service.isCursor)
    }

    // MARK: - Requests

    func testRequestIsTheMessageCursorExpects() throws {
        let request = GrokCursorTranscription.request(
            wav: Data([1, 2, 3]), languageCode: "en", bearer: "cursor-token", origin: self.origin, timeout: 9
        )
        XCTAssertEqual(request.url?.absoluteString, "https://api2.cursor.sh/aiserver.v1.AiService/TranscribeAudio")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/proto")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Connect-Protocol-Version"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer cursor-token")
        XCTAssertEqual(request.timeoutInterval, 9)
        XCTAssertEqual(
            request.httpBody,
            Data([0x0A, 3, 1, 2, 3, 0x12, 9]) + Data("audio/wav".utf8) + Data([0x1A, 2]) + Data("en".utf8)
        )
        let automatic = GrokCursorTranscription.request(
            wav: Data(count: 300), languageCode: nil, bearer: "t", origin: self.origin, timeout: 9
        )
        // 300 needs a two-byte length, and Automatic sends no language.
        XCTAssertEqual(automatic.httpBody?.prefix(3), Data([0x0A, 0xAC, 0x02]))
        XCTAssertEqual(automatic.httpBody?.count, 3 + 300 + 2 + 9)
    }

    func testResponseText() {
        let reply = Data([0x0A, 5]) + Data("héy!".utf8) + Data([0x10, 0xC6, 0x04])
        XCTAssertEqual(GrokCursorTranscription.text(fromResponse: reply), "héy!")
        XCTAssertEqual(GrokCursorTranscription.text(fromResponse: Data([0x10, 5])), "", "silence has no text field")
        XCTAssertEqual(GrokCursorTranscription.text(fromResponse: Data()), "")
        XCTAssertNil(GrokCursorTranscription.text(fromResponse: Data([0x0A, 200, 1, 65])), "cut off")
        XCTAssertNil(GrokCursorTranscription.text(fromResponse: Data("{\"text\":\"json\"}".utf8)))
        XCTAssertNil(GrokCursorTranscription.text(fromResponse: Data("<html>".utf8)))
        XCTAssertNil(GrokCursorTranscription.text(fromResponse: Data([0, 0])), "no field is numbered 0")
        // Fields Cursor may add later, of any width, are skipped.
        let added = Data([0x19]) + Data(count: 8) + Data([0x25]) + Data(count: 4) + Data([0x0A, 2]) + Data("ok".utf8)
        XCTAssertEqual(GrokCursorTranscription.text(fromResponse: added), "ok")
        XCTAssertNil(GrokCursorTranscription.text(fromResponse: Data([0x19, 1])), "cut off")
    }

    func testCursorCredentialNeverReachesXAI() async throws {
        let http = CursorHTTP(replies: ["hello there"])
        let client = GrokSTTRESTClient(resolver: self.cursorResolver(), http: http)
        let text = try await client.transcribePCM([Float](repeating: 0.2, count: 16_000), languageCode: "en", keyterms: ["Fluid"])
        XCTAssertEqual(text, "hello there")
        XCTAssertEqual(http.requests.compactMap { $0.url?.host() }, ["api2.cursor.sh"])

        do {
            _ = try await client.transcribePCMWithWords([0.2, 0.2], languageCode: "en", timeout: 5)
            XCTFail("a meeting needs word timings")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .needsXAISignIn)
        }
        XCTAssertEqual(http.requests.count, 1)

        let transport = FakeGrokSTTWebSocketTransport()
        let socket = GrokSTTWebSocketSession(configuration: .grokDictation, resolver: self.cursorResolver(), transport: transport)
        do {
            try await socket.start()
            XCTFail("the socket belongs to xAI")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .needsXAISignIn)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testLongRecordingIsSentInOrderAsSeveralClips() async throws {
        let http = CursorHTTP(replies: ["one", "", "three"])
        let client = GrokSTTRESTClient(resolver: self.cursorResolver(), http: http)
        let samples = (0..<(16_000 * (GrokCursorTranscription.maxClipSeconds * 2 + 60))).map { 0.2 + Float($0 % 7919) / 100_000 }
        let text = try await client.transcribePCM(samples, languageCode: nil)
        XCTAssertEqual(text, "one three")
        XCTAssertEqual(http.requests.count, 3)
        // Tag, a four-byte length and the WAV header come before the samples; the type field comes after.
        let sent = http.requests.compactMap(\.httpBody).map { $0.dropFirst(5 + 44).dropLast(11) }.reduce(Data(), +)
        XCTAssertTrue(sent == GrokSTTAudioConverter.pcm16LE(fromFloat32: samples), "every sample once, in order")
    }

    /// xAI refusing its own sign-in must not hand a meeting to Cursor. Dictation may go there.
    func testRecoveredCursorSessionTakesDictationButNotMeetings() async throws {
        for (status, reply) in [(401, "{}"), (400, #"{"error":"Incorrect API key provided."}"#)] {
            let resolver = RecordingGrokSTTResolver(source: .grokCLISession)
            resolver.alternate = self.cursorCredential
            let meeting = CursorHTTP(replies: ["leaked"], xaiFailure: (status, reply))
            do {
                _ = try await GrokSTTRESTClient(resolver: resolver, http: meeting)
                    .transcribePCMWithWords([0.2, 0.2], languageCode: "en", timeout: 5)
                XCTFail("must not be transcribed")
            } catch {
                XCTAssertEqual(error as? GrokSTTError, .needsXAISignIn)
            }
            XCTAssertEqual(meeting.requests.compactMap { $0.url?.host() }, ["api.x.ai"])

            let dictation = CursorHTTP(replies: ["hello"], xaiFailure: (status, reply))
            let text = try await GrokSTTRESTClient(resolver: resolver, http: dictation).transcribePCM([0.2, 0.2], languageCode: "en")
            XCTAssertEqual(text, "hello")
            XCTAssertEqual(
                dictation.requests.map { "\($0.url?.host() ?? "") \($0.value(forHTTPHeaderField: "Authorization") ?? "")" },
                ["api.x.ai Bearer xai-stt-test-key", "api2.cursor.sh Bearer cursor-token"]
            )
        }
    }

    /// On Intel a meeting runs through the ordinary upload calls, which may otherwise use Cursor.
    @MainActor
    func testIntelMeetingUploadsNeverReachCursor() async throws {
        let http = CursorHTTP(replies: ["leaked", "allowed"])
        let client = GrokSTTRESTClient(resolver: self.cursorResolver(), http: http)
        try await GrokMeetingUpload.$isActive.withValue(true) {
            // ASRService runs each upload in a task of its own.
            let upload = Task { try await client.transcribePCM([0.2, 0.2], languageCode: "en") }
            do {
                _ = try await upload.value
                XCTFail("must not be transcribed")
            } catch {
                XCTAssertEqual(error as? GrokSTTError, .needsXAISignIn)
            }
        }
        XCTAssertTrue(http.requests.isEmpty)
    }

    /// Refreshing during a file upload can turn an xAI sign-in into a Cursor one, which takes only the app's own WAV.
    @MainActor
    func testFileIsDecodedWhenTheSignInTurnsIntoCursor() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try self.writeStereoFile(to: url)
        let resolver = self.cursorResolver()
        resolver.savedUsesCursor = false
        let http = CursorHTTP(replies: ["from the file"])
        let result = try await GrokSTTProvider(resolver: resolver, http: http).transcribeFile(at: url)
        XCTAssertEqual(result.text, "from the file")
        XCTAssertEqual(http.requests.compactMap { $0.url?.host() }, ["api2.cursor.sh"])
    }

    @MainActor
    func testProviderPreviewsDictationThroughCursor() async throws {
        let http = CursorHTTP(replies: ["live"])
        let provider = GrokSTTProvider(resolver: self.cursorResolver(), http: http)
        provider.recordingSessionWillStart()
        var text = ""
        for _ in 0..<300 where text.isEmpty {
            text = try await provider.transcribeStreaming([Float](repeating: 0.3, count: 16_000)).text
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        provider.recordingSessionDidCancel()
        XCTAssertEqual(text, "live")
        XCTAssertEqual(http.requests.first?.url?.host(), "api2.cursor.sh")
    }

    @MainActor
    func testMeetingsStayLocalWithACursorSession() {
        GrokSTTSavedEngine.isFollowed = true
        defer {
            GrokSTTSavedEngine.isFollowed = false
            GrokSTTSavedSignIn.fixForTesting(usesCursor: false)
        }
        XCTAssertNotNil(GrokMeetingBackends.backendIDForSavedEngine(languageCode: "en", selectedModel: .grokSTT))
        GrokSTTSavedSignIn.fixForTesting(usesCursor: true)
        XCTAssertNil(GrokMeetingBackends.backendIDForSavedEngine(languageCode: "en", selectedModel: .grokSTT))
        XCTAssertFalse(GrokMeetingCaptions.isGrokSelected)
    }

    func testSilenceIsAnEmptyTranscript() async {
        let client = GrokSTTRESTClient(resolver: self.cursorResolver(), http: CursorHTTP(replies: [""]))
        do {
            _ = try await client.transcribePCM([Float](repeating: 0, count: 16_000), languageCode: "en")
            XCTFail("no speech")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .emptyTranscript)
        }
    }

    // MARK: - Clips

    func testClipsKeepEverySampleAndCutAtThePause() {
        var samples = [Float](repeating: 0.3, count: 16_000 * 25)
        // A pause at 9.5 s, inside the last tenth of a 10 s clip.
        for index in 152_000..<154_400 { samples[index] = 0 }
        let pcm = GrokSTTAudioConverter.pcm16LE(fromFloat32: samples)
        let clips = GrokCursorTranscription.clips(ofPCM: pcm, maxSeconds: 10)
        XCTAssertEqual(clips.reduce(Data(), +), pcm)
        XCTAssertTrue((304_000...308_800).contains(clips[0].count), "\(clips[0].count)")
        XCTAssertTrue(clips.allSatisfy { !$0.isEmpty && $0.count <= 320_000 && $0.count.isMultiple(of: 2) })
        XCTAssertEqual(GrokCursorTranscription.clips(ofPCM: Data(count: 100)).count, 1)
    }

    func testOnlyTheAppsOwnWAVIsUnwrapped() {
        let pcm = GrokSTTAudioConverter.pcm16LE(fromFloat32: [0.1, -0.2, 0.3])
        let wav = GrokSTTAudioConverter.wav(fromPCM16: pcm)
        XCTAssertEqual(GrokSTTAudioConverter.pcm16(fromWAV: wav), pcm)
        var stereo = wav
        stereo[22] = 2
        XCTAssertNil(GrokSTTAudioConverter.pcm16(fromWAV: stereo))
        XCTAssertNil(GrokSTTAudioConverter.pcm16(fromWAV: Data("RIFF".utf8)))
        XCTAssertNil(GrokSTTAudioConverter.pcm16(fromWAV: wav + Data("LIST".utf8)), "chunks after the samples aren't sound")
    }

    func testQuietCutStaysInsideItsRange() {
        let pcm = self.speech(seconds: 1)
        for upper in [4000, 5000, 8000, 32_000] {
            let cut = GrokCursorTranscription.quietCut(in: pcm, from: 3200, to: upper)
            XCTAssertTrue((3200...upper).contains(cut), "\(cut) for \(upper)")
        }
    }

    // MARK: - Preview

    func testPreviewCoversWhatWasTranscribedAndWaitsForNewSpeech() async {
        let calls = CallLog(replies: ["hello", "hello world"])
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        session.append(pcm16: self.speech(seconds: 0.5))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(calls.byteCounts, [], "too short")

        session.append(pcm16: self.speech(seconds: 0.5))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview, GrokSTTLivePreview(text: "hello", heardThrough: 1))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(calls.byteCounts, [32_000], "nothing new to send")

        session.append(pcm16: self.speech(seconds: 1))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview, GrokSTTLivePreview(text: "hello world", heardThrough: 2))
        XCTAssertEqual(calls.byteCounts, [32_000, 64_000])
    }

    func testPreviewSettlesLongAudioInsteadOfResendingIt() async throws {
        let calls = CallLog(replies: ["settled", "rest", "rest more"])
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        session.append(pcm16: self.speech(seconds: 25))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview, GrokSTTLivePreview(text: "settled rest", heardThrough: 25))
        XCTAssertEqual(calls.byteCounts.reduce(0, +), 25 * 32_000)

        session.append(pcm16: self.speech(seconds: 2))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview, GrokSTTLivePreview(text: "settled rest more", heardThrough: 27))
        XCTAssertLessThan(try XCTUnwrap(calls.byteCounts.last), 13 * 32_000)
    }

    /// Spoken Send trusts the preview to cover what it says it heard.
    func testPreviewKeepsItsTextWhenNewSoundHasNoWords() async {
        let calls = CallLog(replies: ["hello", "", "hello there"])
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        for expected in [
            GrokSTTLivePreview(text: "hello", heardThrough: 1),
            GrokSTTLivePreview(text: "hello", heardThrough: 1),
            GrokSTTLivePreview(text: "hello there", heardThrough: 3),
        ] {
            session.append(pcm16: self.speech(seconds: 1))
            _ = await session.update(credential: self.cursorCredential)
            XCTAssertEqual(session.livePreview, expected)
        }
    }

    /// Words that came in just before the cut must show even while only room noise follows them.
    func testPreviewShowsNewlySettledWordsBeforeNoise() async throws {
        let calls = CallLog(replies: ["one", "one send", "", ""])
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        session.append(pcm16: self.speech(seconds: 17))
        _ = await session.update(credential: self.cursorCredential)
        // A pause at 19 s is where the clip is cut.
        session.append(pcm16: self.speech(seconds: 1.9) + Data(count: 6400) + self.speech(seconds: 1.4))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview.text, "one send")
        XCTAssertEqual(session.livePreview.heardThrough, 19, accuracy: 0.1)
        session.append(pcm16: self.speech(seconds: 1))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview.text, "one send")
        XCTAssertEqual(session.livePreview.heardThrough, 19, accuracy: 0.1, "the noise isn't covered")
    }

    /// After a slow start the first preview can already be long enough to settle.
    func testFirstPreviewDoesNotCoverNoiseAfterItsWords() async {
        let session = GrokCursorPreviewSession(
            resolver: self.cursorResolver(), transcribe: CallLog(replies: ["hello send", ""]).transcribe
        )
        session.append(pcm16: self.speech(seconds: 19) + Data(count: 6400) + self.speech(seconds: 1.8))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview.text, "hello send")
        XCTAssertEqual(session.livePreview.heardThrough, 19.1, accuracy: 0.1)

        // Coverage ends with the last clip that had words, not the last one settled.
        let backlog = GrokCursorPreviewSession(
            resolver: self.cursorResolver(), transcribe: CallLog(replies: ["hello send", "", ""]).transcribe
        )
        backlog.append(pcm16: self.speech(seconds: 19) + Data(count: 6400) + self.speech(seconds: 21))
        _ = await backlog.update(credential: self.cursorCredential)
        for _ in 0..<2 {
            XCTAssertEqual(backlog.livePreview.text, "hello send")
            XCTAssertEqual(backlog.livePreview.heardThrough, 19.1, accuracy: 0.1)
            backlog.append(pcm16: self.speech(seconds: 21))
            _ = await backlog.update(credential: self.cursorCredential)
        }
        XCTAssertEqual(backlog.livePreview.heardThrough, 19.1, accuracy: 0.1)
    }

    /// Room noise covered so far must not hide the first words when they are settled.
    func testFirstWordsShowAfterCoveredNoise() async {
        let calls = CallLog(replies: ["", "ship it", ""])
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        session.append(pcm16: self.speech(seconds: 19) + Data(count: 6400) + self.speech(seconds: 0.5))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview.text, "")
        session.append(pcm16: self.speech(seconds: 1))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview.text, "ship it")
        XCTAssertEqual(session.livePreview.heardThrough, 19.1, accuracy: 0.1)
    }

    /// A backlog of noise after an outage is worked through instead of asked for forever.
    func testPreviewGetsThroughSeveralWordlessClips() async {
        let calls = CallLog(replies: ["hello"])
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        session.append(pcm16: self.speech(seconds: 1))
        _ = await session.update(credential: self.cursorCredential)
        session.append(pcm16: self.speech(seconds: 60))
        for _ in 0..<8 { _ = await session.update(credential: self.cursorCredential) }
        XCTAssertLessThanOrEqual(calls.byteCounts.last ?? .max, 20 * 32_000)
        let settled = calls.byteCounts.count
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(calls.byteCounts.count, settled + 1, "only the unsettled end is sent again")
        XCTAssertEqual(session.livePreview.text, "hello")
    }

    /// Words settled before a doubtful clip must still show once that clip turns out to be noise.
    func testWordsSettledBeforeADoubtfulClipAreShown() async {
        let calls = CallLog(replies: ["hello", "hello there", "", "", ""])
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        session.append(pcm16: self.speech(seconds: 10))
        _ = await session.update(credential: self.cursorCredential)
        session.append(pcm16: self.speech(seconds: 9) + Data(count: 6400) + self.speech(seconds: 21))
        for _ in 0..<2 { _ = await session.update(credential: self.cursorCredential) }
        XCTAssertEqual(session.livePreview.text, "hello there")
        XCTAssertEqual(session.livePreview.heardThrough, 19.1, accuracy: 0.1)
    }

    /// A clip is settled for good, so one that had words and comes back empty is asked for again, once.
    func testPreviewAsksAgainBeforeSettlingAnEmptyClip() async {
        for (replies, expected) in [
            (["hello", "", "hello", "there"], "hello there"),
            (["hello", "", "", "there"], "there"),
        ] {
            let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: CallLog(replies: replies).transcribe)
            session.append(pcm16: self.speech(seconds: 19))
            _ = await session.update(credential: self.cursorCredential)
            session.append(pcm16: self.speech(seconds: 2))
            _ = await session.update(credential: self.cursorCredential)
            XCTAssertEqual(session.livePreview, GrokSTTLivePreview(text: "hello", heardThrough: 19))
            _ = await session.update(credential: self.cursorCredential)
            XCTAssertEqual(session.livePreview, GrokSTTLivePreview(text: expected, heardThrough: 21))
        }
    }

    func testPreviewLeavesAnXAISignInToTheSocket() async {
        let calls = CallLog(replies: ["wrong service"])
        let session = GrokCursorPreviewSession(resolver: RecordingGrokSTTResolver(), transcribe: calls.transcribe)
        do {
            try await session.start()
            XCTFail("the socket belongs to xAI")
        } catch {
            XCTAssertTrue(error is GrokSTTSignInChanged)
        }
        XCTAssertEqual(calls.byteCounts, [])
    }

    func testPreviewUpdatesFastEnoughForSpokenSend() async {
        for seconds in [1.0, 19, 60] {
            let session = GrokCursorPreviewSession(
                resolver: self.cursorResolver(),
                transcribe: CallLog(replies: ["a", "b", "c", "d", "e"]).transcribe
            )
            session.append(pcm16: self.speech(seconds: seconds))
            let wait = await session.update(credential: self.cursorCredential)
            XCTAssertLessThanOrEqual(wait ?? .infinity, 1.5)
        }
    }

    /// Stopping while a request is out must not publish its text afterwards.
    func testPreviewIgnoresAReplyThatArrivesAfterStop() async throws {
        let holder = SessionHolder()
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver()) { _, _ in
            holder.session?.cancel()
            return "late"
        }
        holder.session = session
        session.append(pcm16: self.speech(seconds: 1))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(session.livePreview.text, "")

        // The request a stop cancels is not a failure.
        let calls = CallLog(replies: [], error: .unauthorized)
        let stopped = GrokCursorPreviewSession(resolver: self.cursorResolver()) { pcm, credential in
            holder.session?.cancel()
            return try await calls.transcribe(pcm, credential)
        }
        holder.session = stopped
        stopped.append(pcm16: self.speech(seconds: 1))
        let next = await stopped.update(credential: self.cursorCredential)
        XCTAssertNil(next)
        XCTAssertNil(stopped.transportError)
        let final = try await session.finish()
        XCTAssertEqual(final, "")
    }

    /// Refreshing an expired xAI sign-in can end in a Cursor one, which the socket refuses.
    func testDictationReplacesTheSocketOnceWhenTheSignInTurnsIntoCursor() async throws {
        let resolver = self.cursorResolver()
        let calls = CallLog(replies: ["live"])
        let made = TestCounter()
        let controller = GrokSTTDictationController(
            makeSession: { configuration in
                made.increment()
                guard made.count > 1 else {
                    return GrokSTTWebSocketSession(
                        configuration: configuration, resolver: resolver, transport: FakeGrokSTTWebSocketTransport()
                    )
                }
                return GrokCursorPreviewSession(resolver: resolver, transcribe: calls.transcribe) { _ in
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            },
            transcribeREST: { _, _ in "final" }
        )
        let configuration = GrokSTTDictationController.Configuration(languageCode: "en", keyterms: [])
        var preview = GrokSTTDictationController.Preview()
        for _ in 0..<400 where preview.text.isEmpty {
            preview = await controller.preview([Float](repeating: 0.3, count: 16_000), generation: 1, configuration: configuration)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(preview.text, "live")
        XCTAssertEqual(made.count, 2)
        await controller.cancel(generation: 1)
    }

    /// A replacement that is refused too ends the preview instead of starting over. The final upload still runs.
    func testDictationReplacesItsSessionOnlyOnce() async throws {
        // A socket refuses Cursor's sign-in, and a Cursor preview refuses xAI's.
        for isSocket in [true, false] {
            let resolver = isSocket ? self.cursorResolver() : RecordingGrokSTTResolver(source: .grokCLISession)
            let made = TestCounter()
            let controller = GrokSTTDictationController(
                makeSession: { configuration in
                    made.increment()
                    return isSocket
                        ? GrokSTTWebSocketSession(
                            configuration: configuration, resolver: resolver, transport: FakeGrokSTTWebSocketTransport()
                        )
                        : GrokCursorPreviewSession(resolver: resolver, transcribe: CallLog(replies: []).transcribe)
                },
                transcribeREST: { _, _ in "final" }
            )
            let configuration = GrokSTTDictationController.Configuration(languageCode: "en", keyterms: [])
            let samples = [Float](repeating: 0.3, count: 16_000)
            for _ in 0..<40 {
                _ = await controller.preview(samples, generation: 1, configuration: configuration)
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(made.count, 2)
            let text = try await controller.finish(samples, generation: 1, configuration: configuration)
            XCTAssertEqual(text, "final")
        }
    }

    func testPreviewSkipsSilenceAndStopsOnlyWhenItCannotRecover() async {
        let calls = CallLog(replies: [], error: .offline)
        let session = GrokCursorPreviewSession(resolver: self.cursorResolver(), transcribe: calls.transcribe)
        session.append(pcm16: Data(count: 64_000))
        _ = await session.update(credential: self.cursorCredential)
        XCTAssertEqual(calls.byteCounts, [])

        session.append(pcm16: self.speech(seconds: 1))
        let wait = await session.update(credential: self.cursorCredential)
        XCTAssertNotNil(wait)
        XCTAssertNil(session.transportError)

        calls.error = .unauthorized
        let stopped = await session.update(credential: self.cursorCredential)
        XCTAssertNil(stopped)
        XCTAssertEqual(session.transportError, .unauthorized)
    }

    /// The final text comes from one upload of the whole recording, never from the preview.
    func testDictationShowsPreviewThenUploadsWholeRecording() async throws {
        let calls = CallLog(replies: ["live"])
        let resolver = self.cursorResolver()
        let uploaded = CallLog(replies: ["final text"])
        let controller = GrokSTTDictationController(
            makeSession: { _ in
                GrokCursorPreviewSession(resolver: resolver, transcribe: calls.transcribe) { _ in
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            },
            transcribeREST: { samples, _ in
                try await uploaded.transcribe(GrokSTTAudioConverter.pcm16LE(fromFloat32: samples), resolver.credential)
            }
        )
        let configuration = GrokSTTDictationController.Configuration(languageCode: "en", keyterms: [])
        let samples = [Float](repeating: 0.3, count: 16_800)
        var preview = GrokSTTDictationController.Preview()
        for _ in 0..<400 where preview.text.isEmpty {
            preview = await controller.preview(samples, generation: 1, configuration: configuration)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(preview, GrokSTTDictationController.Preview(text: "live", coveredSamples: 16_000))
        let text = try await controller.finish(samples, generation: 1, configuration: configuration)
        XCTAssertEqual(text, "final text")
        XCTAssertEqual(uploaded.byteCounts, [33_600])
    }

    // MARK: - Errors

    func testRejectedKeyIsNotReportedAsBadAudio() {
        let rejected = Data(#"{"code":"Client specified an invalid argument","error":"Incorrect API key provided."}"#.utf8)
        XCTAssertEqual(GrokSTTError.fromHTTPResponse(400, body: rejected), .unauthorized)
        XCTAssertEqual(GrokSTTError.fromHTTPResponse(400, body: Data(#"{"error":"bad audio"}"#.utf8)), .invalidAudio)
        XCTAssertEqual(GrokSTTError.fromHTTPResponse(401, body: Data()), .unauthorized)
        XCTAssertFalse(GrokSTTError.needsXAISignIn.isRetryable)
    }

    // MARK: - Fixtures

    private var cursorCredential: GrokSTTCredential {
        GrokSTTCredential(
            bearer: "cursor-token", source: .grokCLISession, expiresAt: nil, accountLabel: nil, service: .cursor(origin: self.origin)
        )
    }

    private func cursorResolver() -> RecordingGrokSTTResolver {
        let resolver = RecordingGrokSTTResolver(source: .grokCLISession)
        resolver.credential = self.cursorCredential
        return resolver
    }

    private func speech(seconds: Double) -> Data {
        GrokSTTAudioConverter.pcm16LE(fromFloat32: [Float](repeating: 0.3, count: Int(seconds * 16_000)))
    }

    private func writeStereoFile(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
        buffer.frameLength = 44_100
        for channel in 0..<2 {
            for frame in 0..<44_100 { buffer.floatChannelData?[channel][frame] = sin(Float(frame) / 20) * 0.3 }
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    private func store(_ entries: [(scope: String, value: [String: Any])]) -> GrokCLIAuthStore {
        let files = MemoryGrokSTTFileSystem()
        let object = Dictionary(uniqueKeysWithValues: entries.map { ($0.scope, $0.value) })
        files.files["/Users/test/.grok/auth.json"] = try? JSONSerialization.data(withJSONObject: object)
        return GrokCLIAuthStore(fileSystem: files, environment: { [:] }, homeDirectory: { self.home }, now: { self.now })
    }

    private func cursorEntry(
        scope: String = "cursor::session",
        issuer: String = "https://cursor.com",
        origin: String? = "https://api2.cursor.sh",
        expiresIn: TimeInterval = 3600
    ) -> (scope: String, value: [String: Any]) {
        var value = self.entry(key: "cursor-token", issuer: issuer, expiresIn: expiresIn)
        value["api_origin"] = origin
        value["email"] = NSNull()
        return (scope, value)
    }

    private func xaiEntry(expiresIn: TimeInterval) -> (scope: String, value: [String: Any]) {
        var value = self.entry(key: "xai-token", issuer: "https://auth.x.ai", expiresIn: expiresIn)
        value["oidc_client_id"] = "client"
        return ("https://auth.x.ai::client", value)
    }

    private func entry(key: String, issuer: String, expiresIn: TimeInterval) -> [String: Any] {
        [
            "key": key,
            "auth_mode": "oidc",
            "oidc_issuer": issuer,
            "refresh_token": "never-read",
            "expires_at": ISO8601DateFormatter().string(from: self.now.addingTimeInterval(expiresIn)),
        ]
    }
}

final class CursorHTTP: GrokSTTHTTPPerforming, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private var sent: [URLRequest] = []

    /// What xAI answers; `replies` are Cursor's.
    private let xaiFailure: (status: Int, body: String)?

    init(replies: [String], xaiFailure: (status: Int, body: String)? = nil) {
        self.replies = replies
        self.xaiFailure = xaiFailure
    }

    var requests: [URLRequest] {
        self.lock.withLock { self.sent }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if let xaiFailure, let url = request.url, url.host() == "api.x.ai",
           let response = HTTPURLResponse(url: url, statusCode: xaiFailure.status, httpVersion: nil, headerFields: nil)
        {
            self.lock.withLock { self.sent.append(request) }
            return (Data(xaiFailure.body.utf8), response)
        }
        let text: String? = self.lock.withLock {
            self.sent.append(request)
            return self.replies.isEmpty ? nil : self.replies.removeFirst()
        }
        guard let text, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw GrokSTTError.offline }
        let body = text.isEmpty ? Data() : Data([0x0A, UInt8(text.utf8.count)]) + Data(text.utf8)
        return (body + Data([0x10, 7]), response)
    }
}

private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private var counts: [Int] = []
    var error: GrokSTTError?

    init(replies: [String], error: GrokSTTError? = nil) {
        self.replies = replies
        self.error = error
    }

    var byteCounts: [Int] {
        self.lock.withLock { self.counts }
    }

    var transcribe: GrokCursorPreviewSession.Transcriber {
        { [self] pcm, _ in
            try self.lock.withLock {
                self.counts.append(pcm.count)
                if let error = self.error { throw error }
                return self.replies.isEmpty ? "" : self.replies.removeFirst()
            }
        }
    }
}

private final class SessionHolder: @unchecked Sendable {
    var session: GrokCursorPreviewSession?
}
