import CoreAudio
import CoreTestSupport
import XCTest
@testable import FeatureAudioRecorder

/// The live probe tap against a fake HAL: a stuck Core Audio call must never leave the
/// app muted, and blocking lookups must never run on a Swift concurrency thread.
final class MutedSelfProcessTapTests: XCTestCase {
    func testStuckAggregateCreationDoesNotKeepTheAppMutedPastTheDeadline() async throws {
        let hal = FakeTapHAL(hang: .aggregateCreation)
        defer { hal.releaseHang() }
        let scenario = ProbeScenario()
        let tap = StopReportingProbeTap(MutedSelfProcessTap(lookupProcessObject: { 1_234 }, makeSession: hal.makeSession))
        let probe = SystemAudioCapturePermissionProbe(
            timing: SystemAudioCapturePermissionProbe.Timing(deadline: .milliseconds(300)),
            makeTap: { tap },
            makeTone: { FakeProbeTone(scenario: scenario) }
        )

        let outcome = try await scenario.run(probe, timeout: 2)

        XCTAssertEqual(outcome.verdict, .inconclusive)
        XCTAssertTrue(hal.hangPending, "the start call is still stuck")
        try await hal.muteLifted.wait("the give-up to destroy the tap")
        XCTAssertFalse(hal.muted)
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID])

        // The stuck call finishes late: it must tear down, not resurrect the tap.
        hal.releaseHang()
        try await hal.aggregateDestroyed.wait("the late start to destroy its aggregate")
        XCTAssertEqual(hal.destroyedAggregates, [FakeTapHAL.aggregateID])
        // The failed start makes the probe stop its tap; when that stop returns, the tap's
        // HAL queue has run the late start and the stop to their ends.
        try await tap.stopReturned.wait("the probe's stop of the failed tap")
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID], "destroy is idempotent")
        XCTAssertEqual(hal.createdTaps, 1)
        XCTAssertFalse(hal.muted)
        XCTAssertFalse(scenario.logged("tone.start"))
    }

    func testHungProcessLookupRunsOnTheTapQueueAndNeverCreatesALateTap() async throws {
        let hal = FakeTapHAL(hang: .none)
        let lookupGate = DispatchSemaphore(value: 0)
        let lookupThread = LookupThreadRecord()
        defer { lookupGate.signal() }
        let scenario = ProbeScenario()
        let tap = StopReportingProbeTap(MutedSelfProcessTap(
            lookupProcessObject: {
                lookupThread.record(onTapQueue: MutedSelfProcessTap.isOnTapQueue)
                lookupGate.wait()
                return 1_234
            },
            makeSession: hal.makeSession
        ))
        let probe = SystemAudioCapturePermissionProbe(
            timing: SystemAudioCapturePermissionProbe.Timing(deadline: .milliseconds(300)),
            makeTap: { tap },
            makeTone: { FakeProbeTone(scenario: scenario) }
        )

        let started = ContinuousClock.now
        let outcome = try await scenario.run(probe, timeout: 2)

        XCTAssertEqual(outcome.verdict, .inconclusive)
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
        XCTAssertEqual(lookupThread.onTapQueue, true, "the blocking lookup must not pin a cooperative thread")

        lookupGate.signal()
        // The late lookup's start fails and the probe stops the tap; when that stop returns,
        // the start has finished on the tap's HAL queue.
        try await tap.stopReturned.wait("the probe's stop after the late lookup")
        XCTAssertEqual(hal.createdTaps, 0, "a lookup that returns after the deadline must not create a tap")
        XCTAssertFalse(hal.muted)
    }

    func testStuckTeardownAfterTheToneStillLiftsTheMuteWithinTheStopDeadline() async throws {
        let scenario = ProbeScenario()
        let hal = FakeTapHAL(hang: .deviceStop, echoesTone: { scenario.toneRendering })
        defer { hal.releaseHang() }
        let tap = MutedSelfProcessTap(
            stopDeadline: .milliseconds(300),
            lookupProcessObject: { 1_234 },
            makeSession: hal.makeSession
        )
        let probe = SystemAudioCapturePermissionProbe(makeTap: { tap }, makeTone: { FakeProbeTone(scenario: scenario) })

        let outcome = try await scenario.run(probe, timeout: 3)

        XCTAssertEqual(outcome.verdict, .authorized, "the fake tap echoed the tone")
        XCTAssertTrue(scenario.logged("tone.stop"))
        try await hal.hangEntered.wait("the teardown to hang in AudioDeviceStop")
        let stopBegan = ContinuousClock.now
        try await hal.muteLifted.wait("the stop deadline to destroy the tap")
        XCTAssertFalse(hal.muted)
        XCTAssertLessThan(stopBegan.duration(to: .now), .milliseconds(800))
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID])
        XCTAssertTrue(hal.hangPending, "the stuck AudioDeviceStop is still stuck")

        // The stuck stop finishes late: the rest is torn down, the tap is not destroyed twice.
        hal.releaseHang()
        try await hal.aggregateDestroyed.wait("the late teardown to destroy the aggregate")
        XCTAssertEqual(hal.destroyedAggregates, [FakeTapHAL.aggregateID])
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID])
        XCTAssertEqual(hal.createdTaps, 1)
    }

    /// Deterministic race for the permission-probe window: releaseMute lands between
    /// aggregate creation and IOProc installation (inside readNominalSampleRate).
    /// The start must abort before any later HAL call touches the released tap or
    /// aggregate, must never start the device, and must clean the aggregate once.
    func testReleaseBetweenAggregateAndIOProcNeverUsesReleasedTap() {
        let hal = FakeTapHAL(hang: .none)
        let session = SystemAudioProcessTapSession(
            makeTapDescription: { CATapDescription(stereoMixdownOfProcesses: []) },
            hal: hal.hal
        )
        hal.setSampleRateHook { [weak session] in session?.releaseMute() }
        let metadata = MetadataFlag()
        let callbacks = RecorderBackendCallbacks(
            onPCM: { _, _, _, _ in true },
            onStructuralNoData: { _ in },
            onMetadata: { _ in metadata.set() },
            onRouteChange: {},
            onFailure: { _ in }
        )

        XCTAssertThrowsError(try session.startSynchronously(generation: 7, callbacks: callbacks)) { error in
            XCTAssertEqual(error as? RecorderError, RecorderError.apiError("Tap released while starting"))
        }
        XCTAssertFalse(hal.muted, "the probe must not leave the app muted")
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID], "tap destroyed exactly once")
        XCTAssertEqual(hal.destroyedAggregates, [FakeTapHAL.aggregateID], "aggregate cleaned exactly once")
        XCTAssertTrue(hal.ioProcCalls.isEmpty, "no IOProc install may use a released tap")
        XCTAssertTrue(hal.startCalls.isEmpty, "device must never start on a destroyed tap")
        XCTAssertEqual(hal.sampleRateCalls, [FakeTapHAL.aggregateID])
        XCTAssertEqual(hal.tapFormatCalls, [FakeTapHAL.tapID])
        XCTAssertFalse(metadata.value, "no metadata after release")
        XCTAssertEqual(hal.createdTaps, 1)
    }

    /// Later transition: releaseMute lands between IOProc installation and device
    /// start (inside createIOProc). The late return must still observe the release
    /// and tear down without starting the device.
    func testReleaseBetweenIOProcAndStartNeverStartsDevice() {
        let hal = FakeTapHAL(hang: .none)
        let session = SystemAudioProcessTapSession(
            makeTapDescription: { CATapDescription(stereoMixdownOfProcesses: []) },
            hal: hal.hal
        )
        hal.setCreateIOProcHook { [weak session] in session?.releaseMute() }
        let metadata = MetadataFlag()
        let callbacks = RecorderBackendCallbacks(
            onPCM: { _, _, _, _ in true },
            onStructuralNoData: { _ in },
            onMetadata: { _ in metadata.set() },
            onRouteChange: {},
            onFailure: { _ in }
        )

        XCTAssertThrowsError(try session.startSynchronously(generation: 7, callbacks: callbacks)) { error in
            XCTAssertEqual(error as? RecorderError, RecorderError.apiError("Tap released while starting"))
        }
        XCTAssertFalse(hal.muted, "the probe must not leave the app muted")
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID], "tap destroyed exactly once")
        XCTAssertEqual(hal.destroyedAggregates, [FakeTapHAL.aggregateID], "aggregate cleaned exactly once")
        XCTAssertEqual(hal.ioProcCalls, [FakeTapHAL.aggregateID], "the in-flight IOProc call is allowed")
        XCTAssertTrue(hal.startCalls.isEmpty, "device must never start after release")
        XCTAssertEqual(hal.createdTaps, 1)
    }
}

