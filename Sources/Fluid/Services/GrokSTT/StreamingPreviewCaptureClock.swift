import Foundation

/// Tells when a given sample of the current recording was captured.
///
/// Spoken Send waits until the live text includes the last voice it heard, so it needs the capture
/// time of the newest audio in the text. Engines that decode on request cover everything they were
/// handed. A streaming engine's text trails its audio and only reports how many samples it covers.
nonisolated struct StreamingPreviewCaptureClock {
    private struct Mark {
        let samples: Int
        let uptime: TimeInterval
    }

    private static let sampleRate = 16_000.0
    private var marks: [Mark] = []

    mutating func reset() {
        self.marks.removeAll()
    }

    /// Records that the recording held this many samples at this time.
    mutating func note(samples: Int, at uptime: TimeInterval) {
        if let last = self.marks.last {
            // No new audio since: the sample was captured by the earlier time.
            if samples == last.samples { return }
            if samples < last.samples { self.marks.removeAll() }
        }
        self.marks.append(Mark(samples: samples, uptime: uptime))
    }

    /// Counts forward from the last mark at or before the sample, so audio that stopped arriving for
    /// a while (a muted microphone) can only make the answer too early, never too late.
    mutating func captureTime(ofSample sample: Int) -> TimeInterval {
        guard let first = self.marks.first else { return 0 }
        guard let index = self.marks.lastIndex(where: { $0.samples <= sample }) else {
            return first.uptime - Double(first.samples - sample) / Self.sampleRate
        }
        // Coverage only grows, so earlier marks are no longer needed.
        self.marks.removeFirst(index)
        let mark = self.marks[0]
        let estimate = mark.uptime + Double(sample - mark.samples) / Self.sampleRate
        return min(estimate, self.marks.count > 1 ? self.marks[1].uptime : mark.uptime)
    }
}
