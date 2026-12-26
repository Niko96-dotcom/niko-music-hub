import CoreTestSupport
import Foundation
import os
import XCTest
@testable import NikoMusicCore

final class CloudOnlyFileTests: XCTestCase {
    /// macOS lets only a file provider mark a file as cloud-only, so the waiting tests stand in for that answer.
    func testAnOrdinaryAndAMissingFileAreNotWaitedFor() async throws {
        let url = TestAudio.temporaryURL("cloud-only", extension: "wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for name in ["missing", "ordinary"] {
            if name == "ordinary" { try Data("content".utf8).write(to: url) }
            XCTAssertFalse(CloudOnlyFile.isCloudOnly(url), name)
            let isLocal = await CloudOnlyFile.waitUntilLocal(url, every: .seconds(3_600))
            XCTAssertTrue(isLocal, name)
        }
    }

    func testTheWaitEndsWhenTheContentArrives() async {
        let answers = OSAllocatedUnfairLock(initialState: [true, true, false])
        let isLocal = await CloudOnlyFile.waitUntilLocal(URL(fileURLWithPath: "/song.wav"), every: .milliseconds(1)) { _ in
            answers.withLock { $0.removeFirst() }
        }
        XCTAssertTrue(isLocal)
        XCTAssertTrue(answers.withLock { $0.isEmpty }, "it asked until the file was here")
    }

    func testACancelledWaitEndsAtOnce() async {
        let wait = Task {
            await CloudOnlyFile.waitUntilLocal(URL(fileURLWithPath: "/song.wav"), every: .seconds(3_600)) { _ in true }
        }
        wait.cancel()
        let isLocal = await wait.value
        XCTAssertFalse(isLocal)
    }
}
