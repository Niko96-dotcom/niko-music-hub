@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import NikoMusicCore
import XCTest

/// NMH-137: headphone unplug pauses preview without clearing the persistent session.
/// Hardware unplug and Cmd-H hide remain `runtime only`; this covers the testable hook.
@MainActor
final class ArchivePreviewRouteObserverTests: XCTestCase {
    func testOldDeviceUnavailablePausesWithoutClearingSession() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = ArchivePreviewSession(capture: AudioCaptureActivity())
        defer { session.clear() }
        XCTAssertNotNil(session.routeObserver, "Session must start the route observer (NMH-137 wiring)")
        session.audition(song: fixture.song, openSong: {})
        try await ready(session.player)
        XCTAssertTrue(session.isPlaying, "Precondition: fixture preview is playing before the route change")
        session.routeObserver?.handleRouteChange()
        XCTAssertFalse(session.isPlaying)
        XCTAssertFalse(session.player.playbackIntentActive)
        XCTAssertNotNil(session.preview, "Unplug pauses; it must not clear the persistent session")
        XCTAssertEqual(session.preview?.id, fixture.previews[0].id)
    }

    /// The store opens the audio connection at launch, so the first preview does not pay for it.
    func testTheStoreStartsTheObserverWithoutAPlayer() async throws {
        let store = ArchiveLibraryStore(context: TestToolContext.make(), archiveRootWatcher: NoopArchiveRootWatcher())
        let session = store.previewSession
        XCTAssertEqual(session.routeObserver?.isObserving, false, "the store does not wait for CoreAudio")
        await drainMainQueue()
        let installation = try XCTUnwrap(session.routeObserver?.installation, "the store starts the observer")
        await installation.value
        XCTAssertEqual(session.routeObserver?.isObserving, true)
        XCTAssertFalse(session.player.hasPlayer, "only a transport action allocates a player")
    }

    /// Every path that can start audio, each on a new session: when `AVPlayer` first plays, the
    /// observer is already active.
    func testTheObserverIsActiveBeforeTheFirstPlayOnEveryPath() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let url = fixture.previews[0].filePath
        let paths: [(String, @MainActor (ArchivePreviewSession) -> Void)] = [
            ("audition", { $0.audition(song: fixture.song, openSong: {}) }),
            ("play the selection", { $0.followSelection(fixture.song, openSong: {}); $0.toggle() }),
            ("compare", {
                $0.audition(song: fixture.song, openSong: {})
                $0.compare(song: fixture.song, candidate: fixture.previews[1])
            }),
            ("seek, then play", {
                $0.followSelection(fixture.song, openSong: {})
                $0.player.seek(to: 1, url: url)
                $0.toggle()
            }),
            ("prepare, then play", { $0.player.prepare(url: url); $0.player.toggle(at: url) }),
            ("skip while the preview loads", {
                $0.audition(song: fixture.song, openSong: {})
                $0.player.seekRelative(1, url: url)
            }),
            ("pause and play again while the preview loads", {
                $0.audition(song: fixture.song, openSong: {})
                $0.toggle()
                $0.toggle()
            }),
        ]
        for (name, play) in paths {
            let session = ArchivePreviewSession(capture: AudioCaptureActivity())
            session.volume = 0
            let player = session.player
            let gate = TestGate()
            player.prepareOutput = { [routeObserver = session.routeObserver] in
                await gate.enterAndWait()
                await routeObserver?.start()
            }
            play(session)
            try await gate.waitForEntry("\(name): the player asks for the observer")
            try await ready(player)
            // The start seek is over and the play request stands; only the observer is missing.
            XCTAssertTrue(player.playbackIntentActive, name)
            XCTAssertFalse(player.hasStartedOutput, "\(name): audio started before the observer")
            XCTAssertEqual(session.routeObserver?.isObserving, false, name)

            gate.open()
            try await waitUntil("\(name): the output to start", on: player.position, player) { player.hasStartedOutput }
            XCTAssertEqual(session.routeObserver?.isObserving, true, "\(name): audio started before the observer")
            session.clear()
        }
    }

    private func ready(_ player: ArchivePreviewPlayer, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("the preview to load", on: player, file: file, line: line) {
            !player.isLoading || player.playbackError != nil
        }
        XCTAssertNil(player.playbackError)
        XCTAssertFalse(player.isLoading)
    }

    private func makeFixture() throws -> (root: URL, song: Song, previews: [PreviewCandidate]) {
        try PreviewAudioFixture.make(root: FileManager.default.temporaryDirectory.appendingPathComponent("NMHRoute-\(UUID())"))
    }
}