/// The probe's tap, passed through, with one event: `stopReturned` signals when the probe's
/// `stop()` returns. The probe stops a tap only after its start returned or threw.
private final class StopReportingProbeTap: SystemAudioCaptureProbeTap {
    let stopReturned = TestEvent()
    private let base: MutedSelfProcessTap

    init(_ base: MutedSelfProcessTap) { self.base = base }

    func start(onEvent: @escaping @Sendable (SystemAudioCaptureProbeTapEvent) -> Void) async throws {
        try await base.start(onEvent: onEvent)
    }

    func stop() async {
        await base.stop()
        stopReturned.signal()
    }

    func abandon() { base.abandon() }
}

private final class LookupThreadRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    var onTapQueue: Bool? { lock.withLock { value } }
    func record(onTapQueue: Bool) { lock.withLock { value = onTapQueue } }
}

private final class MetadataFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = false
    var value: Bool { lock.withLock { delivered } }
    func set() { lock.withLock { delivered = true } }
}

/// Stands in for the HAL objects of one tap graph. Creating the process tap mutes the
/// app, exactly like `CATapMuteBehavior.muted`; destroying it un-mutes. A started device
/// delivers 10 ms float buffers that carry the tone whenever `echoesTone` says it plays.
/// Like the real aggregate, the output device's own input streams (an audio interface's
/// mics) come first in every IO buffer list and the tap's stereo stream comes last.
final class FakeTapHAL: @unchecked Sendable {
    enum Hang { case none, aggregateCreation, deviceStop }

