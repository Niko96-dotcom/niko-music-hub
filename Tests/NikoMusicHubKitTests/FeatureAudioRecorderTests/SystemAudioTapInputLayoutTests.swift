import AVFAudio
import AudioToolbox
import CoreAudio
import CoreTestSupport
import XCTest
@testable import NikoMusicHubKit

/// The private aggregate carries the output device's own input streams (an audio
/// interface's mics) ahead of the tap. On a Universal Audio Thunderbolt the IO proc sees
/// `[10-ch interface input, 2-ch tap]`; wrapping that whole list in the tap's stereo
/// format failed every callback, so Core Audio capture never produced PCM. Only the tap's
/// buffers may reach the pipeline.
final class SystemAudioTapInputLayoutTests: XCTestCase {
    private let frames = 480

    // MARK: Layout resolution

    func testInterfaceInputThenTapSelectsTheTapStream() throws {
        let layout = try SystemAudioTapInputLayout.resolve(
            aggregateInputChannels: [10, 2],
            outputDeviceInputChannels: [10],
            tapFormat: tapFormat(interleaved: true)
        )
        XCTAssertEqual(layout, SystemAudioTapInputLayout(totalBufferCount: 2, tapBuffers: 1..<2))
    }

    func testTapOnlyLayoutSelectsTheOnlyBuffer() throws {
        let layout = try SystemAudioTapInputLayout.resolve(
            aggregateInputChannels: [2],
            outputDeviceInputChannels: [],
            tapFormat: tapFormat(interleaved: true)
        )
        XCTAssertEqual(layout, SystemAudioTapInputLayout(totalBufferCount: 1, tapBuffers: 0..<1))
    }

    func testDeinterleavedTapAfterInterfaceInputSelectsBothTapBuffers() throws {
        let layout = try SystemAudioTapInputLayout.resolve(
            aggregateInputChannels: [10, 1, 1],
            outputDeviceInputChannels: [10],
            tapFormat: tapFormat(interleaved: false)
        )
        XCTAssertEqual(layout, SystemAudioTapInputLayout(totalBufferCount: 3, tapBuffers: 1..<3))
    }

    func testUnrecognizedLayoutsFailWithADiagnosticInsteadOfGuessing() {
        let cases: [(aggregate: [UInt32], device: [UInt32], interleaved: Bool)] = [
            ([2, 10], [10], true),   // tap first: not the documented composition
            ([10], [10], true),      // tap stream missing
            ([10, 2, 2], [10], true), // an extra stream nobody accounts for
            ([8, 2], [10], true),    // interface prefix does not match the device
            ([10, 2], [10], false),  // tap shape does not match its format
            ([], [], true)
        ]
        for (aggregate, device, interleaved) in cases {
            XCTAssertThrowsError(try SystemAudioTapInputLayout.resolve(
                aggregateInputChannels: aggregate,
                outputDeviceInputChannels: device,
                tapFormat: tapFormat(interleaved: interleaved)
            ), "\(aggregate) / \(device)") { error in
                guard case .apiError(let message) = error as? RecorderError else {
                    return XCTFail("expected RecorderError.apiError, got \(error)")
                }
                XCTAssertTrue(message.contains("stream layout"), message)
                XCTAssertTrue(message.contains("\(aggregate)"), "the diagnostic names the aggregate layout: \(message)")
            }
        }
    }

    // MARK: Buffer selection

    func testSelectorHandsOnlyTheTapBufferWithItsFrameCount() throws {
        let format = tapFormat(interleaved: true)
        let layout = try SystemAudioTapInputLayout.resolve(
            aggregateInputChannels: [10, 2],
            outputDeviceInputChannels: [10],
            tapFormat: format
        )
        let input = SyntheticBufferList(channels: [10, 2], frames: frames, fill: [0.25, 0.001])
        let selector = SystemAudioTapInputSelector(layout: layout)

        try input.withPointer { pointer in
            let selected = try XCTUnwrap(selector.tapBuffers(of: pointer))
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: selected))
            XCTAssertEqual(buffers.count, 1)
            XCTAssertEqual(buffers[0].mNumberChannels, 2)
            XCTAssertEqual(buffers[0].mData, input.data(at: 1), "the tap's memory, not the interface input")
            XCTAssertEqual(
                RecorderPCMBufferLayout.frameCount(bufferList: selected, streamDescription: format),
                AVAudioFrameCount(frames)
            )
            XCTAssertEqual(RecorderPCMBufferLayout.usableByteCount(bufferList: selected), Int64(frames * 8))

