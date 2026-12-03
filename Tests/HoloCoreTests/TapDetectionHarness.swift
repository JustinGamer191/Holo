import Foundation
@testable import HoloCore

/// Ground-truth bookkeeping for streaming tap-detection tests. A synthetic
/// stream records exactly where each tap (and each distractor) begins, the
/// detector is fed the stream in buffer-sized pieces, and the emitted events
/// are matched back to the ground truth by stream sample index.
struct LabeledStream {
    let sampleRate: Double
    var channels: [[Float]]
    private(set) var tapOnsets: [Int] = []
    private(set) var distractorOnsets: [Int] = []

    init(sampleRate: Double, duration: Double, channelCount: Int = 1) {
        self.sampleRate = sampleRate
        let count = Int(sampleRate * duration)
        channels = Array(repeating: Array(repeating: 0, count: count), count: max(channelCount, 1))
    }

    var sampleCount: Int { channels.first?.count ?? 0 }

    func sampleIndex(at seconds: Double) -> Int { Int(seconds * sampleRate) }

    mutating func addWhiteNoise(rms: Double, generator: inout SeededNoise) {
        // Uniform noise in [-a, a] has RMS a / sqrt(3).
        let amplitude = rms * 3.0.squareRoot()
        for channel in channels.indices {
            for index in channels[channel].indices {
                channels[channel][index] += Float((generator.unit() * 2 - 1) * amplitude)
            }
        }
    }

    mutating func addHum(amplitude: Double, frequency: Double = 60) {
        for channel in channels.indices {
            for index in channels[channel].indices {
                let time = Double(index) / sampleRate
                channels[channel][index] += Float(amplitude * sin(2 * Double.pi * frequency * time))
            }
        }
    }

    /// Adds a fingertip-style desk tap: a short broadband impact followed by a
    /// longer surface resonance. `peak` is the approximate impact amplitude.
    mutating func addTap(
        atSample onset: Int,
        peak: Double,
        shape: TapShape = .standard,
        channelGains: [Double]? = nil
    ) {
        precondition(onset >= 0 && onset < sampleCount)
        tapOnsets.append(onset)
        let length = min(Int(sampleRate * 0.120), sampleCount - onset)
        for channel in channels.indices {
            let gain = channelGains?[min(channel, (channelGains?.count ?? 1) - 1)] ?? 1
            guard gain != 0 else { continue }
            for offset in 0..<length {
                let time = Double(offset) / sampleRate
                let impact = exp(-time * shape.impactDecay) * cos(2 * Double.pi * shape.impactFrequency * time)
                let resonance = shape.resonanceLevel
                    * exp(-time * shape.resonanceDecay)
                    * sin(2 * Double.pi * shape.resonanceFrequency * time)
                channels[channel][onset + offset] += Float(gain * peak * (impact + resonance))
            }
        }
    }

    /// A plosive followed by sustained voiced energy, the main real-world
    /// false-trigger source for an always-listening microphone.
    mutating func addSpeech(atSample onset: Int, level: Double = 0.24, duration: Double = 0.30) {
        distractorOnsets.append(onset)
        let length = min(Int(sampleRate * duration), sampleCount - onset)
        for channel in channels.indices {
            for offset in 0..<length {
                let time = Double(offset) / sampleRate
                let plosive = level * exp(-time * 850) * sin(2 * Double.pi * 2_700 * time)
                let envelope = min(time / 0.010, 1)
                let voiced = level * 0.31 * envelope * (
                    sin(2 * Double.pi * 145 * time)
                        + 0.55 * sin(2 * Double.pi * 290 * time)
                        + 0.30 * sin(2 * Double.pi * 435 * time)
                )
                channels[channel][onset + offset] += Float(plosive + voiced)
            }
        }
    }

    /// A tone that starts abruptly and then holds, e.g. a notification sound
    /// or a kettle whistle.
    mutating func addSustainedTone(atSample onset: Int, amplitude: Double, frequency: Double, duration: Double) {
        distractorOnsets.append(onset)
        let length = min(Int(sampleRate * duration), sampleCount - onset)
        for channel in channels.indices {
            for offset in 0..<length {
                let time = Double(offset) / sampleRate
                channels[channel][onset + offset] += Float(amplitude * sin(2 * Double.pi * frequency * time))
            }
        }
    }

    /// The looping active-sensing probe as the microphone would hear it.
    mutating func addProbeLoop(level: Float = 0.55) {
        let chirp = ActiveProbe.chirp(sampleRate: sampleRate).map { $0 * level }
        let period = Int(sampleRate * 0.120)
        var start = 0
        while start < sampleCount {
            for (offset, value) in chirp.enumerated() where start + offset < sampleCount {
                for channel in channels.indices {
                    channels[channel][start + offset] += value
                }
            }
            start += period
        }
    }

