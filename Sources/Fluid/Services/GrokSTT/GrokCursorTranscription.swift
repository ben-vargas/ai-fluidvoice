import Foundation

/// The service that issued a credential, and so the only one it may be sent to.
nonisolated enum GrokSTTService: Equatable {
    case xai
    /// The `grok` CLI signs in through Cursor since its 2.0 releases. xAI rejects that token, so the
    /// CLI's own dictation sends the recording to Cursor's `TranscribeAudio` instead, and so does this app.
    case cursor(origin: URL)

    var isCursor: Bool {
        self != .xai
    }
}

/// Cursor's `aiserver.v1.AiService/TranscribeAudio`: one WAV clip in, its text out. There is no
/// streaming, no word timing and no keyterm field.
nonisolated enum GrokCursorTranscription {
    static let sessionScope = "cursor::session"
    // swiftlint:disable:next force_unwrapping
    static let defaultOrigin = URL(string: "https://api2.cursor.sh")!
    static let path = "aiserver.v1.AiService/TranscribeAudio"
    /// The CLI's own limit for one clip. Longer recordings go in several.
    static let maxClipSeconds = 5 * 60

    /// `nil` when the entry is not one this app can use, so its token is never sent anywhere.
    static func service(scopeKey: String, issuer: String?, apiOrigin: String?) -> GrokSTTService? {
        let issuedByCursor = self.isHost(issuer.flatMap(URL.init(string:)), within: "cursor.com")
        // An xAI scope is its issuer, "::" and a client ID.
        let scopeIssuer = scopeKey.components(separatedBy: "::").first
        let mentionsCursor = [scopeIssuer, issuer, apiOrigin].contains { value in
            let url = value.flatMap(URL.init(string:))
            return self.isHost(url, within: "cursor.com") || self.isHost(url, within: "cursor.sh")
        }
        guard scopeKey.hasPrefix("cursor::") || mentionsCursor else { return .xai }
        // Anything that only partly looks like a Cursor session could belong to either service.
        guard scopeKey == self.sessionScope, issuedByCursor || (issuer ?? "").isEmpty else { return nil }
        guard let apiOrigin, !apiOrigin.isEmpty else { return .cursor(origin: self.defaultOrigin) }
        guard let url = URL(string: apiOrigin), url.scheme == "https", self.isHost(url, within: "cursor.sh") else { return nil }
        return .cursor(origin: url)
    }

    private static func isHost(_ url: URL?, within domain: String) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }

    static func request(wav: Data, languageCode: String?, bearer: String, origin: URL, timeout: TimeInterval) -> URLRequest {
        var body = Data()
        self.appendField(1, wav, to: &body)
        self.appendField(2, Data("audio/wav".utf8), to: &body)
        if let languageCode, !languageCode.isEmpty {
            self.appendField(3, Data(languageCode.utf8), to: &body)
        }
        var request = URLRequest(url: origin.appending(path: self.path))
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/proto", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.httpBody = body
        request.timeoutInterval = timeout
        return request
    }

    /// The reply's `text`, empty when nothing was said. `nil` when the reply isn't the expected message.
    static func text(fromResponse data: Data) -> String? {
        var bytes = data[...]
        var text = ""
        while !bytes.isEmpty {
            guard let tag = self.readVarint(&bytes), tag >> 3 != 0 else { return nil }
            switch tag & 7 {
            case 0:
                guard self.readVarint(&bytes) != nil else { return nil }
            case 2:
                guard let length = self.readVarint(&bytes), length <= UInt64(bytes.count) else { return nil }
                let value = bytes.prefix(Int(length))
                bytes = bytes.dropFirst(Int(length))
                if tag >> 3 == 1 {
                    guard let decoded = String(data: value, encoding: .utf8) else { return nil }
                    text = decoded
                }
            case 1, 5:
                let width = tag & 7 == 1 ? 8 : 4
                guard bytes.count >= width else { return nil }
                bytes = bytes.dropFirst(width)
            default:
                return nil
            }
        }
        return text
    }

    // MARK: - Clips

    /// The recording as clips of at most `maxClipSeconds`, cut where it is quietest.
    static func clips(ofPCM pcm: Data, maxSeconds: Int = Self.maxClipSeconds) -> [Data] {
        let limit = maxSeconds * GrokSTTAudioConverter.sampleRate * 2
        var clips: [Data] = []
        var rest = Data(pcm)
        while rest.count > limit {
            let cut = self.quietCut(in: rest, from: limit - limit / 10, to: limit)
            clips.append(Data(rest.prefix(cut)))
            rest = Data(rest.dropFirst(cut))
        }
        clips.append(rest)
        return clips
    }

    /// The middle of the quietest 100 ms between two byte offsets, on a sample boundary.
    static func quietCut(in pcm: Data, from lower: Int, to upper: Int) -> Int {
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            let window = GrokSTTAudioConverter.samplesPerFrame
            let limit = min(upper / 2, samples.count)
            var best = (level: Int.max, cut: limit)
            for start in stride(from: max(0, lower / 2), through: limit - window, by: window / 4) {
                let level = samples[start..<(start + window)].reduce(0) { $0 + Int($1.magnitude) }
                if level < best.level { best = (level, start + window / 2) }
            }
            return best.cut * 2
        }
    }

    /// Too quiet to hold speech, by the CLI's own threshold.
    static func isSilent(_ pcm: Data) -> Bool {
        pcm.withUnsafeBytes { $0.bindMemory(to: Int16.self).allSatisfy { $0.magnitude <= 64 } }
    }

    // MARK: - Protobuf

    private static func appendField(_ number: UInt64, _ value: Data, to data: inout Data) {
        self.appendVarint(number << 3 | 2, to: &data)
        self.appendVarint(UInt64(value.count), to: &data)
        data.append(value)
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    private static func readVarint(_ bytes: inout Data.SubSequence) -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), to: 64, by: 7) {
            guard let byte = bytes.popFirst() else { return nil }
            value |= UInt64(byte & 0x7f) << shift
            if byte < 0x80 { return value }
        }
        return nil
    }
}

