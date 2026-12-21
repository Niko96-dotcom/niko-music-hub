@testable import NikoMusicHubKit
import CoreTestSupport
import HubTestSupport
import Foundation
import NikoMusicCore
import XCTest

/// Regression for scan-hang on the open plugins section: `applyCatalogScanUpdate`
/// invalidates CPR summaries by canceling the shared `cprPlugins` task for ANY
/// changed CPR, which also cancels a pending selected load. Without a restart,
/// an expanded section stays on "Loading plugin list..." with a nil summary.
/// Fixture tests only (temp folders + real marker CPR files); no network,
/// release, or real music.
@MainActor
final class ArchivePluginScanRefreshTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugin-scan-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeCPR(named name: String, folder: URL, plugins: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data("header NIKO_PLUGINS: \(plugins)\nfooter".utf8).write(to: url, options: .atomic)
        return url
    }

    /// The selected song's plug-in list; the analysis owner publishes it through the view model.
    private func waitForPlugins(
        _ viewModel: ArchiveLibraryStore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> CPRPluginSummary? {
        let selectedSummary = { viewModel.page.selectedSong.flatMap { viewModel.songAnalysis.pluginSummary(for: $0) } }
        try await waitUntil("the selected song's plug-in list", on: viewModel, file: file, line: line) {
            selectedSummary() != nil
        }
        return selectedSummary()
    }

    /// Loads the plug-ins of three projects, one after the other, and returns what the model started.
    private func loadThreeProjects(
        runner: ScriptedProcessRunner
    ) async throws -> (requests: [[String]], summaries: [CPRPluginSummary]) {
        CPRPluginSummaryService.clearCache()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var selected: Song?
        let model = ArchiveSongAnalysisModel(processRunner: runner, selectedSong: { selected })
        var summaries: [CPRPluginSummary] = []
        for name in ["One", "Two", "Three"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let cpr = try makeCPR(named: "\(name).cpr", folder: folder, plugins: "Marker \(name)")
            let version = ProjectVersion(filePath: cpr, fileName: cpr.lastPathComponent, modifiedAt: Date(timeIntervalSince1970: 1_000))
            let song = Song(
                folderPath: folder, originalFolderName: name, displayTitle: name,
                projectVersions: [version], latestCPR: version
            )
            selected = song
            model.refreshPluginSummary(for: song)
            try await waitUntil("the plug-in list of \(name)", on: model) { model.pluginSummary(for: song) != nil }
            summaries.append(try XCTUnwrap(model.pluginSummary(for: song)))
        }
        return (runner.requests.map { [$0.executableURL.lastPathComponent] + $0.arguments.prefix(1) }, summaries)
    }

    private static let lookUp = ["which", "cubase-project-plugins"]
    private static let toolRun = ["env", "cubase-project-plugins"]

    func testAMissingPluginToolIsLookedUpOnceAndNeverStarted() async throws {
        let runner = ScriptedProcessRunner(output: "", exitCode: 1)
        let (requests, summaries) = try await loadThreeProjects(runner: runner)
        XCTAssertEqual(requests, [Self.lookUp])
        XCTAssertEqual(summaries.map(\.pluginNames), [["Marker One"], ["Marker Two"], ["Marker Three"]])
        XCTAssertEqual(summaries.map(\.source), ["marker", "marker", "marker"])
    }

    func testAnInstalledPluginToolIsLookedUpOnceAndRunsForEveryProject() async throws {
        let runner = ScriptedProcessRunner(output: "From Tool\n")
        let (requests, summaries) = try await loadThreeProjects(runner: runner)
        XCTAssertEqual(requests, [Self.lookUp, Self.toolRun, Self.toolRun, Self.toolRun])
        XCTAssertEqual(summaries.map(\.pluginNames), [["From Tool"], ["From Tool"], ["From Tool"]])
        XCTAssertEqual(summaries.map(\.source), ["subprocess", "subprocess", "subprocess"])
    }

    func testAnUnfinishedLookUpIsNotKeptAndTheToolStillRuns() async throws {
        let lookUps = TestEvent()
        let runner = ScriptedProcessRunner { request in
            if request.executableURL.lastPathComponent == "which" {
                lookUps.signal()
                // The first look-up cannot start, the second is killed.
                if lookUps.count == 1 { throw CocoaError(.executableLoad) }
                return ExternalProcessResult(
                    exitCode: 128 + SIGKILL, standardOutput: "", standardError: "", termination: .signaled(signal: SIGKILL)
                )
            }
            return ExternalProcessResult(exitCode: 0, standardOutput: "From Tool\n", standardError: "")
        }
        let (requests, summaries) = try await loadThreeProjects(runner: runner)
        XCTAssertEqual(requests, [Self.lookUp, Self.toolRun, Self.lookUp, Self.toolRun, Self.lookUp, Self.toolRun])
        XCTAssertEqual(summaries.map(\.pluginNames), [["From Tool"], ["From Tool"], ["From Tool"]])
    }

    func testOpenPluginsPopulatesAfterUnrelatedCPRChange() async throws {
        CPRPluginSummaryService.clearCache()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let selectedFolder = root.appendingPathComponent("Selected Song", isDirectory: true)
        let unrelatedFolder = root.appendingPathComponent("Unrelated Song", isDirectory: true)
        let selectedCPRURL = try makeCPR(named: "Selected.cpr", folder: selectedFolder, plugins: "Comp, EQ")
        let unrelatedCPRURL = try makeCPR(named: "Unrelated.cpr", folder: unrelatedFolder, plugins: "Other")

        let selectedVersion = ProjectVersion(
            filePath: selectedCPRURL,
            fileName: selectedCPRURL.lastPathComponent,
            modifiedAt: Date(timeIntervalSince1970: 1_000)
        )
        let unrelatedV1 = ProjectVersion(
            filePath: unrelatedCPRURL,
            fileName: unrelatedCPRURL.lastPathComponent,
            modifiedAt: Date(timeIntervalSince1970: 1_000)
        )
        let selected = Song(
            folderPath: selectedFolder, originalFolderName: "Selected Song", displayTitle: "Selected Song",
            projectVersions: [selectedVersion], latestCPR: selectedVersion
        )
        let unrelated = Song(
            folderPath: unrelatedFolder, originalFolderName: "Unrelated Song", displayTitle: "Unrelated Song",
            projectVersions: [unrelatedV1], latestCPR: unrelatedV1
        )

        let viewModel = ArchiveLibraryStore(context: TestToolContext.make())
        viewModel.applyCatalogEdit(.load([selected, unrelated]))
        viewModel.selectSongOnBoard(selected)
        viewModel.page.pluginsSectionExpanded = true

        // Start the selected load, then synchronously apply a catalog update
        // where only the UNRELATED song's CPR changed. The shared cancel in
        // the unrelated invalidation kills the pending selected task; the
        // fixed scan host must restart the selected summary.
        viewModel.songAnalysis.refreshPluginSummary(for: selected)

        let unrelatedV2 = ProjectVersion(
            filePath: unrelatedCPRURL,
            fileName: unrelatedCPRURL.lastPathComponent,
            modifiedAt: Date(timeIntervalSince1970: 2_000)
        )
        let updatedUnrelated = Song(
            folderPath: unrelatedFolder, originalFolderName: "Unrelated Song", displayTitle: "Unrelated Song",
            projectVersions: [unrelatedV2], latestCPR: unrelatedV2
        )
        let update = viewModel.catalog.applyFullScanResult(
            result: ScanResult(songs: [selected, updatedUnrelated], globalWarnings: [], skippedEntries: []),
            roots: [],
            collaborators: [],
            scannedAt: Date()
        )
        viewModel.applyCatalogScanUpdate(update, roots: [])

        // Section stays open and selection survives the rescan.
        XCTAssertTrue(viewModel.page.pluginsSectionExpanded)
        XCTAssertEqual(viewModel.page.selectedSong?.id, selected.id)

        let summary = try await waitForPlugins(viewModel)
        let populated = try XCTUnwrap(summary, "open plugins section never populated after catalog update")
        XCTAssertEqual(Set(populated.pluginNames), ["Comp", "EQ"])
    }

    func testCachedSelectedSummarySurvivesUnrelatedCPRChange() async throws {
        CPRPluginSummaryService.clearCache()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let selectedFolder = root.appendingPathComponent("Selected Song", isDirectory: true)
        let unrelatedFolder = root.appendingPathComponent("Unrelated Song", isDirectory: true)
        let selectedCPRURL = try makeCPR(named: "Selected.cpr", folder: selectedFolder, plugins: "Comp, EQ")
        let unrelatedCPRURL = try makeCPR(named: "Unrelated.cpr", folder: unrelatedFolder, plugins: "Other")

        let selectedVersion = ProjectVersion(
            filePath: selectedCPRURL,
            fileName: selectedCPRURL.lastPathComponent,
            modifiedAt: Date(timeIntervalSince1970: 1_000)
        )
        let unrelatedV1 = ProjectVersion(
            filePath: unrelatedCPRURL,
            fileName: unrelatedCPRURL.lastPathComponent,
            modifiedAt: Date(timeIntervalSince1970: 1_000)
        )
        let selected = Song(
            folderPath: selectedFolder, originalFolderName: "Selected Song", displayTitle: "Selected Song",
            projectVersions: [selectedVersion], latestCPR: selectedVersion
        )
        let unrelated = Song(
            folderPath: unrelatedFolder, originalFolderName: "Unrelated Song", displayTitle: "Unrelated Song",
            projectVersions: [unrelatedV1], latestCPR: unrelatedV1
        )

        let viewModel = ArchiveLibraryStore(context: TestToolContext.make())
        viewModel.applyCatalogEdit(.load([selected, unrelated]))
        viewModel.selectSongOnBoard(selected)
        viewModel.page.pluginsSectionExpanded = true
        viewModel.songAnalysis.refreshPluginSummary(for: selected)
        let first = try await waitForPlugins(viewModel)
        XCTAssertNotNil(first)

        // An unrelated CPR change must preserve the cached selected summary:
        // no nil gap, no per-keystroke reload when the cache already hits.
        let unrelatedV2 = ProjectVersion(
            filePath: unrelatedCPRURL,
            fileName: unrelatedCPRURL.lastPathComponent,
            modifiedAt: Date(timeIntervalSince1970: 2_000)
        )
        let updatedUnrelated = Song(
            folderPath: unrelatedFolder, originalFolderName: "Unrelated Song", displayTitle: "Unrelated Song",
            projectVersions: [unrelatedV2], latestCPR: unrelatedV2
        )
        let update = viewModel.catalog.applyFullScanResult(
            result: ScanResult(songs: [selected, updatedUnrelated], globalWarnings: [], skippedEntries: []),
            roots: [],
            collaborators: [],
            scannedAt: Date()
        )
        viewModel.applyCatalogScanUpdate(update, roots: [])

        XCTAssertTrue(viewModel.page.pluginsSectionExpanded)
        let cached = viewModel.page.selectedSong.flatMap { viewModel.songAnalysis.pluginSummary(for: $0) }
        XCTAssertNotNil(cached)
        XCTAssertEqual(Set(cached?.pluginNames ?? []), ["Comp", "EQ"])
    }
}