    mutating func scale(from start: Int, gain: Float) {
        for channel in channels.indices {
            for index in start..<sampleCount {
                channels[channel][index] *= gain
            }
        }
    }
}

struct TapShape {
    var impactFrequency: Double = 1_900
    var impactDecay: Double = 2_100
    var resonanceFrequency: Double = 620
    var resonanceDecay: Double = 30
    var resonanceLevel: Double = 0.30

    static let standard = TapShape()

    static func random(generator: inout SeededNoise) -> TapShape {
        TapShape(
            impactFrequency: 1_300 + generator.unit() * 1_400,
            impactDecay: 1_600 + generator.unit() * 1_200,
            resonanceFrequency: 250 + generator.unit() * 2_000,
            resonanceDecay: 25 + generator.unit() * 40,
            resonanceLevel: 0.15 + generator.unit() * 0.25
        )
    }
}

struct SeededNoise {
    var state: UInt64

    mutating func unit() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        value ^= value >> 31
        return Double(value >> 11) / Double(UInt64(1) << 53)
    }
}

enum BufferPlan {
    case fixed(Int)
    /// Core Audio does not guarantee the requested buffer size; this plan
    /// varies each callback between the bounds.
    case jittered(ClosedRange<Int>, seed: UInt64)
}

extension StreamingTapDetector {
    /// Feeds an entire stream through the detector and returns every emitted
    /// event together with the buffer boundaries that were used.
    func run(_ stream: LabeledStream, buffers plan: BufferPlan = .fixed(512)) -> [DetectedTap] {
        var events: [DetectedTap] = []
        var generator: SeededNoise?
        if case let .jittered(_, seed) = plan { generator = SeededNoise(state: seed) }
        var offset = 0
        while offset < stream.sampleCount {
            let size: Int
            switch plan {
            case let .fixed(value):
                size = value
            case let .jittered(range, _):
                let span = Double(range.upperBound - range.lowerBound + 1)
                size = range.lowerBound + min(Int(generator!.unit() * span), range.count - 1)
            }
            let end = min(offset + size, stream.sampleCount)
            events += process(channels: stream.channels.map { Array($0[offset..<end]) })
            offset = end
        }
        return events
    }
}

/// Precision/recall-style scoring of detector output against ground truth.
struct DetectionScore: CustomStringConvertible {
    var truthCount: Int
    var matchedOnsets: [Int] = []
    var missedOnsets: [Int] = []
    var falsePositiveIndices: [Int64] = []
    var duplicateIndices: [Int64] = []
    /// Signed detector-minus-truth onset error, in samples, per matched tap.
    var onsetErrors: [Int] = []
    var sampleRate: Double

    var truePositives: Int { matchedOnsets.count }
    var eventCount: Int { truePositives + falsePositiveIndices.count + duplicateIndices.count }

    var recall: Double {
        truthCount == 0 ? 1 : Double(truePositives) / Double(truthCount)
    }

    var precision: Double {
        eventCount == 0 ? 1 : Double(truePositives) / Double(eventCount)
    }

    var maxAbsoluteOnsetErrorMilliseconds: Double {
        Double(onsetErrors.map(abs).max() ?? 0) / sampleRate * 1_000
    }

    var description: String {
        let missed = missedOnsets.map { String(format: "%.3fs", Double($0) / sampleRate) }
        let spurious = falsePositiveIndices.map { String(format: "%.3fs", Double($0) / sampleRate) }
        return "TP \(truePositives)/\(truthCount), recall \(String(format: "%.3f", recall)), "
            + "precision \(String(format: "%.3f", precision)), "
            + "missed \(missed), false \(spurious), duplicates \(duplicateIndices.count), "
            + "max onset error \(String(format: "%.2f", maxAbsoluteOnsetErrorMilliseconds)) ms"
    }

    static func score(
        events: [DetectedTap],
        truth: [Int],
        sampleRate: Double,
        tolerance: Double = 0.002
    ) -> DetectionScore {
        let toleranceSamples = Int(sampleRate * tolerance)
        var result = DetectionScore(truthCount: truth.count, sampleRate: sampleRate)
        var matched = Set<Int>()
        for event in events {
            let index = Int(event.streamSampleIndex)
            let candidates = truth.indices
                .filter { abs(truth[$0] - index) <= toleranceSamples }
                .sorted { abs(truth[$0] - index) < abs(truth[$1] - index) }
            if let unmatched = candidates.first(where: { !matched.contains($0) }) {
                matched.insert(unmatched)
                result.matchedOnsets.append(truth[unmatched])
                result.onsetErrors.append(index - truth[unmatched])
            } else if !candidates.isEmpty {
                result.duplicateIndices.append(event.streamSampleIndex)
            } else {
                result.falsePositiveIndices.append(event.streamSampleIndex)
            }
        }
        result.missedOnsets = truth.indices.filter { !matched.contains($0) }.map { truth[$0] }
        return result
    }
}
