import AVFoundation
import Foundation
import NikoMusicCore

public protocol AudioConverting: Sendable {
    func convert(_ request: ConversionRequest) async throws -> ConversionResult
}

public struct NativeAudioConverter: AudioConverting, Sendable {
    private let outputFileNamer: OutputFileNamer
    private let verifier: WAVOutputVerifier
    @SendableFileManager private var fileManager: FileManager
    /// Frames read per step, and written per step when the sample rate stays. The output does not depend on it
    /// (a test compares sizes); a small size spends most of the run on calls instead of samples.
    private let framesPerBuffer: AVAudioFrameCount

    public init(
        outputFileNamer: OutputFileNamer = OutputFileNamer(),
        verifier: WAVOutputVerifier = WAVOutputVerifier(),
        fileManager: FileManager = .default,
        framesPerBuffer: AVAudioFrameCount = 65_536
    ) {
        self.outputFileNamer = outputFileNamer
        self.verifier = verifier
        _fileManager = SendableFileManager(fileManager)
        self.framesPerBuffer = framesPerBuffer
    }

    public func convert(_ request: ConversionRequest) async throws -> ConversionResult {
        guard fileManager.fileExists(atPath: request.sourceURL.path) else {
            throw AudioConversionError.sourceFileMissing(request.sourceURL)
        }

        try outputIO {
            try fileManager.createDirectory(
                at: request.outputDirectory,
                withIntermediateDirectories: true
            )
        }

        let sourceFile = try AVAudioFile(forReading: request.sourceURL)
        let channelCount = resolvedChannelCount(
            for: sourceFile.fileFormat.channelCount,
            mode: request.preset.channelMode
        )
        let expectedSpec = WAVOutputSpec(
            preset: request.preset,
            channelCount: Int(channelCount)
        )
        let finalOutputURL = outputFileNamer.plannedOutputURL(
            for: request.outputDirectory,
            sourceURL: request.sourceURL,
            preset: request.preset,
            existingFileExists: { [fileManager] in
                fileManager.fileExists(atPath: $0.path)
            }
        )
        let temporaryOutputURL = makeTemporaryOutputURL(for: finalOutputURL)

        do {
            try outputIO { try removeFileIfNeeded(at: temporaryOutputURL) }
            try writeConvertedWAV(
                sourceFile: sourceFile,
                outputURL: temporaryOutputURL,
                expectedSpec: expectedSpec
            )

            let verifiedSpec = try verifier.verify(
                url: temporaryOutputURL,
                expectedSpec: expectedSpec
            )

            guard !fileManager.fileExists(atPath: finalOutputURL.path) else {
                throw AudioConversionError.conversionFailed(
                    "Output file already exists: \(finalOutputURL.lastPathComponent)"
                )
            }

            try outputIO { try fileManager.moveItem(at: temporaryOutputURL, to: finalOutputURL) }
            return ConversionResult(
                sourceURL: request.sourceURL,
                outputURL: finalOutputURL,
                spec: verifiedSpec,
                converterPath: .native
            )
        } catch {
            try? removeFileIfNeeded(at: temporaryOutputURL)
            throw error
        }
    }

    private func writeConvertedWAV(
        sourceFile: AVAudioFile,
        outputURL: URL,
        expectedSpec: WAVOutputSpec
    ) throws {
        guard let processingFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(expectedSpec.sampleRate),
            channels: AVAudioChannelCount(expectedSpec.channelCount),
            interleaved: false
        ) else {
            throw AudioConversionError.conversionFailed("Could not build output audio format.")
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: expectedSpec.bitDepth,
            AVSampleRateKey: Double(expectedSpec.sampleRate),
            AVNumberOfChannelsKey: expectedSpec.channelCount,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let outputFile = try outputIO {
            try AVAudioFile(
                forWriting: outputURL,
                settings: outputSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        }

        guard let converter = AVAudioConverter(
            from: sourceFile.processingFormat,
            to: processingFormat
        ) else {
            throw AudioConversionError.conversionFailed("Could not create AVAudioConverter.")
        }
        // Mix channels on reduction (stereo→mono, >2ch→stereo) like FFmpeg `-ac`;
        // the default remaps and silently drops every channel past the target count.
        converter.downmix = true

        try streamConvertedAudio(
            sourceFile: sourceFile,
            outputFile: outputFile,
            outputFormat: processingFormat,
            converter: converter
        )
    }

    private func streamConvertedAudio(
        sourceFile: AVAudioFile,
        outputFile: AVAudioFile,
        outputFormat: AVAudioFormat,
        converter: AVAudioConverter
    ) throws {
        // Both buffers serve the whole file. The converter holds the input buffer only until it
        // calls the input block again (AVAudioConverterInputBlock), and only that call refills it.
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: sourceFile.processingFormat,
            frameCapacity: framesPerBuffer
        ) else {
            throw AudioConversionError.conversionFailed("Could not allocate input buffer.")
        }
        // The resampler rounds by the room in the output buffer: 11,025 Hz to 96 kHz differs in the last bit between
        // two sizes. So a run that changes the sample rate always writes in steps of 4,096 frames.
        let resamples = sourceFile.processingFormat.sampleRate != outputFormat.sampleRate
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: resamples ? 4_096 : framesPerBuffer
        ) else {
            throw AudioConversionError.conversionFailed("Could not allocate output buffer.")
        }
        let inputState = ConverterInputState()

