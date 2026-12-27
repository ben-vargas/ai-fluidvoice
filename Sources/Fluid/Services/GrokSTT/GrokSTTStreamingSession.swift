import Foundation

nonisolated struct StreamingSTTSessionConfiguration: Equatable {
    var sampleRate: Int
    var languageCode: String?
    var keyterms: [String]
    var interimResults: Bool

    static let grokDictation = StreamingSTTSessionConfiguration(
        sampleRate: 16_000,
        languageCode: nil,
        keyterms: [],
        interimResults: true
    )
}

nonisolated struct GrokSTTLivePreview: Equatable {
    var text: String
    /// Seconds from the start of the sent audio.
    var heardThrough: Double
}

/// One dictation = one session. Not reused across recordings.
/// Isolated to the session’s URLSession delegate queue, not MainActor.
nonisolated protocol StreamingTranscriptionSession: AnyObject, Sendable {
    /// Assembled live text (see `GrokSTTTranscriptAssembler`). Empty interims are suppressed.
    /// Thread-safe snapshot (session queue lock).
    var transcript: String { get }

    /// The live text together with how much audio it accounts for. The text trails the audio, so this
    /// is how a caller knows which speech it can't show yet. One snapshot: a revision changes both.
    var livePreview: GrokSTTLivePreview { get }

    /// Sticky transport error for the pump (`Task<Void, Never>` cannot throw).
    var transportError: GrokSTTError? { get }

    /// Fires on every non-empty assembled snapshot. Session hops to MainActor.
    /// The session stores this closure, so it must not strongly retain the
    /// session; the owner also clears it at teardown.
    var onPartial: (@MainActor (String) -> Void)? { get set }

    /// Connect + wait for `transcript.created`. Safe to call off-main.
    /// Does not send audio. Reconnects once on HTTP-upgrade 401 (CLI alternate Bearer).
    @concurrent func start() async throws

    /// Enqueue a binary PCM16 LE frame (non-blocking). Legal **only in `streaming`**
    /// (`transcript.created` received, `finish`/`cancel` not yet called).
    /// Must not be awaited on MainActor. No-op (debug assert) if called in `waitCreated`.
    func append(pcm16: Data)

    /// Store unsent Float32 (the **entire** utterance). Replaces any previous handoff.
    /// `finish()` will convert and send from sample 0 after `created`. Legal in
    /// `waitCreated`, and in `streaming` only when zero frames have been appended
    /// (created raced stop; pump sent nothing). Illegal once the pump has appended.
    func handoffUnsentPCM(_ samples: [Float])

    /// Send `{"type":"audio.done"}` and wait for `transcript.done`. Returns the final text.
    /// Throws on timeout or a drop before `transcript.done`, even when interim text exists.
    /// If `handoffUnsentPCM` was called, send that
    /// copy from sample 0 after `created`, then `audio.done`.
    @concurrent func finish() async throws -> String

    /// Drop the socket. Do not send `audio.done`. Idempotent. Does not wait for close.
    func cancel()

    /// Frames queued for send. The dictation controller pauses when this exceeds 20; it must not drop-oldest.
    var queuedAudioFrameCount: Int { get }
}
