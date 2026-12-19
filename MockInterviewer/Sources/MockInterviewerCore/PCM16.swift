import Foundation

/// Stateless mono PCM16 little-endian helpers for the 24 kHz provider format.
public enum PCM16 {
    public static let sampleRate: Double = 24_000

    public static func encode(_ samples: [Float]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for (index, sample) in samples.enumerated() {
                let clamped = max(-1, min(1, sample))
                let scaled = clamped < 0 ? clamped * 32_768 : clamped * 32_767
                out[index] = Int16(scaled.rounded()).littleEndian
            }
        }
        return data
    }

    public static func decode(_ data: Data) -> [Float] {
        let count = data.count / 2
        var samples = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for index in 0..<count {
                let lo = UInt16(raw[index * 2])
                let hi = UInt16(raw[index * 2 + 1])
                let value = Int16(bitPattern: lo | (hi << 8))
                samples[index] = value < 0 ? Float(value) / 32_768 : Float(value) / 32_767
            }
        }
        return samples
    }

    public static func milliseconds(forByteCount bytes: Int, sampleRate: Double = sampleRate) -> Int {
        Int((Double(bytes / 2) / sampleRate * 1_000).rounded())
    }

    /// Root-mean-square level in 0...1 for a mic meter.
    public static func rmsLevel(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return min(1, (sum / Float(samples.count)).squareRoot())
    }
}
