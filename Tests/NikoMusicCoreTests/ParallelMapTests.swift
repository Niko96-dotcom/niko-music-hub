import CoreTestSupport
import XCTest
@testable import NikoMusicCore

/// `ParallelMap.map` and `Array.equalsConcurrently`: the parallel helpers must match their serial counterparts.
final class ParallelMapTests: XCTestCase {
    func testMatchesSerialMapAndKeepsOrder() {
        let input = Array(0..<5_000)
        XCTAssertEqual(ParallelMap.map(input) { $0 * 3 + 1 }, input.map { $0 * 3 + 1 })
    }

    func testSmallAndEmptyInputsRunSerially() {
        XCTAssertEqual(ParallelMap.map([Int]()) { $0 }, [])
        XCTAssertEqual(ParallelMap.map([7]) { $0 + 1 }, [8])
        XCTAssertEqual(ParallelMap.map(Array(0..<10)) { $0 * $0 }, (0..<10).map { $0 * $0 })
    }

    func testRunsOnSeveralThreadsForLargeInput() throws {
        let lock = NSLock()
        nonisolated(unsafe) var threads = Set<Thread>()
        let severalCores = ProcessInfo.processInfo.activeProcessorCount > 1
        // The first thread holds its element until a second thread has claimed one, so the
        // result does not depend on how fast one thread gets through the input.
        let secondThread = DispatchSemaphore(value: 0)
        _ = ParallelMap.map(Array(0..<2_000), minimumParallelCount: 8) { value -> Int in
            let newThreadCount = lock.withLock { threads.insert(Thread.current).inserted ? threads.count : 0 }
            if newThreadCount == 2 { secondThread.signal() }
            if newThreadCount == 1, severalCores,
               secondThread.wait(timeout: .now() + eventWaitTimeout) == .timedOut {
                XCTFail("timed out waiting for a second thread to claim an element")
            }
            return value
        }
        if severalCores {
            XCTAssertGreaterThan(lock.withLock { threads.count }, 1)
        }
    }

    func testASingleThreadBudgetRunsOnTheCallingThread() {
        // `Thread` is not Sendable; the test only compares identity, so it captures it unchecked.
        nonisolated(unsafe) let caller = Thread.current
        nonisolated(unsafe) var sawOtherThread = false
        _ = ParallelMap.map(Array(0..<500), minimumParallelCount: 2, maximumThreads: 1) { value -> Int in
            if Thread.current != caller { sawOtherThread = true }
            return value
        }
        XCTAssertFalse(sawOtherThread)
    }

    func testThreadBudgetIsNotExceeded() {
        let lock = NSLock()
        nonisolated(unsafe) var running = 0
        nonisolated(unsafe) var peak = 0
        _ = ParallelMap.map(Array(0..<400), minimumParallelCount: 2, maximumThreads: 3) { value -> Int in
            lock.withLock { running += 1; peak = max(peak, running) }
            // Slow work, so that threads overlap: a thread beyond the budget would show in
            // `peak`. Its absence has no event to wait for.
            Thread.sleep(forTimeInterval: 0.0005)
            lock.withLock { running -= 1 }
            return value
        }
        XCTAssertLessThanOrEqual(lock.withLock { peak }, 3)
    }

    func testRethrowsTheFailureWithTheLowestIndex() {
        struct Failure: Error, Equatable { let index: Int }
        let input = Array(0..<4_000)
        XCTAssertThrowsError(try ParallelMap.map(input) { value -> Int in
            if value % 500 == 499 { throw Failure(index: value) }
            return value
        }) { error in
            XCTAssertEqual(error as? Failure, Failure(index: 499))
        }
    }

    func testNormalizingSongsMatchesTheSerialPass() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let songs = (0..<400).map { index -> Song in
            let folder = URL(fileURLWithPath: "/tmp/parallel-\(index)", isDirectory: true)
            let names = ["Song \(index) mix.wav", "Song \(index) v2 master.wav", "Song \(index) instr.wav", "Song \(index) (Bass).wav"]
            let previews = names.map { name in
                PreviewCandidate(
                    filePath: folder.appendingPathComponent("Mixdown").appendingPathComponent(name),
                    fileName: name, folderRole: .mixdown, modifiedAt: date, detectedRole: .unknown,
                    durationSeconds: Double(40 + index % 7)
                )
            }
            return Song(folderPath: folder, originalFolderName: "Song \(index)", displayTitle: "Song \(index)",
                        previewCandidates: previews)
        }
        XCTAssertEqual(PreviewAutoSelectionNormalizer.normalized(songs), songs.map(PreviewAutoSelectionNormalizer.normalized))
    }

    // MARK: - equalsConcurrently

    private func equalitySongs(_ count: Int) -> [Song] {
        (0..<count).map { index in
            Song(folderPath: URL(fileURLWithPath: "/tmp/equal-\(index)", isDirectory: true),
                 originalFolderName: "Song \(index)", displayTitle: "Song \(index)",
                 scanWarnings: index % 3 == 0 ? ["warning"] : [])
        }
    }

    func testEqualArraysAreEqualWhetherOrNotTheyShareStorage() {
        let first = equalitySongs(3_000)
        XCTAssertTrue(first.equalsConcurrently(first))
        XCTAssertTrue(first.equalsConcurrently(equalitySongs(3_000)))
        XCTAssertTrue([Song]().equalsConcurrently([]))
    }

    func testAMismatchAnywhereIsFound() {
        let base = equalitySongs(3_000)
        for position in [0, 1, 374, 375, 1_500, 2_998, 2_999] {
            var changed = equalitySongs(3_000)
            changed[position].scanWarnings.append("changed")
            XCTAssertFalse(base.equalsConcurrently(changed), "position \(position)")
            XCTAssertNotEqual(base, changed)
        }
    }

    func testDifferentCountsAndSmallArraysMatchEquality() {
        XCTAssertFalse(equalitySongs(10).equalsConcurrently(equalitySongs(11)))
        XCTAssertTrue(equalitySongs(10).equalsConcurrently(equalitySongs(10)))
        var changed = equalitySongs(10)
        changed[9].isIgnored = true
        XCTAssertFalse(equalitySongs(10).equalsConcurrently(changed))
        XCTAssertEqual([1, 2, 3].equalsConcurrently([1, 2, 3]), [1, 2, 3] == [1, 2, 3])
    }
}
