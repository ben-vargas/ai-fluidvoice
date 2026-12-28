import Foundation

/// One dictation = one xAI WebSocket session. Off MainActor. Audio send is gated on `transcript.created`.
final nonisolated class GrokSTTWebSocketSession: NSObject, StreamingTranscriptionSession, @unchecked Sendable {
    // swiftlint:disable:next force_unwrapping
    static let endpoint = URL(string: "wss://api.x.ai/v1/stt")!
    static let createdBudget: TimeInterval = 20
    static let doneTimeout: TimeInterval = 3
    /// xAI's default `endpointing`: the silence it hears before it ends an utterance.
    static let endpointingSilence: TimeInterval = 0.4

    enum State: String {
        case idle
        case connecting
        case waitCreated
        case streaming
        case finishing
        case complete
        case cancelled
        case failed
    }

    private enum OutboundItem {
        case frame(Data)
        case text(String, CheckedContinuation<Void, Error>)
    }

    private let configuration: StreamingSTTSessionConfiguration
    private let resolver: any GrokSTTCredentialResolving
    private let transport: any GrokSTTWebSocketTransporting
    private let createdBudget: TimeInterval
    private let doneTimeout: TimeInterval
    private let lock = NSLock()

    private var assembler = GrokSTTTranscriptAssembler()
    private var state: State = .idle
    private var stickyError: GrokSTTError?
    private var handoffSamples: [Float] = []
    private var outbound: [OutboundItem] = []
    private var onPartialHandler: (@MainActor (String) -> Void)?
    private var onUtteranceEventHandler: (@Sendable (Double, String, Bool) -> Void)?
    private var connection: (any GrokSTTWebSocketConnection)?
    private var receiveTask: Task<Void, Never>?
    private var connectStartedAt: Date?
    private var firstPartialAt: Date?
    private var audioDoneAt: Date?
    private var partialEventCount = 0
    private var audioDoneSent = false
    private var appendedFrameCount = 0
    private var didRetryUnauthorized = false
    private var createdWaiters: [CheckedContinuation<Void, Error>] = []
    private var finishWaiters: [CheckedContinuation<String, Error>] = []
    private var connectAbortWaiters: [CheckedContinuation<Void, Error>] = []
    private var connectAborted = false
    private var senderRunning = false

    init(
        configuration: StreamingSTTSessionConfiguration,
        resolver: any GrokSTTCredentialResolving,
        transport: any GrokSTTWebSocketTransporting = GrokSTTURLSessionWebSocketTransport(),
        createdBudget: TimeInterval = GrokSTTWebSocketSession.createdBudget,
        doneTimeout: TimeInterval = GrokSTTWebSocketSession.doneTimeout
    ) {
        self.configuration = configuration
        self.resolver = resolver
        self.transport = transport
        self.createdBudget = createdBudget
        self.doneTimeout = doneTimeout
        super.init()
    }

    var transcript: String {
        self.lock.withLock { self.assembler.transcript }
    }

    var livePreview: GrokSTTLivePreview {
        self.lock.withLock { GrokSTTLivePreview(text: self.assembler.transcript, heardThrough: self.assembler.heardThrough) }
    }

    var transportError: GrokSTTError? {
        self.lock.withLock { self.stickyError }
    }

    var onPartial: (@MainActor (String) -> Void)? {
        get { self.lock.withLock { self.onPartialHandler } }
        set { self.lock.withLock { self.onPartialHandler = newValue } }
    }

    /// Meeting captions read each `transcript.partial` as it arrives, in order, on the receive
    /// task. Dictation uses the assembled `onPartial` snapshot instead.
    var onUtteranceEvent: (@Sendable (_ start: Double, _ text: String, _ isUtteranceFinal: Bool) -> Void)? {
        get { self.lock.withLock { self.onUtteranceEventHandler } }
        set { self.lock.withLock { self.onUtteranceEventHandler = newValue } }
    }

    var queuedAudioFrameCount: Int {
        self.lock.withLock {
            self.outbound.reduce(0) { count, item in
                if case .frame = item { return count + 1 }
                return count
            }
        }
    }

    var currentState: State {
        self.lock.withLock { self.state }
    }

    var debugAudioDoneSent: Bool {
        self.lock.withLock { self.audioDoneSent }
    }

    var debugAppendedFrameCount: Int {
        self.lock.withLock { self.appendedFrameCount }
    }

    #if DEBUG
    func debugBackdateConnectStart(by interval: TimeInterval) {
        self.lock.withLock {
            let started = self.connectStartedAt ?? Date()
            self.connectStartedAt = started.addingTimeInterval(-interval)
        }
    }
    #endif

    @concurrent func start() async throws {
        #if DEBUG
        assert(!Thread.isMainThread, "GrokSTTWebSocketSession.start() must run off the main thread")
        #endif

        let alreadyStarted: Bool = self.lock.withLock {
            if self.state == .idle {
                self.state = .connecting
                self.connectStartedAt = Date()
                return false
            }
            return true
        }
        if alreadyStarted {
            try await self.waitUntilCreated()
            return
        }

        GrokSTTLog.info("session_start")

        do {
            try await self.connectAndWaitCreated()
        } catch is CancellationError {
            self.fail(.cancelled, close: true)
            throw GrokSTTError.cancelled
        } catch {
            self.fail(self.mapError(error), close: true)
            throw self.lock.withLock { self.stickyError } ?? self.mapError(error)
        }
    }

    func append(pcm16: Data) {
        self.lock.lock()
        if self.state != .streaming {
            #if DEBUG
            let audioDone = self.audioDoneSent
            #endif
            self.lock.unlock()
            // Not asserted on state alone: the pump can legally race a receive-loop
            // failure (`.failed`) or an Esc cancel between its gate check and this
            // call — a retryable mid-hold drop must not trap Debug builds. Only a
            // sent `audio.done` proves `finish()` ran with the pump still appending.
            #if DEBUG
            assert(!audioDone, "append(pcm16:) after audio.done is illegal")
            #endif
            return
        }
        self.outbound.append(.frame(pcm16))
        self.appendedFrameCount += 1
        let shouldKick = !self.senderRunning
        if shouldKick {
            self.senderRunning = true
        }
        self.lock.unlock()
        if shouldKick {
            Task.detached { [weak self] in
                await self?.runOutboundSender()
            }
        }
    }

    func handoffUnsentPCM(_ samples: [Float]) {
        self.lock.withLock {
            if self.state == .streaming, self.appendedFrameCount > 0 {
                return
            }
            guard self.state == .waitCreated
                || self.state == .idle
                || self.state == .connecting
                || self.state == .streaming
            else {
                return
            }
            self.handoffSamples = samples
        }
    }

    @concurrent func finish() async throws -> String {
        #if DEBUG
        assert(!Thread.isMainThread, "GrokSTTWebSocketSession.finish() must run off the main thread")
        #endif

        let snapshot = self.lock.withLock { () -> (State, GrokSTTError?, Bool) in
            (self.state, self.stickyError, self.audioDoneSent)
        }
        if snapshot.0 == .cancelled {
            throw GrokSTTError.cancelled
        }
        if let error = snapshot.1, !snapshot.2 {
            throw error
        }
        if snapshot.0 == .complete {
            let text = self.transcript
            if text.isEmpty {
                throw GrokSTTError.emptyTranscript
            }
            return text
        }

        do {
            try await self.waitUntilCreated()
        } catch {
            throw self.mapError(error)
        }

        let preDoneError = self.lock.withLock { self.audioDoneSent ? nil : self.stickyError }
        if let preDoneError {
            throw preDoneError
        }

        try await self.flushHandoffIfNeeded()
        try await self.sendAudioDone()
        return try await self.waitForDone()
    }

    func cancel() {
        self.lock.lock()
        self.state = .cancelled
        self.connectAborted = true
        let outboundWaiters = self.abortOutboundLocked()
        let created = self.createdWaiters
        self.createdWaiters = []
        let finishers = self.finishWaiters
        self.finishWaiters = []
        let connectAbort = self.connectAbortWaiters
        self.connectAbortWaiters = []
        let connection = self.connection
        self.connection = nil
        let receiveTask = self.receiveTask
        self.receiveTask = nil
        self.lock.unlock()

        outboundWaiters.forEach { $0.resume(throwing: GrokSTTError.cancelled) }
        created.forEach { $0.resume(throwing: GrokSTTError.cancelled) }
        finishers.forEach { $0.resume(throwing: GrokSTTError.cancelled) }
        connectAbort.forEach { $0.resume(throwing: GrokSTTError.cancelled) }
        receiveTask?.cancel()
        // Close even from a terminal state: a completed session may still hold a
        // connection (post-`audio.done` transport failure resolved with text), and
        // `close()` is idempotent — skipping it here would leak the URLSession.
        connection?.close()
    }

    static func makeURL(configuration: StreamingSTTSessionConfiguration) -> URL {
        var components = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false) ?? URLComponents()
        var items: [URLQueryItem] = [
            URLQueryItem(name: "sample_rate", value: "\(configuration.sampleRate)"),
            URLQueryItem(name: "encoding", value: "pcm"),
            URLQueryItem(name: "interim_results", value: configuration.interimResults ? "true" : "false"),
        ]
        if let language = configuration.languageCode, !language.isEmpty {
            items.append(URLQueryItem(name: "language", value: language))
        }
        for term in configuration.keyterms {
            items.append(URLQueryItem(name: "keyterm", value: term))
        }
        components.queryItems = items
        return components.url ?? Self.endpoint
    }

    // MARK: - Connect

    private func connectAndWaitCreated() async throws {
        var credential = try await self.withCreatedBudget {
            try await self.resolver.resolveCredential()
        }

        while true {
            try Task.checkCancellation()
            let remaining = self.remainingCreatedBudget()
            if remaining <= 0 {
                throw GrokSTTError.timeout
            }
            // Every connect passes here, so a Cursor token can never reach xAI.
            guard !credential.service.isCursor else { throw GrokSTTError.needsXAISignIn }
            var request = Self.makeRequest(configuration: self.configuration, credential: credential)
            request.timeoutInterval = remaining
            GrokSTTLog.debug(GrokSTTLog.describeRequest(request))
            do {
                let connection = try await self.connectWithCreatedBudget(request: request)
                self.lock.withLock {
                    self.connection = connection
                    if self.state == .connecting {
                        self.state = .waitCreated
                    }
                }
                self.startReceiveLoop(connection)
                try await self.waitUntilCreated()
                return
            } catch {
                let mapped = self.mapError(error)
                if mapped == .unauthorized,
                   credential.source == .grokCLISession,
                   !self.lock.withLock({ self.didRetryUnauthorized })
                {
                    self.lock.withLock { self.didRetryUnauthorized = true }
                    let rejectedFingerprint = credential.bearerFingerprint
                    credential = try await self.withCreatedBudget {
                        try await self.resolver.resolveCredentialAfterUnauthorized(
                            rejectedBearerFingerprint: rejectedFingerprint
                        )
                    }
                    self.closeConnection()
                    continue
                }
                throw mapped
            }
        }
    }

    private func connectWithCreatedBudget(request: URLRequest) async throws -> any GrokSTTWebSocketConnection {
        try await self.withCreatedBudget {
            try UncheckedConnection(connection: await self.transport.connect(request: request))
        }.connection
    }

    private func withCreatedBudget<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let remaining = self.remainingCreatedBudget()
        if remaining <= 0 {
            throw GrokSTTError.timeout
        }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: Self.nanoseconds(for: remaining))
                throw GrokSTTError.timeout
            }
            group.addTask {
                try await self.awaitConnectAbort()
                throw GrokSTTError.cancelled
            }
            do {
                guard let value = try await group.next() else { throw GrokSTTError.cancelled }
                group.cancelAll()
                return value
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private func awaitConnectAbort() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.lock.lock()
                if Task.isCancelled {
                    self.lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if self.connectAborted || self.state == .cancelled {
                    self.lock.unlock()
                    continuation.resume(throwing: GrokSTTError.cancelled)
                    return
                }
                self.connectAbortWaiters.append(continuation)
                self.lock.unlock()
            }
        } onCancel: {
            self.lock.lock()
            let waiters = self.connectAbortWaiters
            self.connectAbortWaiters = []
            self.lock.unlock()
            waiters.forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    private static func nanoseconds(for interval: TimeInterval) -> UInt64 {
        let nanoseconds = interval * 1_000_000_000
        if nanoseconds <= 0 { return 0 }
        if nanoseconds >= Double(UInt64.max) { return UInt64.max }
        return UInt64(nanoseconds)
    }

    static func makeRequest(
        configuration: StreamingSTTSessionConfiguration,
        credential: GrokSTTCredential
    ) -> URLRequest {
        var request = URLRequest(url: Self.makeURL(configuration: configuration))
        request.setValue("Bearer \(credential.bearer)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = GrokSTTURLSessionWebSocketTransport.connectTimeout
        return request
    }

    private func startReceiveLoop(_ connection: any GrokSTTWebSocketConnection) {
        let task = Task.detached { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let message = try await connection.receive()
                    self.handle(message)
                } catch {
                    if Task.isCancelled { return }
                    self.handleTransportFailure(error)
                    return
                }
            }
        }
        self.lock.withLock {
            self.receiveTask?.cancel()
            self.receiveTask = task
        }
    }

    private func handle(_ message: GrokSTTWebSocketMessage) {
        switch message {
        case let .text(text):
            self.handleJSONText(text)
        case .data:
            break
        }
    }

    private func handleJSONText(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let event = try? JSONDecoder().decode(GrokSTTServerEvent.self, from: data)
        else {
            return
        }
        switch event.type {
        case "transcript.created":
            self.markCreated()
        case "transcript.partial":
            self.recordPartial(
                start: event.start ?? 0,
                text: event.text ?? "",
                isUtteranceFinal: event.isFinal == true && event.speechFinal == true,
                timing: try? JSONDecoder().decode(GrokSTTEventTiming.self, from: data)
            )
        case "transcript.done":
            self.recordDone(text: event.text ?? "")
        case "error":
            self.fail(
                GrokSTTError.server(
                    status: 500,
                    message: GrokSTTSanitizedMessage(event.message ?? "server error")
                ),
                close: true
            )
        default:
            break
        }
    }

    private func markCreated() {
        var waiters: [CheckedContinuation<Void, Error>] = []
        let waitMs: Int
        self.lock.lock()
        if self.state == .waitCreated || self.state == .connecting || self.state == .idle {
            self.state = .streaming
        }
        waitMs = GrokSTTLog.milliseconds(since: self.connectStartedAt)
        waiters = self.createdWaiters
        self.createdWaiters = []
        self.lock.unlock()
        GrokSTTLog.info("transcript.created waitMs=\(waitMs)")
        waiters.forEach { $0.resume() }
    }

    private func recordPartial(start: Double, text: String, isUtteranceFinal: Bool, timing: GrokSTTEventTiming?) {
        let snapshot: String
        let firstByteMs: Int?
        self.lock.lock()
        self.partialEventCount += 1
        var firstByte: Int?
        if self.firstPartialAt == nil {
            self.firstPartialAt = Date()
            firstByte = GrokSTTLog.milliseconds(since: self.connectStartedAt)
        }
        firstByteMs = firstByte
        self.assembler.record(
            start: start,
            text: text,
            isUtteranceFinal: isUtteranceFinal,
            heardThrough: timing?.heardThrough(isUtteranceFinal: isUtteranceFinal)
        )
        snapshot = self.assembler.transcript
        self.lock.unlock()
        if let firstByteMs {
            GrokSTTLog.info("first-byte ms=\(firstByteMs)")
        }
        if !text.isEmpty {
            GrokSTTLog.debug("partial start=\(start) utteranceFinal=\(isUtteranceFinal) text=\(GrokSTTLog.truncatedTranscript(text))")
        }
        self.onUtteranceEvent?(start, text, isUtteranceFinal)
        let handler = self.onPartial
        guard !snapshot.isEmpty, let handler else { return }
        Task { @MainActor in
            handler(snapshot)
        }
    }

    private func recordDone(text: String) {
        let assembled: String
        let doneMs: Int
        let partials: Int
        self.lock.lock()
        self.assembler.replaceWithServerText(text)
        if self.state != .cancelled {
            self.state = .complete
        }
        assembled = self.assembler.transcript
        doneMs = GrokSTTLog.milliseconds(since: self.audioDoneAt)
        partials = self.partialEventCount
        self.lock.unlock()
        GrokSTTLog.info("transcript.done ms=\(doneMs) partials=\(partials)")
        self.resumeFinishWaiters(.success(assembled))
        self.closeConnection()
    }

    /// Interim text is never final: a drop before `transcript.done`, even after `audio.done`,
    /// fails so the controller re-sends the whole recording over REST.
    private func handleTransportFailure(_ error: Error) {
        self.fail(self.mapError(error), close: false)
    }

    private func fail(_ error: GrokSTTError, close: Bool) {
        self.lock.lock()
        if self.stickyError == nil {
            self.stickyError = error
        }
        if self.state != .cancelled, self.state != .complete {
            self.state = .failed
        }
        let outboundWaiters = self.abortOutboundLocked()
        let created = self.createdWaiters
        self.createdWaiters = []
        let finishers = self.finishWaiters
        self.finishWaiters = []
        self.lock.unlock()
        outboundWaiters.forEach { $0.resume(throwing: error) }
        created.forEach { $0.resume(throwing: error) }
        finishers.forEach { $0.resume(throwing: error) }
        if close {
            self.closeConnection()
        }
    }

    private func waitUntilCreated() async throws {
        let (state, sticky) = self.lock.withLock { (self.state, self.stickyError) }
        switch state {
        case .streaming, .finishing, .complete:
            return
        case .cancelled:
            throw GrokSTTError.cancelled
        default:
            break
        }
        if let sticky { throw sticky }

        let remaining = self.remainingCreatedBudget()
        if remaining <= 0 {
            self.fail(.timeout, close: true)
            throw GrokSTTError.timeout
        }

        do {
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try await self.awaitCreatedGate()
                    return true
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    return false
                }
                let created = try await group.next() ?? false
                if !created {
                    self.fail(.timeout, close: true)
                }
                group.cancelAll()
                if !created {
                    throw GrokSTTError.timeout
                }
            }
        } catch let error as GrokSTTError {
            throw error
        } catch is CancellationError {
            throw self.lock.withLock { self.stickyError } ?? GrokSTTError.cancelled
        } catch {
            throw self.mapError(error)
        }
    }

    private func awaitCreatedGate() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.lock.lock()
                if Task.isCancelled {
                    self.lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if self.state == .streaming || self.state == .finishing || self.state == .complete {
                    self.lock.unlock()
                    continuation.resume()
                    return
                }
                if self.state == .cancelled {
                    self.lock.unlock()
                    continuation.resume(throwing: GrokSTTError.cancelled)
                    return
                }
                if let error = self.stickyError {
                    self.lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                self.createdWaiters.append(continuation)
                self.lock.unlock()
            }
        } onCancel: {
            self.lock.lock()
            let waiters = self.createdWaiters
            self.createdWaiters = []
            self.lock.unlock()
            waiters.forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    private func remainingCreatedBudget() -> TimeInterval {
        let started = self.lock.withLock { self.connectStartedAt } ?? Date()
        return self.createdBudget - Date().timeIntervalSince(started)
    }

    private func flushHandoffIfNeeded() async throws {
        let samples: [Float] = self.lock.withLock {
            let copy = self.handoffSamples
            self.handoffSamples = []
            return copy
        }
        guard !samples.isEmpty else { return }
        let frameSize = GrokSTTAudioConverter.samplesPerFrame
        var frames: [Data] = []
        var offset = 0
        while offset < samples.count {
            let end = min(offset + frameSize, samples.count)
            frames.append(GrokSTTAudioConverter.pcm16LE(fromFloat32: samples[offset..<end]))
            offset = end
        }
        let shouldKick = self.lock.withLock {
            for frame in frames {
                self.outbound.append(.frame(frame))
            }
            let shouldKick = !self.senderRunning
            if shouldKick {
                self.senderRunning = true
            }
            return shouldKick
        }
        if shouldKick {
            Task.detached { [weak self] in
                await self?.runOutboundSender()
            }
        }
    }

    private func sendAudioDone() async throws {
        let already = self.lock.withLock { self.audioDoneSent }
        if already { return }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.lock.lock()
            if self.audioDoneSent {
                self.lock.unlock()
                continuation.resume()
                return
            }
            if self.state == .cancelled {
                self.lock.unlock()
                continuation.resume(throwing: GrokSTTError.cancelled)
                return
            }
            if let error = self.stickyError {
                self.lock.unlock()
                continuation.resume(throwing: error)
                return
            }
            if self.state == .streaming || self.state == .waitCreated {
                self.state = .finishing
            }
            self.outbound.append(.text(#"{"type":"audio.done"}"#, continuation))
            let shouldKick = !self.senderRunning
            if shouldKick {
                self.senderRunning = true
            }
            self.lock.unlock()
            if shouldKick {
                Task.detached { [weak self] in
                    await self?.runOutboundSender()
                }
            }
        }
    }

    private func waitForDone() async throws -> String {
        enum DoneWait: Sendable {
            case text(String)
            case timedOut
        }

        do {
            return try await withThrowingTaskGroup(of: DoneWait.self) { group in
                group.addTask {
                    try .text(await self.awaitDoneGate())
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(self.doneTimeout * 1_000_000_000))
                    return .timedOut
                }
                let first = try await group.next() ?? .timedOut
                switch first {
                case let .text(text):
                    group.cancelAll()
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        self.fail(.timeout, close: true)
                        throw GrokSTTError.timeout
                    }
                    self.lock.withLock {
                        if self.state != .cancelled {
                            self.state = .complete
                        }
                    }
                    self.resumeFinishWaiters(.success(text))
                    return text
                case .timedOut:
                    // Interim text may still lack the last words, so a missing
                    // `transcript.done` is a failure and the controller falls back to REST.
                    self.fail(.timeout, close: true)
                    group.cancelAll()
                    throw GrokSTTError.timeout
                }
            }
        } catch let error as GrokSTTError {
            throw error
        } catch is CancellationError {
            throw self.lock.withLock { self.stickyError } ?? GrokSTTError.cancelled
        } catch {
            throw self.mapError(error)
        }
    }

    private func awaitDoneGate() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                self.lock.lock()
                if Task.isCancelled {
                    self.lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if self.state == .complete {
                    let text = self.assembler.transcript
                    self.lock.unlock()
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        continuation.resume(throwing: GrokSTTError.timeout)
                    } else {
                        continuation.resume(returning: text)
                    }
                    return
                }
                if self.state == .cancelled {
                    self.lock.unlock()
                    continuation.resume(throwing: GrokSTTError.cancelled)
                    return
                }
                // The receive loop may have failed after audio.done but before we registered.
                if let error = self.stickyError {
                    self.lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                self.finishWaiters.append(continuation)
                self.lock.unlock()
            }
        } onCancel: {
            self.lock.lock()
            let waiters = self.finishWaiters
            self.finishWaiters = []
            self.lock.unlock()
            waiters.forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    private func resumeFinishWaiters(_ result: Result<String, Error>) {
        self.lock.lock()
        let waiters = self.finishWaiters
        self.finishWaiters = []
        self.lock.unlock()
        waiters.forEach { $0.resume(with: result) }
    }

    private func runOutboundSender() async {
        while true {
            enum Work {
                case idle
                case frame(Data)
                case text(String, CheckedContinuation<Void, Error>)
            }

            let work: Work = self.lock.withLock {
                if self.state == .cancelled || self.state == .failed
                    || (self.stickyError != nil && self.audioDoneSent == false)
                {
                    self.senderRunning = false
                    return .idle
                }
                guard let item = self.outbound.first else {
                    self.senderRunning = false
                    return .idle
                }
                self.outbound.removeFirst()
                switch item {
                case let .frame(data):
                    return .frame(data)
                case let .text(text, continuation):
                    return .text(text, continuation)
                }
            }

            switch work {
            case .idle:
                return
            case let .frame(data):
                do {
                    try await self.sendFrame(data)
                } catch {
                    self.handleTransportFailure(error)
                    return
                }
            case let .text(text, continuation):
                do {
                    // Start the audio.done → transcript.done clock at transmission,
                    // after earlier PCM frames have drained — not at queue insertion.
                    self.lock.withLock { self.audioDoneAt = Date() }
                    try await self.sendText(text)
                    let accepted: Result<Void, Error> = self.lock.withLock {
                        if self.state == .cancelled {
                            return .failure(GrokSTTError.cancelled)
                        }
                        if let error = self.stickyError, self.audioDoneSent == false {
                            return .failure(error)
                        }
                        self.audioDoneSent = true
                        if self.state == .streaming || self.state == .waitCreated {
                            self.state = .finishing
                        }
                        return .success(())
                    }
                    continuation.resume(with: accepted)
                    if case .failure = accepted {
                        return
                    }
                } catch {
                    continuation.resume(throwing: self.mapError(error))
                    self.handleTransportFailure(error)
                    return
                }
            }
        }
    }

    /// Caller must hold `lock`.
    private func abortOutboundLocked() -> [CheckedContinuation<Void, Error>] {
        var waiters: [CheckedContinuation<Void, Error>] = []
        for item in self.outbound {
            if case let .text(_, continuation) = item {
                waiters.append(continuation)
            }
        }
        self.outbound.removeAll()
        self.senderRunning = false
        return waiters
    }

    private func sendFrame(_ data: Data) async throws {
        let connection = try self.requireConnection()
        try await connection.send(data: data)
    }

    private func sendText(_ text: String) async throws {
        let connection = try self.requireConnection()
        try await connection.send(text: text)
    }

    private func requireConnection() throws -> any GrokSTTWebSocketConnection {
        try self.lock.withLock { () -> (any GrokSTTWebSocketConnection) in
            if self.state == .cancelled {
                throw GrokSTTError.cancelled
            }
            guard let connection = self.connection else {
                throw self.stickyError ?? GrokSTTError.socketClosed(code: 0)
            }
            return connection
        }
    }

    private func closeConnection() {
        self.lock.lock()
        let connection = self.connection
        self.connection = nil
        let receiveTask = self.receiveTask
        self.receiveTask = nil
        self.lock.unlock()
        receiveTask?.cancel()
        connection?.close()
    }

    private func mapError(_ error: Error) -> GrokSTTError {
        if error is CancellationError {
            return .cancelled
        }
        return GrokSTTTransportErrorMapper.map(error)
    }
}

