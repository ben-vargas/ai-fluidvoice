import Foundation

/// Builds the live transcript from `transcript.partial` events.
///
/// xAI sends each utterance in pieces: interim results and chunk finals, keyed by `start`. A newer result for
/// the same `start` replaces the older one. When the utterance ends, one result with both `is_final` and
/// `speech_final` restates the whole utterance, including every earlier chunk final, so it replaces that
/// utterance's pieces instead of being added after them.
nonisolated struct GrokSTTTranscriptAssembler {
    private var completedUtterances: [String] = []
    private var segmentOrder: [Double] = []
    private var segments: [Double: String] = [:]
    private var completedThrough: Double = 0
    private var segmentsThrough: [Double: Double] = [:]

    /// `heardThrough` is how far into the audio this event vouches for its text, if known. It is kept
    /// with the text it came with, so a shorter revision takes back what the longer text claimed.
    mutating func record(start: Double, text: String, isUtteranceFinal: Bool = false, heardThrough: Double? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isUtteranceFinal {
            self.completedThrough = max(self.completedThrough, heardThrough ?? 0)
            self.segmentsThrough = [:]
            // A repeated utterance final arrives with no new pieces in between.
            if self.segmentOrder.isEmpty, self.completedUtterances.last == trimmed { return }
            self.completedUtterances.append(trimmed)
            self.segmentOrder = []
            self.segments = [:]
            return
        }

        if self.segments[start] == nil {
            self.segmentOrder.append(start)
        }
        self.segments[start] = trimmed
        self.segmentsThrough[start] = heardThrough
    }

    mutating func replaceWithServerText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        self.completedUtterances = [trimmed]
        self.segmentOrder = []
        self.segments = [:]
    }

    /// Seconds of audio, from the start, that `transcript` accounts for.
    var heardThrough: Double {
        max(self.completedThrough, self.segmentsThrough.values.max() ?? 0)
    }

    var transcript: String {
        (self.completedUtterances + self.segmentOrder.compactMap { self.segments[$0] }).joined(separator: " ")
    }
}
