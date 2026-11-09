import AVFoundation
import XCTest
@testable import FeatureArchiveBrowser

@MainActor
final class ArchivePreviewSeekRelativeTests: XCTestCase {
    func testSeekRelativeMovesCurrentTime() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-088-seek-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeSilentWAV(seconds: 12, at: url)

        let player = ArchivePreviewPlayer()
        defer { player.forceStop() }
        player.load(url: url, position: 0, autoplay: false)
        let duration = try await waitForDuration(on: player)
        XCTAssertGreaterThan(duration, 10)

        player.seek(to: 3, url: url)
        XCTAssertEqual(player.currentTime, 3, accuracy: 0.2)

        player.seekRelative(5, url: url)
        XCTAssertEqual(player.currentTime, 8, accuracy: 0.2)

        player.seekRelative(-5, url: url)
        XCTAssertEqual(player.currentTime, 3, accuracy: 0.2)

        player.seekRelative(100, url: url)
        XCTAssertEqual(player.currentTime, duration, accuracy: 0.2)
    }

    /// The position changes ten times a second while a preview plays. Every view that
    /// observes the player (the whole archive browser) would re-render on each change,
    /// which made board scrolling stutter during playback; only `position` may publish.
    func testPlaybackPublishesThePositionNotThePlayer() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-position-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeSilentWAV(seconds: 12, at: url)

        // No metadata revision: the warm-up stops before it can publish a hook or duration.
        let player = ArchivePreviewPlayer(metadataRevisionLoader: { _ in nil })
        defer { player.forceStop() }
        player.setVolume(0)
        player.load(url: url, position: 0, autoplay: true)
        _ = try await waitForDuration(on: player)
        let start = try await waitForPosition(on: player, atLeast: 0.1)

        var playerChanges = 0
        var positionChanges = 0
        let playerSink = player.objectWillChange.sink { playerChanges += 1 }
        let positionSink = player.position.objectWillChange.sink { positionChanges += 1 }
        defer {
            playerSink.cancel()
            positionSink.cancel()
        }
        _ = try await waitForPosition(on: player, atLeast: start + 0.5)

        XCTAssertGreaterThanOrEqual(positionChanges, 3, "the position follows playback")
        XCTAssertEqual(playerChanges, 0, "a playing preview must not publish on the player")
    }

    /// A time-observer tick sampled before a seek can reach the player after it. It set the
    /// position back to the older time, so the playhead jumped back until the next tick, and
    /// near the end it could trip the auto-pause. Ticks wait for the seek to complete.
    func testATickFromBeforeASeekDoesNotMoveThePlayheadBack() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-stale-tick-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeSilentWAV(seconds: 12, at: url)

        let player = ArchivePreviewPlayer(metadataRevisionLoader: { _ in nil })
        defer { player.forceStop() }
        player.setVolume(0)
        player.load(url: url, position: 0, autoplay: false)
        let duration = try await waitForDuration(on: player)

        // The seek and the stale tick run in one main-actor turn, as when the tick was
        // queued on main before the seek: the seek cannot have completed yet.
        player.seek(to: 8, url: url)
        player.receivePlaybackTick(at: 3, requestGeneration: player.requestGeneration)
        XCTAssertEqual(player.currentTime, 8, accuracy: 0.001, "a tick from before the seek moved the playhead back")

        // Near the end, a stale tick at the end must not pause the play request.
        player.toggle(at: url)
        player.seek(to: duration - 2, url: url)
        player.receivePlaybackTick(at: duration, requestGeneration: player.requestGeneration)
        XCTAssertTrue(player.playbackIntentActive, "a stale tick at the end paused playback")
        XCTAssertEqual(player.currentTime, duration - 2, accuracy: 0.001)

        // Once the seek completes, the ticks drive the position again.
        _ = try await waitForPosition(on: player, atLeast: duration - 1.8)
    }

    func testSeekWhileLoadingRetargetsStartAndFinishesLoading() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-120-seek-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeSilentWAV(seconds: 12, at: url)

        let player = ArchivePreviewPlayer()
        defer { player.forceStop() }
        player.load(url: url, position: 0, autoplay: false)
        XCTAssertTrue(player.isLoading)

        player.seek(to: 4, url: url)
        player.seekRelative(2, url: url)
        _ = try await waitForDuration(on: player)

        XCTAssertFalse(player.isLoading)
        XCTAssertEqual(player.currentTime, 6, accuracy: 0.2)
    }

    func testSongMenuOwnsOptionArrowSkip() throws {
        let commands = try featureSource("ArchiveShortcutFocusPolicy.swift")
        let songMenu = try String(
            contentsOfFile: "Sources/NikoMusicHub/Commands/HubSongCommands.swift",
            encoding: .utf8
        )
        let browser = try featureSource("ArchiveBrowserView.swift")

        XCTAssertTrue(songMenu.contains("Button(\"Skip Back 5 Seconds\")"))
        XCTAssertTrue(songMenu.contains("Button(\"Skip Forward 5 Seconds\")"))
        XCTAssertTrue(songMenu.contains(".keyboardShortcut(.leftArrow, modifiers: .option)"))
        XCTAssertTrue(songMenu.contains(".keyboardShortcut(.rightArrow, modifiers: .option)"))
        XCTAssertTrue(songMenu.contains("skipPreviewBack"))
        XCTAssertTrue(songMenu.contains("skipPreviewForward"))
        XCTAssertTrue(songMenu.contains("canSkipPreview"))

        XCTAssertTrue(commands.contains("canSkipPreview"))
        XCTAssertTrue(commands.contains("skipPreviewBack"))
        XCTAssertTrue(commands.contains("skipPreviewForward"))

        XCTAssertTrue(browser.contains("seekRelative(-5"))
        XCTAssertTrue(browser.contains("seekRelative(5"))
        XCTAssertTrue(browser.contains("canSkipPreview:"))
        XCTAssertTrue(browser.contains("allowsSongShortcuts"))
        XCTAssertFalse(browser.contains(".keyboardShortcut(.leftArrow"))
        XCTAssertFalse(browser.contains(".keyboardShortcut(.rightArrow"))
        XCTAssertFalse(browser.contains("onKeyPress(.leftArrow"))
        XCTAssertFalse(browser.contains("onKeyPress(.rightArrow"))
    }

    func testPersistentPlayerWiresSeekRelativeWithoutStealingArrows() throws {
        let player = try featureSource("ArchivePersistentPlayerView.swift")
        XCTAssertTrue(player.contains("gobackward.5"))
        XCTAssertTrue(player.contains("goforward.5"))
        XCTAssertTrue(player.contains("seekRelative(-5"))
        XCTAssertTrue(player.contains("seekRelative(5"))
        XCTAssertTrue(player.contains("Skip back 5 seconds"))
        XCTAssertTrue(player.contains("Skip forward 5 seconds"))
        XCTAssertTrue(player.contains("player.duration > 0"))
        XCTAssertFalse(
            player.contains(".keyboardShortcut(.leftArrow"),
            "Option-arrow skip is owned by Song commands so it cannot double-fire"
        )
        XCTAssertFalse(player.contains(".keyboardShortcut(.rightArrow"))
    }

    func testSkipIsSongMenuOnlyNotContextMenu() throws {
        let contextMenu = try featureSource("SongItemCommands.swift")
        XCTAssertFalse(contextMenu.contains("Skip Back 5 Seconds"))
        XCTAssertFalse(contextMenu.contains("Skip Forward 5 Seconds"))
        XCTAssertFalse(contextMenu.contains("seekRelative("))
    }

    /// The loaded duration; the player publishes it, its loading flag and its error.
    private func waitForDuration(on player: ArchivePreviewPlayer) async throws -> Double {
        try await waitUntil("the preview duration", on: player) {
            player.duration > 0 && !player.isLoading && player.playbackError == nil
        }
        return player.duration
    }

    /// The playback position; `player.position` publishes it as playback runs.
    private func waitForPosition(on player: ArchivePreviewPlayer, atLeast seconds: Double) async throws -> Double {
        try await waitUntil("the position to reach \(seconds)", on: player.position) { player.currentTime >= seconds }
        return player.currentTime
    }

    private func makeSilentWAV(seconds: Int, at url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 8_000))
        )
        buffer.frameLength = buffer.frameCapacity
        if let samples = buffer.floatChannelData?[0] {
            samples.initialize(repeating: 0, count: Int(buffer.frameLength))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    private func featureSource(_ filename: String) throws -> String {
        try String(contentsOfFile: "Sources/FeatureArchiveBrowser/\(filename)", encoding: .utf8)
    }
}