    static let tapID = AudioObjectID(0x7FFF_FF10)
    static let aggregateID = AudioObjectID(0x7FFF_FF11)
    private static let outputDeviceID = AudioObjectID(0x7FFF_FF12)
    private static let fakeIOProc: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in noErr }

    private let lock = NSLock()
    private let hang: Hang
    private let echoesTone: @Sendable () -> Bool
    private let outputDeviceInputChannels: [UInt32]
    private let interfaceInputIsLive: Bool
    private let aggregateInputChannelsOverride: [UInt32]?
    private let hangGate = DispatchSemaphore(value: 0)
    private var released = false
    private var tapCreates = 0
    private var tapDestroys: [AudioObjectID] = []
    private var aggregateDestroys: [AudioObjectID] = []
    private var pending = false
    private var isMuted = false
    private var ioBlock: AudioDeviceIOBlock?
    private var ioQueue: DispatchQueue?
    private var delivery: Task<Void, Never>?
    private var tapFormatCallIDs: [AudioObjectID] = []
    private var sampleRateCallIDs: [AudioObjectID] = []
    private var ioProcCallIDs: [AudioObjectID] = []
    private var startCallIDs: [AudioObjectID] = []
    private var sampleRateHook: (() -> Void)?
    private var ioProcHook: (() -> Void)?

    /// Destroying the process tap lifted the app's mute.
    let muteLifted = TestEvent()
    let aggregateDestroyed = TestEvent()
    /// A configured hang began; `releaseHang()` ends it.
    let hangEntered = TestEvent()

    /// `outputDeviceInputChannels`: the output device's input streams (a UAD2 has one
    /// 10-channel stream). `interfaceInputIsLive` fills them with nonzero "mic" signal.
    /// `aggregateInputChannels` overrides the aggregate's reported input streams.
    init(
        hang: Hang,
        echoesTone: @escaping @Sendable () -> Bool = { false },
        outputDeviceInputChannels: [UInt32] = [],
        interfaceInputIsLive: Bool = false,
        aggregateInputChannels: [UInt32]? = nil
    ) {
        self.hang = hang
        self.echoesTone = echoesTone
        self.outputDeviceInputChannels = outputDeviceInputChannels
        self.interfaceInputIsLive = interfaceInputIsLive
        self.aggregateInputChannelsOverride = aggregateInputChannels
    }

    private var aggregateInputChannels: [UInt32] {
        aggregateInputChannelsOverride ?? outputDeviceInputChannels + [2]
    }

    var muted: Bool { lock.withLock { isMuted } }
    var createdTaps: Int { lock.withLock { tapCreates } }
    var destroyedTaps: [AudioObjectID] { lock.withLock { tapDestroys } }
    var destroyedAggregates: [AudioObjectID] { lock.withLock { aggregateDestroys } }
    var hangPending: Bool { lock.withLock { pending } }
    var tapFormatCalls: [AudioObjectID] { lock.withLock { tapFormatCallIDs } }
    var sampleRateCalls: [AudioObjectID] { lock.withLock { sampleRateCallIDs } }
    var ioProcCalls: [AudioObjectID] { lock.withLock { ioProcCallIDs } }
    var startCalls: [AudioObjectID] { lock.withLock { startCallIDs } }

    /// Invoked synchronously on the starting thread inside readNominalSampleRate,
    /// after the call is recorded: deterministic release between aggregate creation
    /// and IOProc installation.
    func setSampleRateHook(_ hook: (() -> Void)?) {
        lock.withLock { sampleRateHook = hook }
    }

    /// Invoked synchronously on the starting thread inside createIOProc, after the
    /// call is recorded: deterministic release between IOProc installation and start.
    func setCreateIOProcHook(_ hook: (() -> Void)?) {
        lock.withLock { ioProcHook = hook }
    }

    func releaseHang() {
        let signal = lock.withLock { () -> Bool in
            defer { released = true }
            return !released
        }
        if signal { hangGate.signal() }
    }

    private func hangIfConfigured(_ point: Hang) {
        guard hang == point else { return }
        lock.withLock { pending = true }
        hangEntered.signal()
        hangGate.wait()
        lock.withLock { pending = false }
    }

    var makeSession: @Sendable (AudioObjectID) -> SystemAudioProcessTapSession {
        let hal = self.hal
        return { _ in
            SystemAudioProcessTapSession(
                makeTapDescription: { CATapDescription(stereoMixdownOfProcesses: []) },
                hal: hal
            )
        }
    }

    private func startDelivering() {
        let task = Task.detached { [self] in
            let frames = 480
            let streams = aggregateInputChannels
            let storage = streams.map { UnsafeMutablePointer<Float>.allocate(capacity: frames * Int($0)) }
            let list = AudioBufferList.allocate(maximumBuffers: max(1, streams.count))
            let output = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
            let time = UnsafeMutablePointer<AudioTimeStamp>.allocate(capacity: 1)
            defer {
                storage.forEach { $0.deallocate() }
                free(list.unsafeMutablePointer)
                output.deallocate()
                time.deallocate()
            }
            time.initialize(to: AudioTimeStamp())
            output.initialize(to: AudioBufferList())
            let tapIndex = streams.count - 1
            while !Task.isCancelled {
                guard let (block, queue) = lock.withLock({ ioBlock.map { ($0, ioQueue!) } }) else { return }
                list.count = streams.count
                for (index, channels) in streams.enumerated() {
                    let count = frames * Int(channels)
                    let value: Float = index == tapIndex
                        ? (echoesTone() ? 0.001 : 0)
                        : (interfaceInputIsLive ? 0.25 : 0)
                    storage[index].update(repeating: value, count: count)
                    list[index] = AudioBuffer(
                        mNumberChannels: channels,
                        mDataByteSize: UInt32(count * MemoryLayout<Float>.size),
                        mData: storage[index]
                    )
                }
                queue.sync { block(time, list.unsafePointer, time, output, time) }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        lock.withLock { delivery = task }
    }

    var hal: SystemAudioTapHAL {
        SystemAudioTapHAL(
            createProcessTap: { [self] _ in
                lock.withLock {
                    tapCreates += 1
                    isMuted = true
                }
                return (noErr, Self.tapID)
            },
            destroyProcessTap: { [self] id in
                lock.withLock {
                    tapDestroys.append(id)
                    if id == Self.tapID { isMuted = false }
                }
                if id == Self.tapID { muteLifted.signal() }
            },
            readDefaultSystemOutputDevice: { (Self.outputDeviceID, "fake-output") },
            createAggregateDevice: { [self] _ in
                hangIfConfigured(.aggregateCreation)
                return (noErr, Self.aggregateID)
            },
            destroyAggregateDevice: { [self] id in
                lock.withLock { aggregateDestroys.append(id) }
                aggregateDestroyed.signal()
            },
            readTapFormat: { [self] tapID in
                lock.withLock { tapFormatCallIDs.append(tapID) }
                var format = AudioStreamBasicDescription()
                format.mSampleRate = 48_000
                format.mFormatID = kAudioFormatLinearPCM
                format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                format.mBytesPerPacket = 8
                format.mFramesPerPacket = 1
                format.mBytesPerFrame = 8
                format.mChannelsPerFrame = 2
                format.mBitsPerChannel = 32
                return (noErr, format)
            },
            readNominalSampleRate: { [self] deviceID in
                lock.withLock { sampleRateCallIDs.append(deviceID) }
                let hook = lock.withLock { sampleRateHook }
                hook?()
                return (noErr, 48_000)
            },
            readInputStreamChannels: { [self] deviceID in
                switch deviceID {
                case Self.aggregateID: (noErr, aggregateInputChannels)
                case Self.outputDeviceID: (noErr, outputDeviceInputChannels)
                default: (kAudioHardwareBadObjectError, [])
                }
            },
            createIOProc: { [self] deviceID, queue, block in
                lock.withLock { ioProcCallIDs.append(deviceID) }
                let hook = lock.withLock { ioProcHook }
                hook?()
                lock.withLock {
                    ioBlock = block
                    ioQueue = queue
                }
                return (noErr, Self.fakeIOProc)
            },
            destroyIOProc: { [self] _, _ in
                lock.withLock { ioBlock = nil }
            },
            startDevice: { [self] deviceID, _ in
                lock.withLock { startCallIDs.append(deviceID) }
                startDelivering()
                return noErr
            },
            stopDevice: { [self] _, _ in
                lock.withLock { delivery }?.cancel()
                hangIfConfigured(.deviceStop)
            },
            addPropertyListener: { _, _, _, _ in noErr },
            removePropertyListener: { _, _, _, _ in }
        )
    }
}
