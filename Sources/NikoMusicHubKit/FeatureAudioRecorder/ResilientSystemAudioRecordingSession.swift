import AVFAudio
import Foundation

struct RecorderBackendCallbacks: Sendable {
    // AVAudio buffers are borrowed only during onPCM. Backends invoke it synchronously and
    // RecorderPCMWriterPipeline finishes conversion/write before the storage is released.
    let onPCM: @Sendable (Int, AVAudioFormat, AVAudioPCMBuffer, Int64) -> Bool
    let onStructuralNoData: @Sendable (Int) -> Void
    let onMetadata: @Sendable (RecorderBackendMetadata) -> Void
    let onRouteChange: @Sendable () -> Void
}

/// One replaceable capture graph: `SystemAudioProcessTapSession` in the app, a fake in tests.
protocol RecorderCaptureBackend: AnyObject, Sendable {
    func start(generation: Int, callbacks: RecorderBackendCallbacks) async throws
    func stop() async
}

struct RecorderRecoveryConfiguration: Sendable {
    var startupTimeout: Duration = .milliseconds(1_250)
    var routeDebounce: Duration = .milliseconds(250)
}

/// Records one take through a Core Audio process tap and rebuilds the tap after an output
/// route change. The pipeline (and its one WAV writer) lives for the whole take; every tap
/// graph gets a new generation, and the pipeline writes PCM only from the current one.
/// PCM never crosses the actor: backend callbacks write synchronously through the pipeline
/// and only lifecycle events hop onto the actor.
actor ResilientSystemAudioRecordingSession: SystemAudioRecordingSession {
    private enum State { case idle, starting, running, rebuilding, stopping, completed, failed }

    private let configuration: RecorderRecoveryConfiguration
    private let makeBackend: @Sendable () -> any RecorderCaptureBackend
    private let writerFactory: RecorderPCMWriterFactory
    private var state = State.idle
    private var pipeline: RecorderPCMWriterPipeline?
    private var diagnostics: RecorderSessionDiagnostics?
    private var backend: (any RecorderCaptureBackend)?
    private var generation = 0
    private var readinessGate: RecorderReadinessGate?
    private var routeRecoveryTask: Task<Void, Never>?
    private var captureStop: Task<Void, Never>?
    private var failureReasons: [String] = []
    private var cancelled = false
    private var onEnded: (@Sendable () -> Void)?

    init(
        configuration: RecorderRecoveryConfiguration = RecorderRecoveryConfiguration(),
        makeBackend: @escaping @Sendable () -> any RecorderCaptureBackend = { SystemAudioProcessTapSession() },
        writerFactory: @escaping RecorderPCMWriterFactory = wavRecorderWriterFactory
    ) {
        self.configuration = configuration
        self.makeBackend = makeBackend
        self.writerFactory = writerFactory
    }

    func start(
        outputURL: URL,
        preset: AudioPreset,
        maxDuration: TimeInterval?,
        onLevel: @escaping @Sendable (RecorderAudioLevel) -> Void,
        onEnded: @escaping @Sendable () -> Void
    ) async throws {
        guard state == .idle else { throw RecorderError.apiError("Recording session already active") }
        let newDiagnostics = RecorderSessionDiagnostics()
        let newPipeline = try RecorderPCMWriterPipeline(
            outputURL: outputURL,
            preset: preset,
            diagnostics: newDiagnostics,
            makeWriter: writerFactory,
            onLevel: onLevel,
            onWriteError: { [weak self] _ in
                Task { await self?.writeFailed() }
            }
        )
        diagnostics = newDiagnostics
        pipeline = newPipeline
        self.onEnded = onEnded
        cancelled = false
        failureReasons = []

        if await startTapWithRetry(pipeline: newPipeline, diagnostics: newDiagnostics) { return }
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
        // A failed write is a disk problem, not a capture problem: end with the write error.
        if let failure = newPipeline.writeFailure {
            state = .failed
            throw failure
        }
        state = .failed
        newPipeline.abort()
        throw terminalNoAudioError(diagnostics: newDiagnostics.snapshot())
    }

    func cancelStart() async {
        await tearDownCapture()
        pipeline?.abort()
    }

    func stop() async throws -> RecorderResult {
        guard let pipeline else { throw RecorderError.apiError("No active recording") }
        await tearDownCapture()
        readinessGate = nil
        onEnded = nil
        // A tap delivers exact zeros both when macOS withholds system audio and when nothing
        // played, so silence only adds the "check permission" note; the take is always kept.
        let silent = pipeline.containsOnlyDigitalSilence
        do {
            let result = try pipeline.finalize()
            state = .completed
            return silent ? result.markingDigitalSilence() : result
        } catch {
            state = .failed
            throw error
        }
    }

    /// Stops the current graph for good. `cancelled` and the new generation make every
    /// start or rebuild that is still in flight return without starting another graph,
    /// and the pipeline drops every buffer that arrives after this point. The tap is
    /// taken before the await, so a start still pending on it leaves its stop to this
    /// teardown; the tap's own stop latch keeps that start from capturing. The stop runs
    /// in `captureStop`, so a second Stop or Cancel that finds no tap to take still waits
    /// until the device of the first one is gone.
    private func tearDownCapture() async {
        cancelled = true
        state = .stopping
        generation += 1
        pipeline?.activate(generation: generation)
        readinessGate?.resolve(false)
        routeRecoveryTask?.cancel()
        routeRecoveryTask = nil
        if let current = backend {
            backend = nil
            let earlier = captureStop
            captureStop = Task {
                await earlier?.value
                await current.stop()
            }
        }
        await captureStop?.value
    }

    /// False once a stop, a cancel or a newer graph replaced the tap of `tapGeneration`.
    private func isCurrent(_ tapGeneration: Int) -> Bool {
        !cancelled && generation == tapGeneration
    }

    /// Stops a tap this attempt does not keep. A tap that `tearDownCapture` already took
    /// is stopped there. `backend` stays set during the await, so a teardown that runs
    /// meanwhile also waits for this tap to be gone.
    private func discard(_ tap: any RecorderCaptureBackend) async {
        guard backend === tap else { return }
        await tap.stop()
        if backend === tap { backend = nil }
    }

    /// A second, fresh tap graph often starts where the first one stalled (a device that
    /// is still waking up after a route change, for example).
    private func startTapWithRetry(
        pipeline: RecorderPCMWriterPipeline,
        diagnostics: RecorderSessionDiagnostics
    ) async -> Bool {
        for attempt in 1...2 {
            if attempt > 1 { diagnostics.recordCoreAudioRebuild() }
            if await startTap(pipeline: pipeline, diagnostics: diagnostics) { return true }
            if cancelled || Task.isCancelled || pipeline.writeFailure != nil { return false }
        }
        return false
    }

    /// Starts one tap graph and returns once its first buffer was written.
    private func startTap(
        pipeline: RecorderPCMWriterPipeline,
        diagnostics: RecorderSessionDiagnostics
    ) async -> Bool {
        // A write that failed during a rebuild's teardown is caught here, not after a timeout.
        guard pipeline.writeFailure == nil, !cancelled else { return false }
        state = .starting
        generation += 1
        let tapGeneration = generation
        let gate = RecorderReadinessGate()
        readinessGate = gate
        let tap = makeBackend()
        backend = tap
        pipeline.activate(generation: tapGeneration)
        diagnostics.recordStartAttempt()
        let callbacks = makeCallbacks(
            generation: tapGeneration,
            gate: gate,
            pipeline: pipeline,
            diagnostics: diagnostics
        )
        do {
            try await tap.start(generation: tapGeneration, callbacks: callbacks)
        } catch {
            if isCurrent(tapGeneration) {
                failureReasons.append("Core Audio start: \(error.localizedDescription)")
            }
            await discard(tap)
            return false
        }
        // Stop or Cancel can land while the start is pending: never accept that tap.
        guard isCurrent(tapGeneration) else {
            await discard(tap)
            return false
        }
        let ready = await gate.wait(timeout: configuration.startupTimeout)
        // The first buffer can open the gate just before a stop; the stop wins.
        guard isCurrent(tapGeneration) else {
            await discard(tap)
            return false
        }
        // A write can fail after the first buffer opened the gate but before this resumes;
        // its writeFailed hop then saw a starting state, so check the pipeline itself.
        if ready, pipeline.writeFailure == nil {
            state = .running
            return true
        }
        if pipeline.writeFailure == nil {
            diagnostics.recordStartupTimeout()
            failureReasons.append("Core Audio readiness timeout")
        }
        await discard(tap)
        return false
    }

    private nonisolated func makeCallbacks(
        generation: Int,
        gate: RecorderReadinessGate,
        pipeline: RecorderPCMWriterPipeline,
        diagnostics: RecorderSessionDiagnostics
    ) -> RecorderBackendCallbacks {
        RecorderBackendCallbacks(
            onPCM: { callbackGeneration, format, buffer, bytes in
                // The pipeline drops a stale generation's buffer, so it never opens the gate.
                let wrote = pipeline.accept(
                    generation: callbackGeneration,
                    sourceFormat: format,
                    buffer: buffer,
                    inputByteCount: bytes
                )
                if wrote { gate.resolve(true) }
                return wrote
            },
            onStructuralNoData: { callbackGeneration in
                guard callbackGeneration == generation else { return }
                diagnostics.recordStructuralNoData()
            },
            onMetadata: { diagnostics.recordMetadata($0) },
            onRouteChange: { [weak self] in
                Task { await self?.scheduleRouteRecovery() }
            }
        )
    }

    private func scheduleRouteRecovery() {
        guard state == .running, routeRecoveryTask == nil else { return }
        diagnostics?.recordRouteChange()
        let delay = configuration.routeDebounce
        routeRecoveryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.rebuildAfterRouteChange()
        }
    }

    /// ENG-11: the pipeline already closed the take on its first failed write. End the
    /// level stream now so the user sees the error instead of recording into nothing;
    /// the follow-up `stop()` tears the tap down and throws the cached write error.
    /// During a (re)start the gate is released and the start path reports the failure.
    private func writeFailed() {
        switch state {
        case .running:
            state = .failed
            routeRecoveryTask?.cancel()
            routeRecoveryTask = nil
            onEnded?()
        case .starting, .rebuilding:
            readinessGate?.resolve(false)
        case .idle, .stopping, .completed, .failed:
            break
        }
    }

    private func rebuildAfterRouteChange() async {
        routeRecoveryTask = nil
        guard state == .running, !cancelled, let pipeline, let diagnostics else { return }
        state = .rebuilding
        diagnostics.recordCoreAudioRebuild()
        generation += 1
        pipeline.activate(generation: generation) // Reject the old graph's callbacks before teardown.
        await backend?.stop()
        backend = nil
        // stop() can run to completion during the teardown; never start a new graph after it.
        guard !cancelled, state == .rebuilding else { return }

        if await startTapWithRetry(pipeline: pipeline, diagnostics: diagnostics) { return }
        guard !cancelled else { return }
        // No new graph: end the take. Audio already on disk is kept and returned by stop().
        state = .failed
        if pipeline.writeFailure == nil {
            pipeline.endAfterCaptureLoss(error: terminalNoAudioError(diagnostics: diagnostics.snapshot()))
        }
        onEnded?()
    }

    private func terminalNoAudioError(diagnostics: RecorderDiagnostics) -> RecorderError {
        .noAudioCaptured(
            "macOS did not deliver system audio to the recorder. "
                + "Start audio playback and try again. If it keeps happening, allow Niko Music Hub in System Settings → Privacy & Security → Screen & System Audio Recording. Attempts: \(failureReasons.joined(separator: "; ")). "
                + "Diagnostics: \(diagnostics.summary)."
        )
    }
}

final class RecorderReadinessGate: @unchecked Sendable {
    // One lock owns the one-shot continuation and timeout task. resolve is idempotent, so
    // PCM readiness, timeout, cancellation, and backend teardown can race safely.
    private let lock = NSLock()
    private var result: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?

    func wait(timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            self.continuation = continuation
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resolve(false)
            }
            lock.unlock()
        }
    }

    func resolve(_ value: Bool) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = value
        timeoutTask?.cancel()
        timeoutTask = nil
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