private struct UncheckedConnection: @unchecked Sendable {
    let connection: any GrokSTTWebSocketConnection
}

private nonisolated struct GrokSTTServerEvent: Decodable {
    let type: String
    let text: String?
    let start: Double?
    let isFinal: Bool?
    let speechFinal: Bool?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case type
        case text
        case start
        case isFinal = "is_final"
        case speechFinal = "speech_final"
        case message
    }
}

/// Where a `transcript.partial` sits in the audio. Decoded apart from the event, so a duration or
/// word time xAI changes or drops can cost only the timing, never the text.
nonisolated struct GrokSTTEventTiming: Decodable {
    private struct Word: Decodable {
        let start: Double?
        let end: Double?
    }

    private enum CodingKeys: String, CodingKey {
        case start
        case duration
        case words
    }

    private static let slack = 0.05

    private let start: Double
    private let duration: Double?
    private let firstWordStart: Double?
    private let lastWordEnd: Double?

    init(from decoder: any Decoder) throws {
        func usable(_ value: Double?) -> Double? {
            value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        /// Absent is fine, but a value that makes no sense means none of the timing can be trusted.
        func trusted(_ key: CodingKeys) throws -> Double? {
            guard let value = try values.decodeIfPresent(Double.self, forKey: key) else { return nil }
            guard let good = usable(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Not a time")
            }
            return good
        }
        self.start = try trusted(.start) ?? 0
        self.duration = try trusted(.duration)
        let words = try values.decodeIfPresent([Word].self, forKey: .words) ?? []
        self.firstWordStart = words.compactMap { usable($0.start) }.min()
        self.lastWordEnd = words.compactMap { usable($0.end) }.max()
    }

    /// The end of the last word, in seconds from the start of the stream. xAI doesn't say whether
    /// word times count from there or from the start of the utterance, so they are shifted only when
    /// they can't be the former and fit the latter. The result never leaves the event's own span.
    private var lastWordInStream: Double? {
        guard let last = self.lastWordEnd else { return nil }
        guard let duration = self.duration else { return last }
        let first = self.firstWordStart ?? last
        let countsFromUtterance = first < self.start - Self.slack && last <= duration + Self.slack
        return min(countsFromUtterance ? self.start + last : last, self.start + duration)
    }

    /// The point in the audio up to which this event's text is known to be complete, or `nil`.
    ///
    /// Interim text can lag the audio its event spans, so an interim only vouches for the words it
    /// contains. An utterance-final is complete, and comes only after a stretch of silence, which
    /// `duration` may or may not include.
    func heardThrough(isUtteranceFinal: Bool) -> Double? {
        guard isUtteranceFinal else { return self.lastWordInStream }
        let silence = self.lastWordInStream.map { $0 + GrokSTTWebSocketSession.endpointingSilence }
        return [self.duration.map { self.start + $0 }, silence].compactMap(\.self).max()
    }
}