            var description = format
            let avFormat = try XCTUnwrap(AVAudioFormat(streamDescription: &description))
            XCTAssertNotNil(
                AVAudioPCMBuffer(pcmFormat: avFormat, bufferListNoCopy: selected, deallocator: nil),
                "the selected view must wrap cleanly in the tap's format"
            )
        }
    }

    func testSelectorHandsBothDeinterleavedTapBuffers() throws {
        let format = tapFormat(interleaved: false)
        let layout = try SystemAudioTapInputLayout.resolve(
            aggregateInputChannels: [10, 1, 1],
            outputDeviceInputChannels: [10],
            tapFormat: format
        )
        let input = SyntheticBufferList(channels: [10, 1, 1], frames: frames, fill: [0.25, 0.001, 0.002])
        let selector = SystemAudioTapInputSelector(layout: layout)

        try input.withPointer { pointer in
            let selected = try XCTUnwrap(selector.tapBuffers(of: pointer))
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: selected))
            XCTAssertEqual(buffers.count, 2)
            XCTAssertEqual(buffers[0].mData, input.data(at: 1))
            XCTAssertEqual(buffers[1].mData, input.data(at: 2))
            XCTAssertEqual(
                RecorderPCMBufferLayout.frameCount(bufferList: selected, streamDescription: format),
                AVAudioFrameCount(frames)
            )
            XCTAssertEqual(RecorderPCMBufferLayout.usableByteCount(bufferList: selected), Int64(frames * 4 * 2))
        }
    }

    func testSelectorRejectsACycleWhoseBufferCountNoLongerMatches() throws {
        let layout = try SystemAudioTapInputLayout.resolve(
            aggregateInputChannels: [10, 2],
            outputDeviceInputChannels: [10],
            tapFormat: tapFormat(interleaved: true)
        )
        let input = SyntheticBufferList(channels: [2], frames: frames, fill: [0.001])
        let selector = SystemAudioTapInputSelector(layout: layout)

        input.withPointer { pointer in
            XCTAssertNil(selector.tapBuffers(of: pointer), "a reshaped cycle must not be guessed at")
        }
    }

    // MARK: Session

    func testSessionDeliversTapPCMNotStructuralNoDataWhenTheInterfaceHasInputs() async throws {
        let hal = FakeTapHAL(outputDeviceInputChannels: [10], interfaceInputIsLive: true)
        let session = SystemAudioProcessTapSession(hal: hal.hal)
        let record = DeliveryRecord()
        try await session.start(generation: 3, callbacks: record.callbacks)
        addTeardownBlock { await session.stop() }

        try await record.pcmDelivered.wait("three PCM buffers", times: 3)
        let snapshot = record.snapshot
        XCTAssertEqual(snapshot.structural, 0, "every 2-buffer cycle must wrap, not report structural no-data")
        XCTAssertEqual(snapshot.channels, 2)
        XCTAssertEqual(snapshot.frames, AVAudioFrameCount(frames))
        XCTAssertEqual(snapshot.bytes, Int64(frames * 8), "byte accounting counts only the tap")
        XCTAssertFalse(snapshot.sawNonZero, "the live interface input must never reach the recording")
        XCTAssertEqual(snapshot.generations, [3])
    }

    func testSessionDeliversTheTapSignalAlongsideASilentInterface() async throws {
        let hal = FakeTapHAL(tapIsAudible: true, outputDeviceInputChannels: [10])
        let session = SystemAudioProcessTapSession(hal: hal.hal)
        let record = DeliveryRecord()
        try await session.start(generation: 1, callbacks: record.callbacks)
        addTeardownBlock { await session.stop() }

        try await record.pcmDelivered.wait("three PCM buffers", times: 3)
        XCTAssertTrue(record.snapshot.sawNonZero, "the tap's audio is what gets recorded")
        XCTAssertEqual(record.snapshot.structural, 0)
    }

    func testUnrecognizedAggregateLayoutFailsTheCoreAudioAttemptCleanly() async {
        let hal = FakeTapHAL(outputDeviceInputChannels: [10], aggregateInputChannels: [2, 10])
        let session = SystemAudioProcessTapSession(hal: hal.hal)
        let record = DeliveryRecord()

        do {
            try await session.start(generation: 1, callbacks: record.callbacks)
            XCTFail("an unknown layout must fail the attempt")
        } catch {
            guard case .apiError(let message) = error as? RecorderError else {
                return XCTFail("expected a diagnostic RecorderError.apiError, got \(error)")
            }
            XCTAssertTrue(message.contains("stream layout"), message)
        }
        XCTAssertTrue(hal.startCalls.isEmpty, "the device must never start on an unknown layout")
        XCTAssertEqual(hal.destroyedAggregates, [FakeTapHAL.aggregateID])
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID])
    }

    func testRepeatedStopTearsDownTheGraphOnce() async throws {
        let hal = FakeTapHAL()
        let session = SystemAudioProcessTapSession(hal: hal.hal)
        let record = DeliveryRecord()
        try await session.start(generation: 1, callbacks: record.callbacks)
        try await record.pcmDelivered.wait("a PCM buffer")

        await session.stop()
        await session.stop()

        XCTAssertEqual(hal.destroyedAggregates, [FakeTapHAL.aggregateID], "the aggregate goes before the tap, once")
        XCTAssertEqual(hal.destroyedTaps, [FakeTapHAL.tapID])
    }

    // MARK: Helpers

    private func tapFormat(interleaved: Bool) -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        format.mSampleRate = 48_000
        format.mFormatID = kAudioFormatLinearPCM
        format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        format.mChannelsPerFrame = 2
        format.mBitsPerChannel = 32
        format.mFramesPerPacket = 1
        if interleaved {
            format.mBytesPerFrame = 8
            format.mBytesPerPacket = 8
        } else {
            format.mFormatFlags |= kAudioFormatFlagIsNonInterleaved
            format.mBytesPerFrame = 4
            format.mBytesPerPacket = 4
        }
        return format
    }
}

