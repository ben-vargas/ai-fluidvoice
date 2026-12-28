import AVFoundation
import Foundation
import UniformTypeIdentifiers

nonisolated protocol GrokSTTHTTPPerforming: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

final nonisolated class GrokSTTURLSessionHTTPClient: GrokSTTHTTPPerforming, @unchecked Sendable {
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.waitsForConnectivity = false
            self.session = URLSession(configuration: configuration)
        }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await self.session.data(for: request, delegate: GrokSTTRedirectRefusal.shared)
    }
}

/// The bearer and the recording go only to the service they were addressed to, so redirects are not followed.
private final nonisolated class GrokSTTRedirectRefusal: NSObject, URLSessionTaskDelegate {
    static let shared = GrokSTTRedirectRefusal()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// REST `POST https://api.x.ai/v1/stt` for empty-socket retry and meeting/file audio. With a Cursor
/// sign-in the same calls go to Cursor's `TranscribeAudio` instead.
final nonisolated class GrokSTTRESTClient: @unchecked Sendable {
    // swiftlint:disable:next force_unwrapping
    static let endpoint = URL(string: "https://api.x.ai/v1/stt")!
    static let dictationTimeout: TimeInterval = 60
    static let meetingTimeoutCap: TimeInterval = 600
    static let maxFileBytes = 500 * 1024 * 1024

    /// Dictation timeout: one minute, and more for a dictation over ten minutes, which xAI needs longer to answer.
    static func dictationTimeout(durationSeconds: TimeInterval) -> TimeInterval {
        min(self.meetingTimeoutCap, max(self.dictationTimeout, durationSeconds / 10))
    }

    /// Meetings timeout: `min(600, 30 + 2 * durationSeconds)`. Unknown/non-positive duration uses the cap.
    static func meetingTimeout(durationSeconds: TimeInterval) -> TimeInterval {
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            return self.meetingTimeoutCap
        }
        return min(self.meetingTimeoutCap, 30 + (2 * durationSeconds))
    }

    /// Containers xAI detects on its own. Anything else, such as the CAF chunks meetings
    /// record, is decoded and sent as WAV by the provider instead.
    static let nativeUploadExtensions: Set<String> = ["wav", "wave", "mp3", "ogg", "oga", "opus", "flac", "aac", "m4a"]

    static func acceptsNativeUpload(_ fileURL: URL) -> Bool {
        self.nativeUploadExtensions.contains(fileURL.pathExtension.lowercased())
    }

    static func isVideoContainer(_ fileURL: URL) -> Bool {
        let ext = fileURL.pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else {
            return false
        }
        return type.conforms(to: .movie)
    }

    static func sanitizedFilename(_ raw: String) -> String {
        let last = (raw as NSString).lastPathComponent
        let cleaned = last
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "audio.bin" : cleaned
    }

    static func mimeType(forFilename filename: String) -> String {
        switch (filename as NSString).pathExtension.lowercased() {
        case "wav", "wave":
            return "audio/wav"
        case "mp3":
            return "audio/mpeg"
        case "m4a":
            return "audio/mp4"
        case "aac":
            return "audio/aac"
        case "flac":
            return "audio/flac"
        case "ogg", "oga", "opus":
            return "audio/ogg"
        case "webm":
            return "audio/webm"
        default:
            return "application/octet-stream"
        }
    }

    private let http: any GrokSTTHTTPPerforming
    private let resolver: any GrokSTTCredentialResolving

    init(
        resolver: any GrokSTTCredentialResolving,
        http: any GrokSTTHTTPPerforming = GrokSTTURLSessionHTTPClient()
    ) {
        self.resolver = resolver
        self.http = http
    }

    func transcribePCM(
        _ samples: [Float],
        languageCode: String?,
        keyterms: [String] = [],
        credential: GrokSTTCredential? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> String {
        if samples.isEmpty {
            throw GrokSTTError.invalidAudio
        }
        let wav = GrokSTTAudioConverter.wav(fromFloat32: samples)
        let seconds = Double(samples.count) / Double(GrokSTTAudioConverter.sampleRate)
        return try await self.transcribeWAV(
            wav,
            filename: "dictation.wav",
            languageCode: languageCode,
            keyterms: keyterms,
            credential: credential,
            timeout: timeout ?? Self.dictationTimeout(durationSeconds: seconds)
        )
    }

    /// The meeting path: the transcript with xAI's word timings.
    func transcribePCMWithWords(
        _ samples: [Float],
        languageCode: String?,
        keyterms: [String] = [],
        timeout: TimeInterval
    ) async throws -> GrokSTTRESTTranscript {
        if samples.isEmpty {
            throw GrokSTTError.invalidAudio
        }
        let wav = GrokSTTAudioConverter.wav(fromFloat32: samples)
        if wav.count > Self.maxFileBytes {
            throw GrokSTTError.fileTooLarge
        }
        return try await self.sendFileWithUnauthorizedRetryForWords(
            file: wav,
            languageCode: languageCode,
            keyterms: keyterms,
            timeout: timeout
        )
    }

    func transcribeWAV(
        _ wav: Data,
        filename: String,
        languageCode: String?,
        keyterms: [String],
        credential: GrokSTTCredential?,
        timeout: TimeInterval
    ) async throws -> String {
        if wav.count > Self.maxFileBytes {
            throw GrokSTTError.fileTooLarge
        }
        return try await self.sendFileWithUnauthorizedRetry(
            file: wav,
            filename: Self.sanitizedFilename(filename),
            mimeType: "audio/wav",
            languageCode: languageCode,
            keyterms: keyterms,
            credential: credential,
            timeout: timeout
        ).text
    }

    /// Native meeting/file REST. Sends the user file as-is (no `audio_format`). Never POSTs a video container.
    func transcribeFile(
        at fileURL: URL,
        languageCode: String?,
        keyterms: [String] = [],
        credential: GrokSTTCredential? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> String {
        if Self.isVideoContainer(fileURL) {
            throw GrokSTTError.videoUploadForbidden
        }
        let size = Self.fileSizeBytes(at: fileURL)
        if size > Self.maxFileBytes {
            throw GrokSTTError.fileTooLarge
        }
        if size <= 0 {
            throw GrokSTTError.invalidAudio
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        } catch {
            throw GrokSTTError.invalidAudio
        }
        let filename = Self.sanitizedFilename(fileURL.lastPathComponent)
        let mimeType = Self.mimeType(forFilename: filename)
        let resolvedTimeout = timeout ?? Self.meetingTimeout(durationSeconds: Self.durationSeconds(of: fileURL))
        return try await self.sendFileWithUnauthorizedRetry(
            file: data,
            filename: filename,
            mimeType: mimeType,
            languageCode: languageCode,
            keyterms: keyterms,
            credential: credential,
            timeout: resolvedTimeout
        ).text
    }

    private func initialCredential(_ supplied: GrokSTTCredential?) async throws -> GrokSTTCredential {
        if let supplied {
            return supplied
        }
        return try await self.resolver.resolveCredential()
    }

    private func sendFileWithUnauthorizedRetry(
        file: Data,
        filename: String,
        mimeType: String,
        languageCode: String?,
        keyterms: [String],
        credential: GrokSTTCredential?,
        timeout: TimeInterval,
        needsXAI: Bool = false
    ) async throws -> GrokSTTRESTTranscript {
        var current = try await self.initialCredential(credential)
        var didRetryUnauthorized = false
        while true {
            do {
                if case let .cursor(origin) = current.service {
                    // Checked on every try: recovering from a 401 can turn up a Cursor session.
                    guard !needsXAI, !GrokMeetingUpload.isActive else { throw GrokSTTError.needsXAISignIn }
                    return try await self.sendToCursor(
                        file: file,
                        origin: origin,
                        languageCode: languageCode,
                        credential: current,
                        timeout: timeout
                    )
                }
                return try await self.sendMultipart(
                    file: file,
                    filename: filename,
                    mimeType: mimeType,
                    languageCode: languageCode,
                    keyterms: keyterms,
                    credential: current,
                    timeout: timeout
                )
            } catch let error as GrokSTTError where error == .unauthorized {
                guard current.source == .grokCLISession, !didRetryUnauthorized else {
                    throw error
                }
                didRetryUnauthorized = true
                current = try await self.resolver.resolveCredentialAfterUnauthorized(
                    rejectedBearerFingerprint: current.bearerFingerprint
                )
            }
        }
    }

    private func sendFileWithUnauthorizedRetryForWords(
        file: Data,
        languageCode: String?,
        keyterms: [String],
        timeout: TimeInterval
    ) async throws -> GrokSTTRESTTranscript {
        try await self.sendFileWithUnauthorizedRetry(
            file: file,
            filename: "meeting.wav",
            mimeType: "audio/wav",
            languageCode: languageCode,
            keyterms: keyterms,
            credential: nil,
            timeout: timeout,
            needsXAI: true
        )
    }

    /// Only the app's own 16 kHz WAVs: `GrokSTTProvider` decodes every other file first.
    private func sendToCursor(
        file: Data,
        origin: URL,
        languageCode: String?,
        credential: GrokSTTCredential,
        timeout: TimeInterval
    ) async throws -> GrokSTTRESTTranscript {
        guard let pcm = GrokSTTAudioConverter.pcm16(fromWAV: file) else { throw GrokSTTError.unsupportedFile }
        var parts: [String] = []
        for clip in GrokCursorTranscription.clips(ofPCM: pcm) {
            let request = GrokCursorTranscription.request(
                wav: GrokSTTAudioConverter.wav(fromPCM16: clip),
                languageCode: languageCode,
                bearer: credential.bearer,
                origin: origin,
                timeout: timeout
            )
            let (data, status) = try await self.perform(request)
            guard let text = GrokCursorTranscription.text(fromResponse: data) else {
                throw GrokSTTError.server(status: status, message: "unexpected response")
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append(trimmed) }
        }
        guard !parts.isEmpty else { throw GrokSTTError.emptyTranscript }
        return GrokSTTRESTTranscript(text: parts.joined(separator: " "), words: [])
    }

    /// Sends a request and returns the body of a 200. Every other status throws.
    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        GrokSTTLog.debug(GrokSTTLog.describeRequest(request))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.http.data(for: request)
        } catch {
            throw GrokSTTTransportErrorMapper.map(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw GrokSTTError.offline
        }
        GrokSTTLog.info("rest status=\(http.statusCode)")
        if http.statusCode != 200 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw GrokSTTError.fromHTTPResponse(http.statusCode, body: data, retryAfter: retryAfter)
        }
        return (data, http.statusCode)
    }

    static func fileSizeBytes(at fileURL: URL) -> Int64 {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize {
            return Int64(size)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        return attributes?[.size] as? Int64 ?? -1
    }

    static func durationSeconds(of fileURL: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: fileURL) else { return 0 }
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }

    private func sendMultipart(
        file: Data,
        filename: String,
        mimeType: String,
        languageCode: String?,
        keyterms: [String],
        credential: GrokSTTCredential,
        timeout: TimeInterval
    ) async throws -> GrokSTTRESTTranscript {
        let boundary = "FluidGrokSTT\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()

        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        if let languageCode, !languageCode.isEmpty {
            appendField(name: "language", value: languageCode)
            appendField(name: "format", value: "true")
        }
        for term in keyterms {
            appendField(name: "keyterm", value: term)
        }

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(
            Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8)
        )
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(file)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(credential.bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("\(body.count)", forHTTPHeaderField: "Content-Length")
        request.httpBody = body
        request.timeoutInterval = timeout
        let (data, status) = try await self.perform(request)

        let decoded: GrokSTTRESTTranscriptResponse
        do {
            decoded = try JSONDecoder().decode(GrokSTTRESTTranscriptResponse.self, from: data)
        } catch {
            throw GrokSTTError.server(status: status, message: "unexpected response")
        }
        let text = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty {
            throw GrokSTTError.emptyTranscript
        }
        let words = (decoded.words ?? []).map { ASRWordTiming(text: $0.text ?? "", start: $0.start ?? .nan, end: $0.end ?? .nan) }
        return GrokSTTRESTTranscript(text: text, words: GrokSTTRESTTranscript.joiningUntimed(words))
    }
}

