import AVFAudio
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Replaceable ScreenCaptureKit audio-only backend used after Core Audio cannot become healthy.
/// `@unchecked`: every `var` is read and written only under `lock`, also the reads on `sampleQueue`.
final class ScreenCaptureKitAudioSession: NSObject, @unchecked Sendable, RecorderCaptureBackend {
    let identity = RecorderCaptureBackendIdentity.screenCaptureKit

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "NikoMusicHub.ScreenCaptureKitAudioSession.samples", qos: .userInitiated)
    private var stream: SCStream?
    private var callbacks: RecorderBackendCallbacks?
    private var generation = 0
    private var running = false
    private var stopping = false
    /// Set by any stop(), even one that finds no stream yet. Each session is single-use,
    /// so a stop that lands during the content lookup still keeps the stream from starting.
    private var cancelled = false

    func start(generation: Int, callbacks: RecorderBackendCallbacks) async throws {
        do {
            try await startCapture(generation: generation, callbacks: callbacks)
        } catch let error as RecorderError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Self.isCapturePermissionFailure(error) { throw RecorderError.permissionDenied }
            throw error
        }
    }

    /// ScreenCaptureKit reports a refused Screen & System Audio Recording grant as
    /// `SCStreamError.userDeclined`. Any other ScreenCaptureKit failure counts as a
    /// permission failure only when the public preflight also says access is missing;
    /// the preflight never gates a start, so a stale answer cannot block a working capture.
    static func isCapturePermissionFailure(
        _ error: any Error,
        screenCaptureAccessGranted: () -> Bool = { CGPreflightScreenCaptureAccess() }
    ) -> Bool {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           nsError.code == SCStreamError.Code.userDeclined.rawValue {
            return true
        }
        return !screenCaptureAccessGranted()
    }

    private func startCapture(generation: Int, callbacks: RecorderBackendCallbacks) async throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        let content = try await SCShareableContent.current
        guard let display = content.displays.first else {
            throw RecorderError.apiError("ScreenCaptureKit found no display to anchor system-audio capture")
        }

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        configuration.width = 2
        configuration.height = 2
        configuration.showsCursor = false
        configuration.queueDepth = 2
        configuration.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)

        let activeStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try activeStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        let published = lock.withLock { () -> Bool in
            guard !cancelled else { return false }
            self.generation = generation
            self.callbacks = callbacks
            stream = activeStream
            running = true
            stopping = false
            return true
        }
        guard published else {
            try? activeStream.removeStreamOutput(self, type: .audio)
            throw CancellationError()
        }
        do {
            try await activeStream.startCapture()
        } catch {
            lock.withLock {
                running = false
                stream = nil
                self.callbacks = nil
            }
            try? activeStream.removeStreamOutput(self, type: .audio)
            throw error
        }
        // A stop() that ran while startCapture() was pending may have raced the start;
        // stop the stream again so it cannot keep capturing after the cancel.
        if lock.withLock({ cancelled }) {
            try? await activeStream.stopCapture()
            try? activeStream.removeStreamOutput(self, type: .audio)
            throw CancellationError()
        }
    }

    func stop() async {
        let activeStream = lock.withLock { () -> SCStream? in
            cancelled = true
            guard !stopping else { return nil }
            stopping = true
            running = false
            let value = stream
            stream = nil
            callbacks = nil
            return value
        }
        guard let activeStream else { return }
        try? await activeStream.stopCapture()
        try? activeStream.removeStreamOutput(self, type: .audio)
        lock.withLock { stopping = false }
    }

    private func handle(_ sampleBuffer: CMSampleBuffer) {
        let snapshot = lock.withLock { () -> (Bool, Int, RecorderBackendCallbacks?) in
            (running, generation, callbacks)
        }
        guard snapshot.0, let callbacks = snapshot.2 else { return }
        let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard sampleCount > 0,
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
        else {
            callbacks.onStructuralNoData(snapshot.1)
            return
        }
        let asbd = asbdPointer.pointee
        guard let sourceFormat = AVAudioFormat(streamDescription: asbd) else {
            callbacks.onStructuralNoData(snapshot.1)
            return
        }

        // Configuration requests stereo, so storage for an AudioBufferList plus one extra
        // AudioBuffer covers both interleaved (1) and noninterleaved (2) layouts.
        let allocationSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: allocationSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        let audioBufferList = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retainedBlockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: audioBufferList,
            bufferListSize: allocationSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &retainedBlockBuffer
        )
        guard status == noErr,
              let layoutFrames = RecorderPCMBufferLayout.frameCount(
                  bufferList: UnsafePointer(audioBufferList),
                  streamDescription: asbd
              ),
              let pcm = AVAudioPCMBuffer(
                  pcmFormat: sourceFormat,
                  bufferListNoCopy: UnsafePointer(audioBufferList),
                  deallocator: nil
              )
        else {
            callbacks.onStructuralNoData(snapshot.1)
            return
        }
        pcm.frameLength = min(AVAudioFrameCount(sampleCount), min(layoutFrames, pcm.frameCapacity))
        let bytes = RecorderPCMBufferLayout.usableByteCount(bufferList: UnsafePointer(audioBufferList))
        guard pcm.frameLength > 0, bytes > 0 else {
            callbacks.onStructuralNoData(snapshot.1)
            return
        }
        // Retains borrowed audio storage through the synchronous write.
        withExtendedLifetime(retainedBlockBuffer) {
            callbacks.onMetadata(RecorderBackendMetadata(
                outputDeviceUID: "screen-capture-kit",
                sourceSampleRate: sourceFormat.sampleRate,
                sourceChannelCount: Int(sourceFormat.channelCount)
            ))
            _ = callbacks.onPCM(snapshot.1, sourceFormat, pcm, bytes)
        }
    }
}

extension ScreenCaptureKitAudioSession: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        handle(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let callback = lock.withLock { () -> RecorderBackendCallbacks? in
            guard running, !stopping else { return nil }
            running = false
            return callbacks
        }
        callback?.onFailure("screen-capture-kit stopped: \(error.localizedDescription)")
    }
}

private extension AVAudioFormat {
    convenience init?(streamDescription: AudioStreamBasicDescription) {
        var description = streamDescription
        self.init(streamDescription: &description)
    }
}