/// The sign-in now belongs to xAI, so the socket is the right session.
nonisolated struct GrokSTTSignInChanged: Error {}

/// Live preview for a Cursor sign-in. Cursor can't stream, so the recording so far is transcribed again
/// every second or so, as the CLI does. After 20 seconds the settled part is kept and only newer audio is sent.
///
/// `finish` returns nothing on purpose: `GrokSTTDictationController` then uploads the whole recording
/// once, so the final text never depends on where the preview happened to be.
final nonisolated class GrokCursorPreviewSession: StreamingTranscriptionSession, @unchecked Sendable {
    typealias Transcriber = @Sendable (_ pcm: Data, _ credential: GrokSTTCredential) async throws -> String

    static let bytesPerSecond = GrokSTTAudioConverter.sampleRate * 2
    static let firstClipSeconds: Double = 0.6
    static let shortestInterval: Double = 0.8
    /// Spoken Send waits only four seconds for the preview to catch up with the last voice it heard.
    static let longestInterval: Double = 1.5
    static let settleSeconds = 20

    private let resolver: any GrokSTTCredentialResolving
    private let transcribe: Transcriber
    private let sleep: @Sendable (Double) async throws -> Void
    private let lock = NSLock()
    private var pcm = Data()
    private var settledText = ""
    private var settledBytes = 0
    /// Where the last settled clip with words ended.
    private var settledWordsBytes = 0
    /// Where a clip that should have had words came back empty, to ask once more before settling it.
    private var doubtfulBytes: Int?
    private var preview = GrokSTTLivePreview(text: "", heardThrough: 0)
    private var failure: GrokSTTError?
    private var partialHandler: (@MainActor (String) -> Void)?
    private var loop: Task<Void, Never>?
    private var isClosed = false

    init(
        resolver: any GrokSTTCredentialResolving,
        transcribe: @escaping Transcriber,
        sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    ) {
        self.resolver = resolver
        self.transcribe = transcribe
        self.sleep = sleep
    }

    deinit {
        self.loop?.cancel()
    }

    var transcript: String {
        self.livePreview.text
    }

    var livePreview: GrokSTTLivePreview {
        self.lock.withLock { self.preview }
    }

    var transportError: GrokSTTError? {
        self.lock.withLock { self.failure }
    }

    var onPartial: (@MainActor (String) -> Void)? {
        get { self.lock.withLock { self.partialHandler } }
        set { self.lock.withLock { self.partialHandler = newValue } }
    }

    let queuedAudioFrameCount = 0

    @concurrent func start() async throws {
        let credential = try await self.resolver.resolveCredential()
        guard credential.service.isCursor else { throw GrokSTTSignInChanged() }
        let sleep = self.sleep
        self.lock.withLock {
            guard !self.isClosed, self.loop == nil else { return }
            self.loop = Task { [weak self] in
                var wait = Self.firstClipSeconds
                while !Task.isCancelled {
                    do { try await sleep(wait) } catch { return }
                    guard let next = await self?.update(credential: credential) else { return }
                    wait = next
                }
            }
        }
    }

    func append(pcm16: Data) {
        self.lock.withLock { self.pcm.append(pcm16) }
    }

    /// The controller uploads the recording itself after `finish`.
    func handoffUnsentPCM(_: [Float]) {}

    @concurrent func finish() async throws -> String {
        self.cancel()
        return ""
    }

    func cancel() {
        self.lock.withLock {
            self.isClosed = true
            self.loop?.cancel()
            self.loop = nil
            self.pcm = Data()
        }
    }

    /// Transcribes the audio that arrived since the last update. Returns the wait before the next one,
    /// or `nil` when the preview is over.
    func update(credential: GrokSTTCredential) async -> Double? {
        let (audio, settledText, settledBytes, settledWordsBytes, previous) = self.lock.withLock {
            (Data(self.pcm.dropFirst(self.settledBytes)), self.settledText, self.settledBytes, self.settledWordsBytes, self.preview)
        }
        let total = settledBytes + audio.count
        let seconds = Double(audio.count) / Double(Self.bytesPerSecond)
        guard seconds >= Self.firstClipSeconds, Double(total) / Double(Self.bytesPerSecond) > previous.heardThrough,
              !GrokCursorTranscription.isSilent(audio)
        else { return Self.shortestInterval }
        do {
            var settled = settledText
            var settledEnd = settledBytes
            var wordsEnd = settledWordsBytes
            var rest = audio
            let limit = Self.settleSeconds * Self.bytesPerSecond
            while rest.count > limit {
                let cut = GrokCursorTranscription.quietCut(in: rest, from: limit * 3 / 4, to: limit)
                let clip = Data(rest.prefix(cut))
                let words = try await self.text(of: clip, credential: credential)
                if words.isEmpty, previous.text != settledText, !GrokCursorTranscription.isSilent(clip), self.isFirstDoubt(at: settledEnd) {
                    // Clips settled on the way here stay settled, so every retry gets further.
                    self.lock.withLock { self.settle(settled, bytes: settledEnd, wordsBytes: wordsEnd) }
                    return Self.shortestInterval
                }
                settled = Self.joined(settled, words)
                settledEnd += cut
                if !words.isEmpty { wordsEnd = settledEnd }
                rest = Data(rest.dropFirst(cut))
                try Task.checkCancellation()
            }
            let tail = try await self.text(of: rest, credential: credential)
            if tail.isEmpty, !(previous.text.isEmpty && settled.isEmpty), !GrokCursorTranscription.isSilent(rest) {
                // Sound without words: don't claim the preview covers it. What was just settled may still be new.
                if settledEnd > settledBytes {
                    let covered = Int((previous.heardThrough * Double(Self.bytesPerSecond)).rounded())
                    let isNew = !settled.isEmpty && (previous.text.isEmpty || wordsEnd > covered)
                    self.publish(
                        text: isNew ? settled : previous.text,
                        heard: isNew ? wordsEnd : covered,
                        settled: settled,
                        settledBytes: settledEnd,
                        wordsBytes: wordsEnd
                    )
                }
                return Self.shortestInterval
            }
            self.publish(text: Self.joined(settled, tail), heard: total, settled: settled, settledBytes: settledEnd, wordsBytes: wordsEnd)
            return min(Self.longestInterval, max(Self.shortestInterval, seconds / 8))
        } catch {
            if Task.isCancelled || self.lock.withLock({ self.isClosed }) { return nil }
            let failure = GrokSTTTransportErrorMapper.map(error)
            GrokSTTLog.info("cursor_preview failed error=\(String(describing: failure))")
            switch failure {
            case .offline, .timeout, .server, .invalidAudio:
                return Self.shortestInterval * 2
            default:
                // More audio won't fix a rejected sign-in or a rate limit. The final upload reports it.
                self.lock.withLock { self.failure = failure }
                return nil
            }
        }
    }

    private func isFirstDoubt(at offset: Int) -> Bool {
        self.lock.withLock {
            guard self.doubtfulBytes != offset else { return false }
            self.doubtfulBytes = offset
            return true
        }
    }

    private func text(of pcm: Data, credential: GrokSTTCredential) async throws -> String {
        guard !GrokCursorTranscription.isSilent(pcm) else { return "" }
        do {
            return try await self.transcribe(pcm, credential)
        } catch GrokSTTError.emptyTranscript {
            return ""
        }
    }

    /// Call with the lock held.
    private func settle(_ text: String, bytes: Int, wordsBytes: Int) {
        self.settledText = text
        self.settledBytes = bytes
        self.settledWordsBytes = wordsBytes
    }

    private func publish(text: String, heard: Int, settled: String, settledBytes: Int, wordsBytes: Int) {
        let handler: (@MainActor (String) -> Void)? = self.lock.withLock {
            guard !self.isClosed else { return nil }
            self.settle(settled, bytes: settledBytes, wordsBytes: wordsBytes)
            self.preview = GrokSTTLivePreview(text: text, heardThrough: Double(heard) / Double(Self.bytesPerSecond))
            return text.isEmpty ? nil : self.partialHandler
        }
        if let handler { Task { @MainActor in handler(text) } }
    }

    private static func joined(_ first: String, _ second: String) -> String {
        [first, second].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Whether the saved sign-in is a Cursor session, for meetings. Those need word timings and streaming
/// captions, which Cursor doesn't offer, so with a Cursor session they stay with the local engine.
nonisolated enum GrokSTTSavedSignIn {
    private struct State {
        var checkedAt = -Double.infinity
        var isCursor = false
    }

    private static let state = NSLock()
    private nonisolated(unsafe) static var cached = State()
    private nonisolated(unsafe) static var fixed: Bool? = NSClassFromString("XCTestCase") == nil ? nil : false

    /// Unit tests run in the Debug app on a real Mac, whose own sign-in must not decide their outcome.
    static func fixForTesting(usesCursor: Bool) {
        self.state.withLock { self.fixed = usesCursor }
    }

    /// Views ask while drawing, so the file is read at most once a second. The mode is always read, because
    /// changing it redraws them at once.
    static var usesCursor: Bool {
        self.state.withLock {
            if let fixed = self.fixed { return fixed }
            let mode = UserDefaults.standard.string(forKey: SettingsStore.grokSTTAuthModeDefaultsKey)
            guard SettingsStore.grokSTTAuthMode(fromStoredValue: mode) == .grokCLISession else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            if now - self.cached.checkedAt >= 1 {
                self.cached = State(checkedAt: now, isCursor: GrokSTTCredentialResolver.shared.usesCursorSession)
            }
            return self.cached.isCursor
        }
    }
}