        while true {
            // Runs synchronously inside the conversion Task; a canceled run throws here and
            // `convert` removes the partial temp WAV.
            try Task.checkCancellation()
            // A step that converts nothing must not write the last step's samples again.
            outputBuffer.frameLength = 0

            var conversionError: NSError?
            let status = converter.convert(
                to: outputBuffer,
                error: &conversionError
            ) { _, outStatus in
                guard !inputState.sourceDidFinish else {
                    outStatus.pointee = .endOfStream
                    return nil
                }

                let remainingFrames = sourceFile.length - sourceFile.framePosition
                guard remainingFrames > 0 else {
                    inputState.sourceDidFinish = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                let framesToRead = AVAudioFrameCount(
                    min(Int64(inputBuffer.frameCapacity), remainingFrames)
                )
                do {
                    try sourceFile.read(into: inputBuffer, frameCount: framesToRead)
                } catch {
                    inputState.error = error
                    inputState.sourceDidFinish = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                guard inputBuffer.frameLength > 0 else {
                    inputState.sourceDidFinish = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                outStatus.pointee = .haveData
                return inputBuffer
            }

            if let inputError = inputState.error {
                throw inputError
            }
            if let conversionError {
                throw conversionError
            }
            if outputBuffer.frameLength > 0 {
                try outputIO { try outputFile.write(from: outputBuffer) }
            }

            switch status {
            case .haveData:
                continue
            case .inputRanDry:
                if inputState.sourceDidFinish && outputBuffer.frameLength == 0 {
                    return
                }
                continue
            case .endOfStream:
                return
            case .error:
                throw AudioConversionError.conversionFailed("AVAudioConverter failed.")
            @unknown default:
                throw AudioConversionError.conversionFailed("Unknown AVAudioConverter status.")
            }
        }
    }

    private func resolvedChannelCount(
        for sourceChannelCount: AVAudioChannelCount,
        mode: AudioChannelMode
    ) -> AVAudioChannelCount {
        switch mode {
        case .preserveMonoStereo:
            return sourceChannelCount <= 1 ? 1 : 2
        case .mono:
            return 1
        case .stereo:
            return 2
        }
    }

    private func makeTemporaryOutputURL(for finalOutputURL: URL) -> URL {
        let baseName = finalOutputURL.deletingPathExtension().lastPathComponent
        let temporaryName = "\(baseName).\(UUID().uuidString).tmp.wav"
        return finalOutputURL
            .deletingLastPathComponent()
            .appendingPathComponent(temporaryName)
    }

    private func removeFileIfNeeded(at url: URL) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    private func outputIO<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw NativeOutputWriteError(underlying: error)
        }
    }
}

/// Native failed on the output side (folder, temp file, disk write, rename). FFmpeg writes to
/// the same place, so the pipeline reports `underlying` instead of falling back.
struct NativeOutputWriteError: Error {
    let underlying: Error
}

/// `@unchecked`: the converter calls its `@Sendable` input block synchronously inside `convert(to:error:withInputFrom:)`, so this state never leaves the converting thread.
private final class ConverterInputState: @unchecked Sendable {
    var sourceDidFinish = false
    var error: Error?
}
