import NikoMusicHubKit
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
