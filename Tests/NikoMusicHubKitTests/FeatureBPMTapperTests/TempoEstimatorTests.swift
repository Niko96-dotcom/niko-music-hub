import NikoMusicHubKit
import XCTest

final class TempoEstimatorTests: XCTestCase {
    /// Feeds `intervals` as consecutive taps starting at `start` and returns the last estimate.
    private func feed(
        _ intervals: [TimeInterval],
        into estimator: inout TempoEstimator,
        start: TimeInterval = 0.0
    ) -> TempoEstimate {
        var timestamp = start
        var estimate = estimator.tap(at: timestamp)
        for interval in intervals {
            timestamp += interval
            estimate = estimator.tap(at: timestamp)
        }
        return estimate
    }

    func testWindowDropsTheOldestTapAfterConfiguredLimit() throws {
        let configuration = TempoEstimatorConfiguration(recentIntervalLimit: 3)
        var windowed = TempoEstimator(configuration: configuration)
        var freshOverKeptTaps = TempoEstimator(configuration: configuration)
        var unlimited = TempoEstimator()

        let windowedEstimate = feed([0.50, 0.50, 0.60, 0.60], into: &windowed)
        let keptEstimate = feed([0.50, 0.60, 0.60], into: &freshOverKeptTaps, start: 0.5)
        let unlimitedEstimate = feed([0.50, 0.50, 0.60, 0.60], into: &unlimited)

        XCTAssertEqual(windowedEstimate.acceptedIntervalCount, 3)
        XCTAssertEqual(windowedEstimate.tapCount, 5)
        XCTAssertEqual(
            try XCTUnwrap(windowedEstimate.bpm),
            try XCTUnwrap(keptEstimate.bpm),
            accuracy: 0.001
        )
        let unlimitedBPM = try XCTUnwrap(unlimitedEstimate.bpm)
        let windowedBPM = try XCTUnwrap(windowedEstimate.bpm)
        XCTAssertGreaterThan(abs(unlimitedBPM - windowedBPM), 1.0)
    }

    func testStrayTapBetweenBeatsIsIgnoredAndRunContinues() throws {
        var estimator = TempoEstimator()
        let steady = feed([0.5, 0.5, 0.5, 0.5], into: &estimator)

        let stray = estimator.tap(at: 2.25)
        let recovered = estimator.tap(at: 2.5)

        XCTAssertEqual(stray.status, .outlierIgnored)
        XCTAssertFalse(stray.intervalAccepted)
        XCTAssertEqual(stray.tapCount, steady.tapCount)
        XCTAssertEqual(try XCTUnwrap(stray.bpm), 120.0, accuracy: 0.001)
        XCTAssertTrue(recovered.intervalAccepted)
        XCTAssertEqual(try XCTUnwrap(recovered.bpm), 120.0, accuracy: 0.001)
        XCTAssertEqual(recovered.tapCount, steady.tapCount + 1)
        XCTAssertEqual(recovered.acceptedIntervalCount, steady.acceptedIntervalCount + 1)
        XCTAssertEqual(recovered.status, .stableEstimate)
    }

    func testMissedBeatCountsAsTwoBeats() throws {
        var estimator = TempoEstimator()
        let steady = feed([0.5, 0.5, 0.5], into: &estimator)

        let afterGap = estimator.tap(at: 2.5)
        let following = estimator.tap(at: 3.0)

        XCTAssertTrue(afterGap.intervalAccepted)
        XCTAssertEqual(afterGap.status, .stableEstimate)
        XCTAssertEqual(try XCTUnwrap(afterGap.bpm), 120.0, accuracy: 0.001)
        XCTAssertEqual(afterGap.tapCount, steady.tapCount + 1)
        XCTAssertEqual(afterGap.acceptedIntervalCount, steady.acceptedIntervalCount + 1)
        XCTAssertEqual(try XCTUnwrap(following.bpm), 120.0, accuracy: 0.001)
        XCTAssertEqual(following.tapCount, steady.tapCount + 2)
    }

    func testNonFiniteFirstTapLeavesEstimatorIdle() {
        var estimator = TempoEstimator()
        let ignored = estimator.tap(at: Double.nan)
        XCTAssertFalse(ignored.intervalAccepted)
        XCTAssertEqual(ignored.tapCount, 0)
        XCTAssertEqual(ignored.acceptedIntervalCount, 0)
        XCTAssertNil(ignored.bpm)

        let first = estimator.tap(at: 10.0)
        XCTAssertEqual(first.status, .waitingForSecondTap)
        XCTAssertEqual(first.tapCount, 1)
    }

    func testSteadySlowerTempoStartsNewRunAfterThreeTaps() throws {
        var estimator = TempoEstimator()
        _ = feed([0.5, 0.5, 0.5, 0.5], into: &estimator)

        // 120 → 75 BPM. After two slow taps a missed beat and a new tempo still
        // look alike; the third slow tap settles it.
        let firstSlow = estimator.tap(at: 2.8)
        XCTAssertEqual(firstSlow.status, .outlierIgnored)
        XCTAssertEqual(try XCTUnwrap(firstSlow.bpm), 120.0, accuracy: 0.001)

        let secondSlow = estimator.tap(at: 3.6)
        XCTAssertNotEqual(secondSlow.status, .longPauseReset)

        let switched = estimator.tap(at: 4.4)
        XCTAssertEqual(switched.status, .longPauseReset)
        XCTAssertTrue(switched.intervalAccepted)
        XCTAssertEqual(try XCTUnwrap(switched.bpm), 75.0, accuracy: 0.001)
        XCTAssertEqual(switched.acceptedIntervalCount, 3)
        XCTAssertEqual(switched.tapCount, 4)

        let following = estimator.tap(at: 5.2)
        XCTAssertTrue(following.intervalAccepted)
        XCTAssertEqual(try XCTUnwrap(following.bpm), 75.0, accuracy: 0.001)
        XCTAssertEqual(following.tapCount, 5)
    }

    func testHalfTimeTappingStartsNewRunAfterThreeGaps() throws {
        var estimator = TempoEstimator()
        _ = feed([0.5, 0.5, 0.5, 0.5], into: &estimator)

        // One or two exact two-beat gaps are missed beats at 120 BPM ...
        let firstGap = estimator.tap(at: 3.0)
        let secondGap = estimator.tap(at: 4.0)
        XCTAssertEqual(try XCTUnwrap(firstGap.bpm), 120.0, accuracy: 0.001)
        XCTAssertEqual(firstGap.tapCount, 6)
        XCTAssertEqual(try XCTUnwrap(secondGap.bpm), 120.0, accuracy: 0.001)
        XCTAssertEqual(secondGap.tapCount, 7)

        // ... the third means the person taps 60 BPM.
        let switched = estimator.tap(at: 5.0)
        XCTAssertEqual(switched.status, .longPauseReset)
        XCTAssertEqual(try XCTUnwrap(switched.bpm), 60.0, accuracy: 0.001)
        XCTAssertEqual(switched.tapCount, 4)
        XCTAssertEqual(switched.acceptedIntervalCount, 3)
    }
}
