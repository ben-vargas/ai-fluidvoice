@testable import FluidVoice_Debug
import XCTest

final class GrokSTTWebSocketSessionTests: XCTestCase {
    func testURLOmitsLanguageWhenAutoAndRepeatsKeyterms() {
        let url = GrokSTTWebSocketSession.makeURL(
            configuration: StreamingSTTSessionConfiguration(
                sampleRate: 16_000,
                languageCode: nil,
                keyterms: ["FluidVoice", "Grok"],
                interimResults: true
            )
        )
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.filter { $0.name == "sample_rate" }.map(\.value), ["16000"])
        XCTAssertEqual(items.filter { $0.name == "encoding" }.map(\.value), ["pcm"])
        XCTAssertEqual(items.filter { $0.name == "interim_results" }.map(\.value), ["true"])
        XCTAssertTrue(items.filter { $0.name == "language" }.isEmpty)
        XCTAssertEqual(items.filter { $0.name == "keyterm" }.compactMap(\.value), ["FluidVoice", "Grok"])
        XCTAssertFalse(url.absoluteString.contains("endpointing"))
        XCTAssertFalse(url.absoluteString.contains("smart_turn"))
        XCTAssertFalse(url.absoluteString.contains("diarize"))
    }

    func testURLMapsFilAndDoesNotSendTl() {
        let url = GrokSTTWebSocketSession.makeURL(
            configuration: .init(sampleRate: 16_000, languageCode: "fil", keyterms: [], interimResults: true)
        )
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "language" }?.value, "fil")
        XCTAssertFalse(url.absoluteString.contains("tl="))
    }

    func testStartWaitsForCreatedBeforeAppend() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )

        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        session.append(pcm16: Data(count: 32))
        XCTAssertEqual(session.debugAppendedFrameCount, 0)
        XCTAssertEqual(connection.sentBinary.count, 0)

        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        XCTAssertEqual(session.currentState, .streaming)

        session.append(pcm16: Data(count: GrokSTTAudioConverter.bytesPerFrame))
        await grokSTTAssertEventually { connection.sentBinary.count == 1 }
        XCTAssertEqual(connection.sentBinary.first?.count, GrokSTTAudioConverter.bytesPerFrame)
        XCTAssertTrue(connection.sentText.isEmpty)
    }

    func testCancelDoesNotSendAudioDone() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        session.append(pcm16: Data(count: 8))
        session.cancel()
        XCTAssertFalse(session.debugAudioDoneSent)
        XCTAssertTrue(connection.closed)
        XCTAssertFalse(connection.sentText.contains { $0.contains("audio.done") })
    }

    func testEmptyDoneKeepsPartialsAndFinishSucceeds() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "hello there"])

        let finish = Task.detached { try await session.finish() }
        await grokSTTAssertEventually { connection.sentText.contains { $0.contains("audio.done") } }
        connection.emitJSON(["type": "transcript.done", "text": "", "duration": 1.1])
        let text = try await finish.value
        XCTAssertEqual(text, "hello there")
        XCTAssertTrue(session.debugAudioDoneSent)
    }

    func testUtteranceFinalRestatementIsNotAppendedToItsPieces() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "debug builds.", "is_final": true, "speech_final": false])
        connection.emitJSON(["type": "transcript.partial", "start": 1.5, "text": "Using Grok.", "is_final": false, "speech_final": false])
        connection.emitJSON([
            "type": "transcript.partial", "start": 0, "text": "debug builds. Using Grok.", "is_final": true, "speech_final": true,
        ])

        let finish = Task.detached { try await session.finish() }
        await grokSTTAssertEventually { connection.sentText.contains { $0.contains("audio.done") } }
        connection.emitJSON(["type": "transcript.done", "text": ""])
        let text = try await finish.value
        XCTAssertEqual(text, "debug builds. Using Grok.")
    }

    func testWordTimesAreReadFromTheStreamOrTheUtterance() throws {
        func heard(_ json: String, final: Bool = true) throws -> Double? {
            try JSONDecoder().decode(GrokSTTEventTiming.self, from: Data(json.utf8)).heardThrough(isUtteranceFinal: final)
        }
        // A second sentence, longer than the wait before it, with times from its own start.
        let fromUtterance = #"{"start": 1.5, "duration": 2.5, "words": [{"start": 0, "end": 0.4}, {"start": 2.1, "end": 2.5}]}"#
        XCTAssertEqual(try XCTUnwrap(heard(fromUtterance)), 4.4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(heard(fromUtterance, final: false)), 4, accuracy: 0.001)
        // The same sentence with times from the start of the stream.
        let fromStream = #"{"start": 1.5, "duration": 2.5, "words": [{"start": 1.5, "end": 1.9}, {"start": 3.6, "end": 4.0}]}"#
        XCTAssertEqual(try XCTUnwrap(heard(fromStream)), 4.4, accuracy: 0.001)
        // A short word rounded to just before its own event is not five seconds later.
        let rounded = #"{"start": 5.01, "duration": 0.05, "words": [{"start": 4.98, "end": 5.0}]}"#
        XCTAssertEqual(try XCTUnwrap(heard(rounded)), 5.4, accuracy: 0.001)
        // A word can't end after its event does.
        XCTAssertEqual(try XCTUnwrap(heard(#"{"start": 0, "duration": 2, "words": [{"start": 1, "end": 90}]}"#)), 2.4, accuracy: 0.001)
        // Nonsense in the event's own times costs all of its timing.
        XCTAssertThrowsError(try heard(#"{"start": 0, "duration": -1, "words": [{"start": 1, "end": 90}]}"#))
        XCTAssertThrowsError(try heard(#"{"start": -1, "duration": 2}"#))
        XCTAssertNil(try heard(#"{"start": 0, "duration": 2}"#, final: false))
    }

    func testHeardThroughFollowsTheAudioEachEventAccountsFor() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        XCTAssertEqual(session.livePreview.heardThrough, 0)

        func words(_ text: String, end: Double) -> [[String: Any]] { [["text": text, "start": end - 0.3, "end": end]] }

        connection.emitJSON(["type": "transcript.partial", "start": 0, "duration": 1.5, "text": "send it", "words": words("it", end: 1.2)])
        await grokSTTAssertEventually { session.transcript == "send it" }
        XCTAssertEqual(session.livePreview.heardThrough, 1.2, accuracy: 0.001)

        // The event spans newer audio, but its text doesn't show it yet.
        connection.emitJSON(["type": "transcript.partial", "start": 0, "duration": 2.5, "text": "send it", "words": words("it", end: 1.2)])
        connection.emitJSON(["type": "transcript.partial", "start": 0, "duration": 2.8, "text": ""])
        connection.emitJSON(["type": "transcript.partial", "start": 0, "duration": 2.9, "text": "send it.", "words": words("it.", end: 1.2)])
        await grokSTTAssertEventually { session.transcript == "send it." }
        XCTAssertEqual(session.livePreview.heardThrough, 1.2, accuracy: 0.001)

        // A longer guess that is taken back takes its coverage with it.
        connection.emitJSON(["type": "transcript.partial", "start": 0, "duration": 2.9, "text": "send it tomorrow", "words": words("tomorrow", end: 2.5)])
        await grokSTTAssertEventually { session.livePreview == GrokSTTLivePreview(text: "send it tomorrow", heardThrough: 2.5) }
        connection.emitJSON(["type": "transcript.partial", "start": 0, "duration": 2.9, "text": "send it", "words": words("it", end: 1.2)])
        await grokSTTAssertEventually { session.livePreview == GrokSTTLivePreview(text: "send it", heardThrough: 1.2) }

        // Timing in a shape we don't know must not lose the text. It vouches for nothing.
        connection.emitJSON(["type": "transcript.partial", "start": 0, "duration": 9, "text": "one two three", "words": "changed"])
        await grokSTTAssertEventually { session.transcript == "one two three" }
        XCTAssertEqual(session.livePreview.heardThrough, 0)

        // An utterance ends after silence that `duration` may not include.
        connection.emitJSON([
            "type": "transcript.partial", "start": 0, "duration": 2, "text": "One two three.", "is_final": true, "speech_final": true,
            "words": words("three.", end: 2),
        ])
        await grokSTTAssertEventually { session.transcript == "One two three." }
        XCTAssertEqual(session.livePreview.heardThrough, 2.4, accuracy: 0.001)

        // If it does include the silence, nothing is added on top.
        connection.emitJSON([
            "type": "transcript.partial", "start": 3, "duration": 1.4, "text": "Four.", "is_final": true, "speech_final": true,
            "words": [["text": "Four.", "start": 3.1, "end": 4.0]],
        ])
        await grokSTTAssertEventually { session.transcript == "One two three. Four." }
        XCTAssertEqual(session.livePreview.heardThrough, 4.4, accuracy: 0.001)
        session.cancel()
    }

    func testPreAudioDoneDropDoesNotReturnPartials() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "partial-must-not-insert"])
        connection.emitError(GrokSTTError.socketClosed(code: 1006))
        await grokSTTAssertEventually { session.transportError != nil }

        do {
            _ = try await Task.detached { try await session.finish() }.value
            XCTFail("pre-audio.done drop must throw")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .socketClosed(code: 1006))
        }
        XCTAssertEqual(session.transcript, "partial-must-not-insert")
        XCTAssertFalse(session.debugAudioDoneSent)
        XCTAssertNotNil(session.transportError)
    }

    func testPostDoneTransportErrorFailsInsteadOfReturningPartials() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "kept"])

        let finish = Task.detached { try await session.finish() }
        await grokSTTAssertEventually { session.debugAudioDoneSent }
        connection.emitError(GrokSTTError.socketClosed(code: 1006))
        do {
            _ = try await finish.value
            XCTFail("a drop before transcript.done must not promote partials to final text")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .socketClosed(code: 1006))
        }
        XCTAssertEqual(session.transcript, "kept")
        session.cancel()
        XCTAssertTrue(connection.closed)
    }

    func testAppendAfterMidStreamTransportFailureIsSafeNoOp() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitError(GrokSTTError.socketClosed(code: 1006))
        await grokSTTAssertEventually { session.transportError != nil }
        XCTAssertEqual(session.currentState, .failed)

        // The pump can race the receive-loop failure; this must not trap Debug builds.
        session.append(pcm16: Data(count: GrokSTTAudioConverter.bytesPerFrame))
        XCTAssertEqual(session.debugAppendedFrameCount, 0)
        XCTAssertFalse(session.debugAudioDoneSent)
    }

    func testHandoffThenFinishSendsFromSampleZero() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let pcm = [Float](repeating: 0.25, count: 3_200)
        session.handoffUnsentPCM(pcm)
        let start = Task.detached { try await session.start() }
        let finish = Task.detached { try await session.finish() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        await grokSTTAssertEventually { connection.sentBinary.count >= 2 }
        connection.emitJSON(["type": "transcript.done", "text": "from-handoff"])
        let text = try await finish.value
        _ = try await start.value
        XCTAssertEqual(text, "from-handoff")
        XCTAssertEqual(connection.sentBinary.reduce(0) { $0 + $1.count }, 3_200 * 2)
        XCTAssertTrue(session.debugAudioDoneSent)
    }

    func testCLIUnauthorizedReconnectsOnce() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        transport.enqueueConnectFailure(GrokSTTError.unauthorized)
        let second = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(second)
        let resolver = RecordingGrokSTTResolver(
            source: .grokCLISession,
            bearer: "cli-first",
            alternateBearer: "cli-second"
        )
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: resolver,
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.requests.count == 2 }
        second.emitJSON(["type": "transcript.created"])
        try await start.value
        XCTAssertEqual(resolver.unauthorizedCallCount, 1)
        XCTAssertEqual(session.currentState, .streaming)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertTrue(transport.requests.allSatisfy { request in
            (request.value(forHTTPHeaderField: "Authorization") ?? "").hasPrefix("Bearer ")
        })
    }

    func testAPIKeyUnauthorizedDoesNotReconnect() async {
        let transport = FakeGrokSTTWebSocketTransport()
        transport.enqueueConnectFailure(GrokSTTError.unauthorized)
        let resolver = RecordingGrokSTTResolver(source: .apiKey, alternateBearer: "should-not-use")
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: resolver,
            transport: transport
        )
        do {
            try await Task.detached { try await session.start() }.value
            XCTFail("API key 401 must not reconnect")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .unauthorized)
        }
        XCTAssertEqual(resolver.unauthorizedCallCount, 0)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testAuthorizationHeaderIsBearerAndRequestDoesNotLogToken() {
        let credential = GrokSTTCredential(
            bearer: "super-secret-token-value",
            source: .apiKey,
            expiresAt: nil,
            accountLabel: nil
        )
        let request = GrokSTTWebSocketSession.makeRequest(
            configuration: .grokDictation,
            credential: credential
        )
        let header = request.value(forHTTPHeaderField: "Authorization") ?? ""
        XCTAssertTrue(header.hasPrefix("Bearer "))
        XCTAssertGreaterThan(header.count, 8)
        XCTAssertEqual(request.timeoutInterval, 20)
        let dump = GrokSTTLog.describeRequest(request)
        XCTAssertFalse(dump.contains("super-secret-token-value"))
        XCTAssertTrue(dump.localizedCaseInsensitiveContains("redacted"))
        XCTAssertTrue(dump.contains("(body omitted)"))
    }

    func testStartAndFinishRunOffMainActor() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        try await Task.detached {
            let start = Task { try await session.start() }
            while transport.connections.isEmpty {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            connection.emitJSON(["type": "transcript.created"])
            try await start.value
            connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "off-main"])
            let finish = Task { try await session.finish() }
            while !session.debugAudioDoneSent {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            connection.emitJSON(["type": "transcript.done", "text": "off-main"])
            let text = try await finish.value
            XCTAssertEqual(text, "off-main")
        }.value
    }

    func testFinishAfterCreatedBudgetStillSendsAudioDone() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "long-hold"])
        session.debugBackdateConnectStart(by: GrokSTTWebSocketSession.createdBudget + 5)

        let finish = Task.detached { try await session.finish() }
        await grokSTTAssertEventually { connection.sentText.contains { $0.contains("audio.done") } }
        connection.emitJSON(["type": "transcript.done", "text": "long-hold"])
        let text = try await finish.value
        XCTAssertEqual(text, "long-hold")
        XCTAssertTrue(session.debugAudioDoneSent)
        XCTAssertNotEqual(session.currentState, .failed)
    }

    func testDropDuringAudioDoneSendIsPreDone() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let sendStarted = TestGate()
        let sendHold = TestGate()
        connection.setSendTextHook {
            sendStarted.signal()
            await sendHold.wait()
        }
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "must-not-insert"])

        let finish = Task.detached { try await session.finish() }
        await sendStarted.wait()
        XCTAssertFalse(session.debugAudioDoneSent)
        connection.emitError(GrokSTTError.socketClosed(code: 1006))
        await grokSTTAssertEventually { session.transportError != nil }
        sendHold.signal()

        do {
            _ = try await finish.value
            XCTFail("drop before audio.done send must throw")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .socketClosed(code: 1006))
        }
        XCTAssertFalse(session.debugAudioDoneSent)
        XCTAssertEqual(session.transcript, "must-not-insert")
    }

    func testSerializedSenderSendsFramesBeforeAudioDone() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let firstStarted = TestGate()
        let firstHold = TestGate()
        let sendCount = TestCounter()
        connection.setSendDataHook {
            let n = sendCount.incrementAndGet()
            if n == 1 {
                firstStarted.signal()
                await firstHold.wait()
            }
        }
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value

        let frameA = Data(repeating: 1, count: 8)
        let frameB = Data(repeating: 2, count: 8)
        session.append(pcm16: frameA)
        await firstStarted.wait()
        session.append(pcm16: frameB)
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "ordered"])

        let finish = Task.detached { try await session.finish() }
        await grokSTTAssertEventually { session.queuedAudioFrameCount >= 1 }
        firstHold.signal()
        await grokSTTAssertEventually { connection.sentText.contains { $0.contains("audio.done") } }
        connection.emitJSON(["type": "transcript.done", "text": "ordered"])
        let text = try await finish.value
        XCTAssertEqual(text, "ordered")
        XCTAssertEqual(connection.sentBinary, [frameA, frameB])
        XCTAssertEqual(connection.sentText.filter { $0.contains("audio.done") }.count, 1)
        XCTAssertTrue(session.debugAudioDoneSent)
    }

    func testEmptyDoneTimeoutClosesAndThrows() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport,
            doneTimeout: 0.15
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value

        do {
            _ = try await Task.detached { try await session.finish() }.value
            XCTFail("empty done-timeout must throw")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .timeout)
        }
        XCTAssertTrue(connection.closed)
        XCTAssertTrue(session.debugAudioDoneSent)
        XCTAssertEqual(session.currentState, .failed)
    }

    func testWebSocketSessionConfigurationDoesNotCapResourceToConnectTimeout() {
        let configuration = GrokSTTURLSessionWebSocketConnection.makeSessionConfiguration()
        XCTAssertFalse(configuration.waitsForConnectivity)
        XCTAssertEqual(
            configuration.timeoutIntervalForRequest,
            GrokSTTURLSessionWebSocketTransport.connectTimeout
        )
        XCTAssertNotEqual(
            configuration.timeoutIntervalForResource,
            GrokSTTURLSessionWebSocketTransport.connectTimeout
        )
        XCTAssertTrue(
            configuration.timeoutIntervalForResource == 0
                || configuration.timeoutIntervalForResource > 10 * 60,
            "resource timeout must not cap a long dictation hold"
        )
    }

    func testDelayedResolverHangingConnectTimesOutWithinCreatedBudget() async {
        let transport = FakeGrokSTTWebSocketTransport()
        transport.hangNextConnect()
        let resolver = RecordingGrokSTTResolver()
        resolver.resolveDelayNanoseconds = 150_000_000
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: resolver,
            transport: transport,
            createdBudget: 0.6
        )
        let started = Date()
        do {
            try await Task.detached { try await session.start() }.value
            XCTFail("delayed resolver plus hanging connect must timeout")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .timeout)
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 2, "created budget must bound handshake, not add a fresh 20s connect")
        XCTAssertGreaterThanOrEqual(elapsed, 0.45)
        XCTAssertTrue(transport.connectWasCancelled)
        XCTAssertEqual(transport.requests.count, 1)
        let handshakeTimeout = transport.requests.first?.timeoutInterval ?? -1
        XCTAssertGreaterThan(handshakeTimeout, 0)
        XCTAssertLessThan(handshakeTimeout, 0.6)
    }

    func testCancelDuringConnectAbortsPendingOpen() async {
        let transport = FakeGrokSTTWebSocketTransport()
        transport.hangNextConnect()
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport
        )
        let start = Task.detached { try await session.start() }
        await transport.connectStarted.wait()
        start.cancel()
        session.cancel()
        do {
            try await start.value
            XCTFail("cancel during connect must not hang")
        } catch {
            let grok = error as? GrokSTTError
            XCTAssertTrue(
                grok == .cancelled || error is CancellationError,
                "expected cancelled, got \(error)"
            )
        }
        XCTAssertTrue(transport.connectWasCancelled)
        XCTAssertEqual(session.currentState, .cancelled)
    }

    func testFailedOpenCleansUpOnUnauthorized() async throws {
        let server = try LoopbackHTTPStatusServer(statusCode: 401)
        defer { server.stop() }
        let transport = GrokSTTURLSessionWebSocketTransport()
        var request = try URLRequest(url: XCTUnwrap(URL(string: "ws://127.0.0.1:\(server.port)/v1/stt")))
        request.setValue("Bearer xai-bad-key", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 3
        do {
            _ = try await transport.connect(request: request)
            XCTFail("401 upgrade must fail")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .unauthorized)
        }
        XCTAssertEqual(transport.debugLastConnection?.debugIsClosed, true)
        XCTAssertEqual(transport.debugLastConnection?.debugRetainsURLSession, false)
    }

    func testFailedOpenCleansUpOnOffline() async throws {
        let transport = GrokSTTURLSessionWebSocketTransport()
        var request = try URLRequest(url: XCTUnwrap(URL(string: "ws://127.0.0.1:1/v1/stt")))
        request.setValue("Bearer xai-test-key", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 2
        do {
            _ = try await transport.connect(request: request)
            XCTFail("offline upgrade must fail")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .offline)
        }
        XCTAssertEqual(transport.debugLastConnection?.debugIsClosed, true)
        XCTAssertEqual(transport.debugLastConnection?.debugRetainsURLSession, false)
    }

    func testPartialDoneTimeoutFailsAndCloses() async throws {
        let transport = FakeGrokSTTWebSocketTransport()
        let connection = FakeGrokSTTWebSocketConnection()
        transport.enqueueConnection(connection)
        let session = GrokSTTWebSocketSession(
            configuration: .grokDictation,
            resolver: RecordingGrokSTTResolver(),
            transport: transport,
            doneTimeout: 0.15
        )
        let start = Task.detached { try await session.start() }
        await grokSTTAssertEventually { transport.connections.count == 1 }
        connection.emitJSON(["type": "transcript.created"])
        try await start.value
        connection.emitJSON(["type": "transcript.partial", "start": 0, "text": "kept-on-timeout"])

        do {
            _ = try await Task.detached { try await session.finish() }.value
            XCTFail("a missing transcript.done must not promote partials to final text")
        } catch {
            XCTAssertEqual(error as? GrokSTTError, .timeout)
        }
        XCTAssertTrue(connection.closed)
        XCTAssertTrue(session.debugAudioDoneSent)
        XCTAssertEqual(session.currentState, .failed)
    }
}