/// What a session handed to its callbacks.
private final class DeliveryRecord: @unchecked Sendable {
    struct Snapshot {
        var pcm = 0
        var structural = 0
        var channels: AVAudioChannelCount = 0
        var frames: AVAudioFrameCount = 0
        var bytes: Int64 = 0
        var sawNonZero = false
        var generations: Set<Int> = []
    }

    private let lock = NSLock()
    private var value = Snapshot()
    var snapshot: Snapshot { lock.withLock { value } }
    /// Signals each buffer handed to `onPCM`, after the snapshot counts it.
    let pcmDelivered = TestEvent()

    var callbacks: RecorderBackendCallbacks {
        RecorderBackendCallbacks(
            onPCM: { [self] generation, format, buffer, bytes in
                let nonZero = RecorderPCMWriterPipeline.containsNonZeroSample(buffer)
                lock.withLock {
                    value.pcm += 1
                    value.channels = format.channelCount
                    value.frames = buffer.frameLength
                    value.bytes = bytes
                    value.sawNonZero = value.sawNonZero || nonZero
                    value.generations.insert(generation)
                }
                pcmDelivered.signal()
                return true
            },
            onStructuralNoData: { [self] _ in lock.withLock { value.structural += 1 } },
            onMetadata: { _ in },
            onRouteChange: {}
        )
    }
}

/// A hand-built IO buffer list: one interleaved float buffer per entry in `channels`.
private final class SyntheticBufferList {
    private let list: UnsafeMutableAudioBufferListPointer
    private let storage: [UnsafeMutablePointer<Float>]

