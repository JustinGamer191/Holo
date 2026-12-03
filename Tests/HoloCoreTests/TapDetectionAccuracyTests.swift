import XCTest
@testable import HoloCore

/// Measures streaming tap detection against labeled ground truth: every emitted
/// event is matched to a known tap onset, so each test reports recall (missed
/// taps), precision (spurious or duplicate events), and onset timing error
/// rather than only counting events.
final class TapDetectionAccuracyTests: XCTestCase {
    private let sampleRate = 48_000.0
    private let onsetTolerance = 0.001

    // MARK: - Recall, precision, and timing

    func testDetectsEveryVariedTapWithSubMillisecondOnsets() {
        for seed in UInt64(1)...6 {
            let stream = tapSequence(sampleRate: sampleRate, seed: seed)
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )

            XCTAssertEqual(score.recall, 1, "seed \(seed): \(score)")
            XCTAssertEqual(score.precision, 1, "seed \(seed): \(score)")
            XCTAssertLessThanOrEqual(score.maxAbsoluteOnsetErrorMilliseconds, 0.25, "seed \(seed): \(score)")
            XCTAssertTrue(score.onsetErrors.allSatisfy { $0 >= 0 }, "Onset must never be reported before the tap begins")
        }
    }

    func testDetectionAcrossSampleRatesAndCallbackSizes() {
        let plans: [BufferPlan] = [
            .fixed(256),
            .fixed(480),
            .fixed(512),
            .fixed(1_024),
            .fixed(2_048),
            .jittered(256...1_024, seed: 3),
            .jittered(400...2_000, seed: 9)
        ]
        for rate in [44_100.0, 48_000.0] {
            for plan in plans {
                for seed in UInt64(1)...3 {
                    let stream = tapSequence(sampleRate: rate, seed: seed)
                    let detector = StreamingTapDetector(sampleRate: rate, channelCount: 1)
                    let score = DetectionScore.score(
                        events: detector.run(stream, buffers: plan),
                        truth: stream.tapOnsets,
                        sampleRate: rate,
                        tolerance: onsetTolerance
                    )
                    XCTAssertEqual(score.recall, 1, "\(rate) Hz, \(plan), seed \(seed): \(score)")
                    XCTAssertEqual(score.precision, 1, "\(rate) Hz, \(plan), seed \(seed): \(score)")
                }
            }
        }
    }

    func testDetectionAtNinetySixKilohertzWithLargerCallbacks() {
        let rate = 96_000.0
        for plan in [BufferPlan.fixed(1_024), .fixed(2_048)] {
            let stream = tapSequence(sampleRate: rate, seed: 4)
            let detector = StreamingTapDetector(sampleRate: rate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream, buffers: plan),
                truth: stream.tapOnsets,
                sampleRate: rate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "\(plan): \(score)")
            XCTAssertEqual(score.precision, 1, "\(plan): \(score)")
        }
    }

    func testTapIsDetectedOnceAtEveryPositionWithinACallback() {
        let bufferSize = 512
        for position in [0, 1, 2, 100, 255, 256, 400, 509, 510, 511] {
            var generator = SeededNoise(state: 2)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 2)
            stream.addWhiteNoise(rms: 0.0007, generator: &generator)
            stream.addTap(atSample: bufferSize * 100 + position, peak: 0.2)

            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream, buffers: .fixed(bufferSize)),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.truePositives, 1, "position \(position): \(score)")
            XCTAssertEqual(score.eventCount, 1, "position \(position): \(score)")
        }
    }

    // MARK: - Emitted window

    func testEmittedWindowIsTheExactInputSliceAroundTheOnset() throws {
        for plan in [BufferPlan.fixed(512), .jittered(256...1_024, seed: 5)] {
            let stream = tapSequence(sampleRate: sampleRate, seed: 8, count: 8)
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let events = detector.run(stream, buffers: plan)
            XCTAssertEqual(events.count, stream.tapOnsets.count, "\(plan)")

            for (event, onset) in zip(events, stream.tapOnsets) {
                let samples = try XCTUnwrap(event.channels.first)
                XCTAssertEqual(samples.count, detector.analysisWindowSamples)

                let windowStart = Int(event.streamSampleIndex) - event.onsetOffset
                XCTAssertGreaterThanOrEqual(windowStart, 0)
                let expected = Array(stream.channels[0][windowStart..<(windowStart + samples.count)])
                XCTAssertEqual(samples, expected, "Window must be untouched full-band input (\(plan))")

                // The pre-roll keeps quiet context before the impact so the
                // gate and feature extractor can measure onset contrast.
                let truthOffset = onset - windowStart
                XCTAssertGreaterThanOrEqual(truthOffset, detector.preRollSamples / 2, "\(plan)")
                let peakIndex = try XCTUnwrap(samples.indices.max { abs(samples[$0]) < abs(samples[$1]) })
                XCTAssertGreaterThanOrEqual(peakIndex, truthOffset)
                XCTAssertLessThan(peakIndex - truthOffset, Int(sampleRate * 0.005))
            }
        }
    }

    func testStereoEventsCarryBothChannelsAndDetectSingleSidedTaps() throws {
        var generator = SeededNoise(state: 12)
        var stream = LabeledStream(sampleRate: sampleRate, duration: 5, channelCount: 2)
        stream.addWhiteNoise(rms: 0.0007, generator: &generator)
        stream.addTap(atSample: stream.sampleIndex(at: 1.0), peak: 0.25, channelGains: [1, 1])
        stream.addTap(atSample: stream.sampleIndex(at: 2.0), peak: 0.25, channelGains: [1, 0])
        stream.addTap(atSample: stream.sampleIndex(at: 3.0), peak: 0.25, channelGains: [0, 1])
        stream.addTap(atSample: stream.sampleIndex(at: 4.0), peak: 0.25, channelGains: [0.3, 1])

        let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 2)
        let events = detector.run(stream)
        let score = DetectionScore.score(
            events: events,
            truth: stream.tapOnsets,
            sampleRate: sampleRate,
            tolerance: onsetTolerance
        )
        XCTAssertEqual(score.recall, 1, "\(score)")
        XCTAssertEqual(score.precision, 1, "\(score)")

        for event in events {
            XCTAssertEqual(event.channels.count, 2)
            let start = Int(event.streamSampleIndex) - event.onsetOffset
            for channel in 0..<2 {
                let expected = Array(stream.channels[channel][start..<(start + detector.analysisWindowSamples)])
                XCTAssertEqual(event.channels[channel], expected, "Channel \(channel) must not be mixed or swapped")
            }
        }
    }

    // MARK: - Sensitivity

    func testSensitivityFloorAndMonotonicRecall() {
        let peaks = [0.002, 0.004, 0.006, 0.008, 0.010, 0.015, 0.02, 0.05, 0.1, 0.3, 0.6, 0.9]
        var recalls: [Double] = []
        for peak in peaks {
            var stream = LabeledStream(sampleRate: sampleRate, duration: 8)
            var generator = SeededNoise(state: 21)
            stream.addWhiteNoise(rms: 0.0004, generator: &generator)
            for index in 0..<20 {
                stream.addTap(atSample: stream.sampleIndex(at: 1.0 + Double(index) * 0.33), peak: peak)
            }
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.precision, 1, "peak \(peak): \(score)")
            recalls.append(score.recall)

            if peak <= 0.006 {
                XCTAssertEqual(score.truePositives, 0, "Sub-threshold peak \(peak) must not trigger: \(score)")
            }
            if peak >= 0.015 {
                XCTAssertEqual(score.recall, 1, "Clear tap at peak \(peak) was missed: \(score)")
            }
        }
        for index in 1..<recalls.count {
            XCTAssertGreaterThanOrEqual(recalls[index], recalls[index - 1], "Recall must not drop as taps get louder: \(zip(peaks, recalls).map { $0 })")
        }
    }

    func testRecallAcrossBackgroundNoiseLevels() {
        // Taps at least ~14 dB above the room are always detected; noise alone
        // never produces an event.
        let cases: [(noiseRMS: Double, minimumPeak: Double)] = [
            (0.0005, 0.02),
            (0.001, 0.02),
            (0.004, 0.05),
            (0.010, 0.05),
            (0.020, 0.10)
        ]
        for testCase in cases {
            var generator = SeededNoise(state: 31)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 9)
            stream.addWhiteNoise(rms: testCase.noiseRMS, generator: &generator)
            for index in 0..<20 {
                let peak = testCase.minimumPeak * (1 + generator.unit() * 3)
                stream.addTap(
                    atSample: stream.sampleIndex(at: 1.5 + Double(index) * 0.35),
                    peak: peak,
                    shape: .random(generator: &generator)
                )
            }
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "noise \(testCase.noiseRMS): \(score)")
            XCTAssertEqual(score.precision, 1, "noise \(testCase.noiseRMS): \(score)")
        }
    }

    func testClippedTapIsStillDetected() {
        // The impact saturates the converter; the resonance stays below full
        // scale. Taps start at different offsets within the 512-frame callback.
        var generator = SeededNoise(state: 41)
        var stream = LabeledStream(sampleRate: sampleRate, duration: 5)
        stream.addWhiteNoise(rms: 0.0007, generator: &generator)
        for index in 0..<8 {
            stream.addTap(atSample: stream.sampleIndex(at: 1.0 + Double(index) * 0.5) + index * 61, peak: 1.5)
        }
        stream.channels[0] = stream.channels[0].map { min(max($0, -1), 1) }

        let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
        let score = DetectionScore.score(
            events: detector.run(stream),
            truth: stream.tapOnsets,
            sampleRate: sampleRate,
            tolerance: onsetTolerance
        )
        XCTAssertEqual(score.recall, 1, "\(score)")
        XCTAssertEqual(score.precision, 1, "\(score)")
    }

    // MARK: - False positives

    func testBackgroundOnlyStreamsProduceNoEvents() {
        for seed in UInt64(1)...5 {
            var generator = SeededNoise(state: seed)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 30)
            stream.addWhiteNoise(rms: 0.0005 + 0.003 * Double(seed), generator: &generator)
            stream.addHum(amplitude: 0.003)
            if seed.isMultiple(of: 2) { stream.addProbeLoop() }

            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let events = detector.run(stream)
            XCTAssertTrue(events.isEmpty, "seed \(seed) produced \(events.count) false taps")
        }
    }

    func testTapsAmongSpeechTonesAndProbeAreDetectedWithoutFalsePositives() {
        for includeProbe in [false, true] {
            var generator = SeededNoise(state: 11)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 34)
            stream.addWhiteNoise(rms: 0.0007, generator: &generator)
            stream.addHum(amplitude: 0.002)
            for index in 0..<16 {
                let tapTime = 1.0 + Double(index) * 2.0
                stream.addTap(
                    atSample: stream.sampleIndex(at: tapTime),
                    peak: 0.08 + generator.unit() * 0.3,
                    shape: .random(generator: &generator)
                )
                let distractor = stream.sampleIndex(at: tapTime + 0.45)
                switch index % 3 {
                case 0:
                    stream.addSpeech(atSample: distractor)
                case 1:
                    stream.addSustainedTone(atSample: distractor, amplitude: 0.08, frequency: 880, duration: 0.4)
                default:
                    stream.addSpeech(atSample: distractor, level: 0.4, duration: 0.5)
                }
            }
            if includeProbe { stream.addProbeLoop() }

            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "probe \(includeProbe): \(score)")
            XCTAssertEqual(score.precision, 1, "probe \(includeProbe): \(score)")
        }
    }

    func testActiveProbeNeverHidesTaps() {
        for seed in UInt64(1)...3 {
            var generator = SeededNoise(state: seed)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 9)
            stream.addWhiteNoise(rms: 0.0005, generator: &generator)
            stream.addProbeLoop()
            var time = 1.0
            while time < 8.6 {
                stream.addTap(
                    atSample: stream.sampleIndex(at: time),
                    peak: 0.05 + generator.unit() * 0.25,
                    shape: .random(generator: &generator)
                )
                time += 0.30 + generator.unit() * 0.10
            }
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "seed \(seed): \(score)")
            XCTAssertEqual(score.precision, 1, "seed \(seed): \(score)")
        }
    }

    func testRoomGettingLouderDoesNotCascadeAndTapsRemainDetectable() {
        for loudRMS in [0.003, 0.006, 0.015, 0.03] {
            var generator = SeededNoise(state: 5)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 12)
            let step = stream.sampleIndex(at: 4)
            for index in 0..<stream.sampleCount {
                let rms = index < step ? 0.0005 : loudRMS
                stream.channels[0][index] = Float((generator.unit() * 2 - 1) * rms * 3.0.squareRoot())
            }
            for index in 0..<6 {
                stream.addTap(
                    atSample: stream.sampleIndex(at: 6.0 + Double(index) * 0.9),
                    peak: 0.3,
                    shape: .random(generator: &generator)
                )
            }
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "loud \(loudRMS): \(score)")
            XCTAssertEqual(score.precision, 1, "loud \(loudRMS): \(score)")
        }
    }

    // MARK: - Timing behavior

    func testRecoveryAfterLoudSoundEnds() {
        // A rejected loud sound raises the noise floor; taps must be detectable
        // again within 0.75 s of it ending, and firm taps almost immediately.
        let cases: [(gap: Double, peak: Double)] = [
            (0.10, 0.4),
            (0.25, 0.15),
            (0.75, 0.05),
            (1.50, 0.05)
        ]
        for testCase in cases {
            for distractor in 0..<2 {
                var generator = SeededNoise(state: 11)
                var stream = LabeledStream(sampleRate: sampleRate, duration: 4 + testCase.gap)
                stream.addWhiteNoise(rms: 0.0007, generator: &generator)
                let start = stream.sampleIndex(at: 1.0)
                if distractor == 0 {
                    stream.addSpeech(atSample: start, duration: 0.3)
                } else {
                    stream.addSustainedTone(atSample: start, amplitude: 0.08, frequency: 880, duration: 0.3)
                }
                stream.addTap(atSample: stream.sampleIndex(at: 1.3 + testCase.gap), peak: testCase.peak)

                let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
                let score = DetectionScore.score(
                    events: detector.run(stream),
                    truth: stream.tapOnsets,
                    sampleRate: sampleRate,
                    tolerance: onsetTolerance
                )
                let label = "distractor \(distractor), gap \(testCase.gap) s, peak \(testCase.peak)"
                XCTAssertEqual(score.recall, 1, "\(label): \(score)")
                XCTAssertEqual(score.precision, 1, "\(label): \(score)")
            }
        }
    }

    func testDoubleTapInsideDeadTimeEmitsOnlyTheFirstTap() {
        // Each accepted tap occupies the 90 ms analysis window plus a 140 ms
        // refractory period. A second tap inside that span is suppressed
        // (never reported as a duplicate or with a shifted onset). Spacing
        // shorter than the analysis window is covered by a known-issue test.
        for spacing in [0.10, 0.15, 0.20] {
            var generator = SeededNoise(state: 51)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 8)
            stream.addWhiteNoise(rms: 0.0007, generator: &generator)
            var firstTaps: [Int] = []
            for pair in 0..<6 {
                let first = stream.sampleIndex(at: 1.0 + Double(pair) * 1.0)
                firstTaps.append(first)
                stream.addTap(atSample: first, peak: 0.2)
                stream.addTap(atSample: first + stream.sampleIndex(at: spacing), peak: 0.2)
            }
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let events = detector.run(stream)
            let score = DetectionScore.score(
                events: events,
                truth: firstTaps,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "spacing \(spacing): \(score)")
            XCTAssertEqual(events.count, firstTaps.count, "spacing \(spacing): \(score)")
        }
    }

    func testTapsSpacedBeyondDeadTimeAreAllDetected() {
        for spacing in [0.25, 0.30, 0.50] {
            var generator = SeededNoise(state: 61)
            var stream = LabeledStream(sampleRate: sampleRate, duration: 1.5 + spacing * 20)
            stream.addWhiteNoise(rms: 0.0007, generator: &generator)
            for index in 0..<20 {
                stream.addTap(atSample: stream.sampleIndex(at: 1.0 + Double(index) * spacing), peak: 0.2)
            }
            let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
            let score = DetectionScore.score(
                events: detector.run(stream),
                truth: stream.tapOnsets,
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "spacing \(spacing): \(score)")
            XCTAssertEqual(score.precision, 1, "spacing \(spacing): \(score)")
        }
    }

    func testTapsDuringWarmUpAreIgnoredAndResetRestartsTheTimeline() {
        var generator = SeededNoise(state: 71)
        var stream = LabeledStream(sampleRate: sampleRate, duration: 2)
        stream.addWhiteNoise(rms: 0.0007, generator: &generator)
        stream.addTap(atSample: stream.sampleIndex(at: 0.3), peak: 0.3)
        stream.addTap(atSample: stream.sampleIndex(at: 1.2), peak: 0.3)
        let warmUpTap = stream.tapOnsets[0]
        let liveTap = stream.tapOnsets[1]

        let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
        for pass in 0..<2 {
            let events = detector.run(stream)
            let score = DetectionScore.score(
                events: events,
                truth: [liveTap],
                sampleRate: sampleRate,
                tolerance: onsetTolerance
            )
            XCTAssertEqual(score.recall, 1, "pass \(pass): \(score)")
            XCTAssertEqual(score.precision, 1, "pass \(pass): tap at \(warmUpTap) during warm-up must be ignored, \(score)")
            XCTAssertEqual(detector.totalSamples, Int64(stream.sampleCount))
            detector.reset()
            XCTAssertEqual(detector.totalSamples, 0)
        }
    }

    // MARK: - Known limitations

    func testKnownIssueLargeCallbacksDropLateTaps() throws {
        // macOS commonly delivers ~100 ms input buffers (4800 frames at 48 kHz)
        // regardless of the requested tap size. When the onset lands late in
        // such a buffer, the emitted window is cut from the pre-roll start, so
        // the onset is clamped near the end of the window and the impact gate
        // rejects the tap.
        try XCTSkipIf(true, "Known detector limitation: callbacks larger than the analysis window lose late taps")
        assertFullRecall(plans: [.fixed(4_096), .fixed(4_800)], rate: sampleRate)
    }

    func testKnownIssueTinyCallbacksMissTaps() throws {
        // With ~1 ms callbacks the impact can fill more than 20% of a single
        // buffer, so the strong-sample check treats it as sustained and the
        // noise floor then adapts toward the tap.
        try XCTSkipIf(true, "Known detector limitation: callbacks of 64-128 frames miss some taps")
        assertFullRecall(plans: [.fixed(64), .fixed(128)], rate: sampleRate)
    }

    func testKnownIssueDoubleTapInsideAnalysisWindowLosesBothTaps() throws {
        // A second tap 50 ms after the first lands inside the first tap's 90 ms
        // window, which then looks sustained to the impact gate, so neither tap
        // is reported. The desired behavior is to keep the first tap.
        try XCTSkipIf(true, "Known detector limitation: a second tap within 90 ms drops the first tap")
        var generator = SeededNoise(state: 51)
        var stream = LabeledStream(sampleRate: sampleRate, duration: 8)
        stream.addWhiteNoise(rms: 0.0007, generator: &generator)
        var firstTaps: [Int] = []
        for pair in 0..<6 {
            let first = stream.sampleIndex(at: 1.0 + Double(pair))
            firstTaps.append(first)
            stream.addTap(atSample: first, peak: 0.2)
            stream.addTap(atSample: first + stream.sampleIndex(at: 0.05), peak: 0.2)
        }
        let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
        let events = detector.run(stream)
        let score = DetectionScore.score(events: events, truth: firstTaps, sampleRate: sampleRate, tolerance: onsetTolerance)
        XCTAssertEqual(score.recall, 1, "\(score)")
        XCTAssertEqual(events.count, firstTaps.count, "\(score)")
    }

    func testKnownIssueSaturatedKnockMissedDependingOnCallbackAlignment() throws {
        // When a hard knock clips both the impact and its resonance, more than
        // 20% of the callback sits near the clipped peak, so the strong-sample
        // check treats it as sustained and the noise floor adapts toward it.
        try XCTSkipIf(true, "Known detector limitation: fully saturated knocks can be missed")
        var generator = SeededNoise(state: 41)
        var stream = LabeledStream(sampleRate: sampleRate, duration: 5)
        stream.addWhiteNoise(rms: 0.0007, generator: &generator)
        for index in 0..<5 {
            stream.addTap(atSample: stream.sampleIndex(at: 1.0 + Double(index) * 0.5), peak: 3.0)
        }
        stream.channels[0] = stream.channels[0].map { min(max($0, -1), 1) }
        let detector = StreamingTapDetector(sampleRate: sampleRate, channelCount: 1)
        let score = DetectionScore.score(
            events: detector.run(stream),
            truth: stream.tapOnsets,
            sampleRate: sampleRate,
            tolerance: onsetTolerance
        )
        XCTAssertEqual(score.recall, 1, "\(score)")
        XCTAssertEqual(score.precision, 1, "\(score)")
    }

    // MARK: - Helpers

    private func assertFullRecall(plans: [BufferPlan], rate: Double, file: StaticString = #filePath, line: UInt = #line) {
        for plan in plans {
            for seed in UInt64(1)...3 {
                let stream = tapSequence(sampleRate: rate, seed: seed)
                let detector = StreamingTapDetector(sampleRate: rate, channelCount: 1)
                let score = DetectionScore.score(
                    events: detector.run(stream, buffers: plan),
                    truth: stream.tapOnsets,
                    sampleRate: rate,
                    tolerance: onsetTolerance
                )
                XCTAssertEqual(score.recall, 1, "\(plan), seed \(seed): \(score)", file: file, line: line)
                XCTAssertEqual(score.precision, 1, "\(plan), seed \(seed): \(score)", file: file, line: line)
            }
        }
    }

    /// Taps of varied loudness and desk resonance at irregular intervals over
    /// a quiet room, starting after the detector's warm-up.
    private func tapSequence(sampleRate: Double, seed: UInt64, count: Int = 30) -> LabeledStream {
        var generator = SeededNoise(state: seed)
        let spacing = 0.35
        var stream = LabeledStream(sampleRate: sampleRate, duration: 1.0 + spacing * Double(count) + 0.3)
        stream.addWhiteNoise(rms: 0.0007, generator: &generator)
        for index in 0..<count {
            let jitter = Int(generator.unit() * sampleRate * 0.05)
            stream.addTap(
                atSample: stream.sampleIndex(at: 1.0 + spacing * Double(index)) + jitter,
                peak: 0.05 + generator.unit() * 0.4,
                shape: .random(generator: &generator)
            )
        }
        return stream
    }
}
