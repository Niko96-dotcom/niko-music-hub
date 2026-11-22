import FeatureStemSeparation
import Foundation
import XCTest

final class DemucsMLXProgressParserTests: XCTestCase {

    private let parser = DemucsMLXProgressParser()

    func testTerminalOutputBecomesReadableProgress() {
        let result = parser.parse(line: "\u{001B}[32mTracks: 50%|████ | 1/2 [00:10<00:10, 0.1track/s]")
        XCTAssertEqual(result?.progress, 0.5)
        XCTAssertEqual(result?.message, "Separating stems…")
        XCTAssertNil(parser.parse(line: "Model htdemucs_6s version 4.0"))
        XCTAssertNil(parser.parse(line: "/tmp/song2026.wav"))
        XCTAssertNil(parser.parse(line: "WARNING: backend initialized"))
    }

    func testParse_progressLines() {
        let cases: [(String, Double?)] = [
            ("0%", 0.0),
            ("50%", 0.5),
            ("100%", 1.0),
            ("progress: 0.75", 0.75),
            ("separating", nil),
            ("Loading model htdemucs", nil),
            ("", nil)
        ]
        for (line, expected) in cases {
            let result = parser.parse(line: line)
            if let expected {
                XCTAssertEqual(result?.progress, expected, "For '\(line)'")
            } else {
                XCTAssertNil(result?.progress, "For '\(line)'")
            }
        }
    }

    /// The recorded demucs-mlx logs: a successful run reports 0 %, 50 % and 100 % after loading the model; the
    /// model-error run reports its model download.
    func testParse_recordedFixtures() throws {
        let cases: [(fixture: String, progress: [Double], messages: [String])] = [
            ("demucs-mlx-success", [0.0, 0.5, 1.0], ["Loading model…"]),
            ("demucs-mlx-model-error", [0.25, 0.5], ["Downloading model…"])
        ]
        for testCase in cases {
            let lines = try String(contentsOf: fixtureURL(named: testCase.fixture)).components(separatedBy: .newlines)
            let parsed = lines.compactMap { parser.parse(line: $0) }
            let progressValues = parsed.compactMap(\.progress)
            let messages = parsed.compactMap(\.message)
            for progress in testCase.progress {
                XCTAssertTrue(progressValues.contains(progress), "\(testCase.fixture): \(progress)")
            }
            for message in testCase.messages {
                XCTAssertTrue(messages.contains(message), "\(testCase.fixture): \(message)")
            }
        }
    }
}

private func fixtureURL(named name: String) throws -> URL {
    let bundle = Bundle.module
    guard let url = bundle.url(forResource: name, withExtension: "log") else {
        throw TestError("Fixture \(name).log not found in bundle")
    }
    return url
}

private struct TestError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
