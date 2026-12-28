import Foundation

nonisolated enum GrokSTTAudioConverter {
    static let sampleRate = 16_000
    static let frameDuration: TimeInterval = 0.100
    static let samplesPerFrame = 1600
    static let bytesPerFrame = 3200
    private static let wavHeaderBytes = 44

    static func pcm16LE(fromFloat32 samples: ArraySlice<Float>) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for (i, sample) in samples.enumerated() {
                let clamped = max(-1.0, min(1.0, sample))
                out[i] = Int16((clamped * Float(Int16.max)).rounded()).littleEndian
            }
        }
        return data
    }

    static func pcm16LE(fromFloat32 samples: [Float]) -> Data {
        self.pcm16LE(fromFloat32: samples[...])
    }

    /// 44-byte WAV header + PCM16 LE. Same scaling as `pcm16LE` / dictation history.
    static func wav(fromFloat32 samples: [Float]) -> Data {
        self.wav(fromPCM16: self.pcm16LE(fromFloat32: samples))
    }

    static func wav(fromPCM16 pcm: Data) -> Data {
        let dataByteCount = pcm.count
        let byteRate = self.sampleRate * 2
        var data = Data()
        data.reserveCapacity(44 + dataByteCount)
        data.append(contentsOf: Array("RIFF".utf8))
        Self.appendUInt32LE(UInt32(36 + dataByteCount), to: &data)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        Self.appendUInt32LE(16, to: &data)
        Self.appendUInt16LE(1, to: &data)
        Self.appendUInt16LE(1, to: &data)
        Self.appendUInt32LE(UInt32(self.sampleRate), to: &data)
        Self.appendUInt32LE(UInt32(byteRate), to: &data)
        Self.appendUInt16LE(2, to: &data)
        Self.appendUInt16LE(16, to: &data)
        data.append(contentsOf: Array("data".utf8))
        Self.appendUInt32LE(UInt32(dataByteCount), to: &data)
        data.append(pcm)
        return data
    }

    /// The samples of a file `wav(fromPCM16:)` made; `nil` for any other WAV.
    static func pcm16(fromWAV wav: Data) -> Data? {
        let header = self.wav(fromPCM16: Data()).prefix(self.wavHeaderBytes)
        // The RIFF and data sizes differ; everything describing the format must not.
        // Samples must also run to the end: other software adds chunks after them.
        let sampleBytes = wav.dropFirst(40).prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        guard wav.count > self.wavHeaderBytes, wav.prefix(4) == header.prefix(4),
              wav.dropFirst(8).prefix(32) == header.dropFirst(8).prefix(32),
              sampleBytes == wav.count - self.wavHeaderBytes, sampleBytes.isMultiple(of: 2)
        else { return nil }
        return Data(wav.dropFirst(self.wavHeaderBytes))
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}