/// A REST transcript. `words` holds xAI's word timings, in seconds from the start of the upload;
/// it is empty when xAI sent none or sent ones that cannot be used.
nonisolated struct GrokSTTRESTTranscript {
    let text: String
    let words: [ASRWordTiming]

    /// Meetings build their transcript from timed words alone and skip any that take no time, so a
    /// word without a usable time joins its neighbour instead of vanishing. Empty if none has one.
    static func joiningUntimed(_ words: [ASRWordTiming]) -> [ASRWordTiming] {
        var joined: [ASRWordTiming] = []
        var leading: [String] = []
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if word.start.isFinite, word.end.isFinite, word.start >= 0, word.end > word.start {
                joined.append(ASRWordTiming(text: (leading + [text]).joined(separator: " "), start: word.start, end: word.end))
                leading = []
            } else if let previous = joined.popLast() {
                joined.append(ASRWordTiming(text: previous.text + " " + text, start: previous.start, end: previous.end))
            } else {
                leading.append(text)
            }
        }
        return joined
    }
}

private nonisolated struct GrokSTTRESTTranscriptResponse: Decodable {
    struct Word: Decodable {
        let text: String?
        let start: Double?
        let end: Double?
    }

    let text: String?
    // swiftlint:disable:next discouraged_optional_collection
    let words: [Word]?
}