    init(channels: [UInt32], frames: Int, fill: [Float]) {
        list = AudioBufferList.allocate(maximumBuffers: max(1, channels.count))
        list.count = channels.count
        storage = channels.enumerated().map { index, count in
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames * Int(count))
            samples.initialize(repeating: fill[index], count: frames * Int(count))
            return samples
        }
        for (index, count) in channels.enumerated() {
            list[index] = AudioBuffer(
                mNumberChannels: count,
                mDataByteSize: UInt32(frames * Int(count) * MemoryLayout<Float>.size),
                mData: storage[index]
            )
        }
    }

    deinit {
        storage.forEach { $0.deallocate() }
        free(list.unsafeMutablePointer)
    }

    func data(at index: Int) -> UnsafeMutableRawPointer? { UnsafeMutableRawPointer(storage[index]) }

    func withPointer<R>(_ body: (UnsafePointer<AudioBufferList>) throws -> R) rethrows -> R {
        try body(list.unsafePointer)
    }
}

/// Stands in for the HAL objects of one tap graph. A started device delivers 10 ms float
/// buffers until it is stopped. Like the real aggregate, the output device's own input
/// streams (an audio interface's mics) come first in every IO buffer list and the tap's
/// stereo stream comes last.
private final class FakeTapHAL: @unchecked Sendable {
    static let tapID = AudioObjectID(0x7FFF_FF10)
    static let aggregateID = AudioObjectID(0x7FFF_FF11)
    private static let outputDeviceID = AudioObjectID(0x7FFF_FF12)
    private static let fakeIOProc: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in noErr }

    private let lock = NSLock()
    private let tapIsAudible: Bool
    private let outputDeviceInputChannels: [UInt32]
    private let interfaceInputIsLive: Bool
    private let aggregateInputChannelsOverride: [UInt32]?
    private var tapDestroys: [AudioObjectID] = []
    private var aggregateDestroys: [AudioObjectID] = []
    private var ioBlock: AudioDeviceIOBlock?
    private var ioQueue: DispatchQueue?
    private var delivery: Task<Void, Never>?
    private var startCallIDs: [AudioObjectID] = []

    /// `outputDeviceInputChannels`: the output device's input streams (a UAD2 has one
    /// 10-channel stream). `interfaceInputIsLive` fills them with nonzero "mic" signal.
    /// `aggregateInputChannels` overrides the aggregate's reported input streams.
    init(
        tapIsAudible: Bool = false,
        outputDeviceInputChannels: [UInt32] = [],
        interfaceInputIsLive: Bool = false,
        aggregateInputChannels: [UInt32]? = nil
    ) {
        self.tapIsAudible = tapIsAudible
        self.outputDeviceInputChannels = outputDeviceInputChannels
        self.interfaceInputIsLive = interfaceInputIsLive
        self.aggregateInputChannelsOverride = aggregateInputChannels
    }

    private var aggregateInputChannels: [UInt32] {
        aggregateInputChannelsOverride ?? outputDeviceInputChannels + [2]
    }

    var destroyedTaps: [AudioObjectID] { lock.withLock { tapDestroys } }
    var destroyedAggregates: [AudioObjectID] { lock.withLock { aggregateDestroys } }
    var startCalls: [AudioObjectID] { lock.withLock { startCallIDs } }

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
                        ? (tapIsAudible ? 0.001 : 0)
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
            createProcessTap: { _ in (noErr, Self.tapID) },
            destroyProcessTap: { [self] id in lock.withLock { tapDestroys.append(id) } },
            readDefaultSystemOutputDevice: { (Self.outputDeviceID, "fake-output") },
            createAggregateDevice: { _ in (noErr, Self.aggregateID) },
            destroyAggregateDevice: { [self] id in lock.withLock { aggregateDestroys.append(id) } },
            readTapFormat: { _ in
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
            readNominalSampleRate: { _ in (noErr, 48_000) },
            readInputStreamChannels: { [self] deviceID in
                switch deviceID {
                case Self.aggregateID: (noErr, aggregateInputChannels)
                case Self.outputDeviceID: (noErr, outputDeviceInputChannels)
                default: (kAudioHardwareBadObjectError, [])
                }
            },
            createIOProc: { [self] _, queue, block in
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
            },
            addPropertyListener: { _, _, _, _ in noErr },
            removePropertyListener: { _, _, _, _ in }
        )
    }
}
