@testable import NikoMusicHubKit
import CoreAudio
import Foundation

/// Stands in for the HAL objects of one tap graph. A started device delivers 10 ms float
/// buffers until it is stopped. Like the real aggregate, the output device's own input
/// streams (an audio interface's mics) come first in every IO buffer list and the tap's
/// stereo stream comes last.
final class FakeTapHAL: @unchecked Sendable {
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
    private var stopDeviceCalls = 0
    private var tapCreates = 0
    private var aggregateCreates = 0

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
    /// Process taps and aggregate devices this HAL created.
    var createdObjectCount: Int { lock.withLock { tapCreates + aggregateCreates } }
    /// Created HAL objects that are not destroyed yet.
    var liveObjectCount: Int {
        lock.withLock { tapCreates + aggregateCreates - tapDestroys.count - aggregateDestroys.count }
    }
    /// A started device that was not stopped again: system audio is being captured.
    var deviceIsRunning: Bool { lock.withLock { startCallIDs.count > stopDeviceCalls } }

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
            createProcessTap: { [self] _ in
                lock.withLock { tapCreates += 1 }
                return (noErr, Self.tapID)
            },
            destroyProcessTap: { [self] id in lock.withLock { tapDestroys.append(id) } },
            readDefaultSystemOutputDevice: { (Self.outputDeviceID, "fake-output") },
            createAggregateDevice: { [self] _ in
                lock.withLock { aggregateCreates += 1 }
                return (noErr, Self.aggregateID)
            },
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
                lock.withLock { () -> Task<Void, Never>? in
                    stopDeviceCalls += 1
                    return delivery
                }?.cancel()
            },
            addPropertyListener: { _, _, _, _ in noErr },
            removePropertyListener: { _, _, _, _ in }
        )
    }
}
