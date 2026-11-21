import AppCore
import FeatureStemSeparation
import Foundation
import XCTest

final class DemucsMLXCommandBuilderTests: XCTestCase {

    private func locator(executables: Set<String>) -> HelperToolLocator {
        HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [URL(fileURLWithPath: "/fixture/bin", isDirectory: true)],
            isExecutable: { executables.contains($0) }
        )
    }

    private func builder(executables: Set<String>) -> DemucsMLXCommandBuilder {
        let fixtureLocator = locator(executables: executables)
        return DemucsMLXCommandBuilder(locator: fixtureLocator)
    }

    func testBuildRequest_usesConfiguredExecutableURL() throws {
        let executable = URL(fileURLWithPath: "/opt/homebrew/bin/demucs-mlx")
        let settings = HelperToolSettings(demucsMlx: executable)
        let request = makeRequest(preset: .fast4)

        let processRequest = try builder(executables: [executable.path]).buildRequest(backendRequest: request, settings: settings)

        XCTAssertEqual(processRequest.executableURL, executable)
    }

    func testBuildRequest_ignoresDeletedConfiguredPathAndUsesFixture() throws {
        let deleted = URL(fileURLWithPath: "/deleted/demucs-mlx")
        let fixture = URL(fileURLWithPath: "/fixture/bin/demucs-mlx")
        let settings = HelperToolSettings(demucsMlx: deleted)
        let request = makeRequest(preset: .fast4)

        let processRequest = try builder(executables: [fixture.path]).buildRequest(backendRequest: request, settings: settings)

        XCTAssertEqual(processRequest.executableURL, fixture)
    }

    func testBuildRequest_throwsWhenNothingResolves() {
        let request = makeRequest(preset: .fast4)
        XCTAssertThrowsError(
            try builder(executables: []).buildRequest(backendRequest: request, settings: HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/deleted/demucs-mlx")))
        ) { error in
            XCTAssertEqual(error as? DemucsMLXCommandBuilderError, .missingExecutable)
        }
    }

    func testBuildRequest_includesModelArgumentPerPreset() throws {
        let executable = URL(fileURLWithPath: "/usr/local/bin/demucs-mlx")
        let settings = HelperToolSettings(demucsMlx: executable)

        for preset in StemSeparationPreset.allCases {
            let request = makeRequest(preset: preset)
            let processRequest = try builder(executables: [executable.path]).buildRequest(backendRequest: request, settings: settings)
            let args = processRequest.arguments
            if let modelIndex = args.firstIndex(of: "-n") {
                XCTAssertEqual(args[modelIndex + 1], preset.demucsModelID)
            } else {
                XCTFail("Missing -n model argument for \(preset)")
            }
            XCTAssertTrue(args.contains("--prefetch-tracks"))
            XCTAssertTrue(args.contains("--write-workers"))
            XCTAssertTrue(argsContainsSequence(args, preset.demucsQualityArguments))
        }
    }

    func testBuildRequest_bestPresetUsesQualityInferenceArguments() throws {
        let executable = URL(fileURLWithPath: "/usr/local/bin/demucs-mlx")
        let settings = HelperToolSettings(demucsMlx: executable)
        let request = makeRequest(preset: .best4)

        let processRequest = try builder(executables: [executable.path]).buildRequest(backendRequest: request, settings: settings)

        XCTAssertTrue(argsContainsSequence(processRequest.arguments, ["--overlap", "0.50"]))
        XCTAssertTrue(argsContainsSequence(processRequest.arguments, ["--shifts", "2"]))
    }

    func testBuildRequest_autoDetectsKnownExecutableWhenUnconfigured() throws {
        let detectedPath = "/fixture/bin/demucs-mlx"
        let request = makeRequest(preset: .fast4)

        let processRequest = try builder(executables: [detectedPath]).buildRequest(backendRequest: request, settings: HelperToolSettings())

        XCTAssertEqual(processRequest.executableURL, URL(fileURLWithPath: detectedPath))
    }

    func testBuildRequest_passesProcessEnvironment() throws {
        let executable = URL(fileURLWithPath: "/fixture/bin/demucs-mlx")
        let settings = HelperToolSettings(demucsMlx: executable)
        let request = makeRequest(preset: .fast4)

        let processRequest = try builder(executables: [executable.path]).buildRequest(backendRequest: request, settings: settings)

        XCTAssertEqual(processRequest.environment?["PATH"]?.contains("/fixture/bin"), true)
    }

    func testBuildRequest_doesNotUseShellCommandString() throws {
        let executable = URL(fileURLWithPath: "/usr/local/bin/demucs-mlx")
        let settings = HelperToolSettings(demucsMlx: executable)
        let request = makeRequest(preset: .experimental6)

        let processRequest = try builder(executables: [executable.path]).buildRequest(backendRequest: request, settings: settings)

        // Each argument must be a discrete token; no spaces inside an argument.
        for arg in processRequest.arguments {
            XCTAssertFalse(arg.contains(" "), "Argument contains shell-unsafe space: \(arg)")
        }
        XCTAssertFalse(processRequest.arguments.contains("&&"))
        XCTAssertFalse(processRequest.arguments.contains(";"))
        XCTAssertFalse(processRequest.arguments.contains("|"))
    }

    func testBuildRequest_throwsWhenExecutableMissing() {
        let request = makeRequest(preset: .fast4)

        XCTAssertThrowsError(
            try builder(executables: []).buildRequest(backendRequest: request, settings: HelperToolSettings())
        ) { error in
            XCTAssertEqual(error as? DemucsMLXCommandBuilderError, .missingExecutable)
        }
    }
}

private func makeRequest(preset: StemSeparationPreset) -> StemSeparationBackendRequest {
    StemSeparationBackendRequest(
        inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
        outputFolderURL: URL(fileURLWithPath: "/Users/music/output"),
        preset: preset
    )
}

private func argsContainsSequence(_ arguments: [String], _ expected: [String]) -> Bool {
    guard !expected.isEmpty, expected.count <= arguments.count else { return false }
    return arguments.indices.contains { index in
        let end = index + expected.count
        guard end <= arguments.count else { return false }
        return Array(arguments[index..<end]) == expected
    }
}
