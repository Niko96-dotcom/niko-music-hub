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

    func testParse_successFixture() throws {
        let url = try fixtureURL(named: "demucs-mlx-success")
        let lines = try String(contentsOf: url).components(separatedBy: .newlines)
        var progressValues: [Double] = []
        var messages: [String] = []
        for line in lines {
            if let parsed = parser.parse(line: line) {
                if let progress = parsed.progress {
                    progressValues.append(progress)
                }
                if let message = parsed.message {
                    messages.append(message)
                }
            }
        }
        XCTAssertTrue(progressValues.contains(0.0))
        XCTAssertTrue(progressValues.contains(0.5))
        XCTAssertTrue(progressValues.contains(1.0))
        XCTAssertTrue(messages.contains("Loading model…"))
    }

    func testParse_modelErrorFixture_capturesDownloadProgress() throws {
        let url = try fixtureURL(named: "demucs-mlx-model-error")
        let lines = try String(contentsOf: url).components(separatedBy: .newlines)
        var progressValues: [Double] = []
        var messages: [String] = []
        for line in lines {
            if let parsed = parser.parse(line: line) {
                if let progress = parsed.progress {
                    progressValues.append(progress)
                }
                if let message = parsed.message {
                    messages.append(message)
                }
            }
        }
        XCTAssertTrue(messages.contains("Downloading model…"))
        XCTAssertTrue(progressValues.contains(0.25))
        XCTAssertTrue(progressValues.contains(0.5))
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
