import Darwin
import Foundation
import XCTest
@testable import NikoMusicCore

/// A File Provider system for the storage tests. It records every call, and `behavior`
/// names the one answer that differs from a provider where everything is current.
private final class StubFileProviderSystem: @unchecked Sendable {
    enum Behavior: Sendable {
        case available
        case notUbiquitous
        case notDownloaded
        case metadataUnavailable
        case uploadPending
        case uploadFailed
        case evictionUnavailable
    }

    private let behavior: Behavior
    private let lock = NSLock()
    private var storedInspectedRoots: [URL] = []
    private var storedMetadataURLs: [URL] = []
    private var storedDownloadURLs: [URL] = []
    private var storedUploadURLs: [URL] = []
    private var storedEvictedRoots: [URL] = []

    init(_ behavior: Behavior = .available) {
        self.behavior = behavior
    }

    var inspectedRoots: [URL] { lock.withLock { storedInspectedRoots } }
    var metadataURLs: [URL] { lock.withLock { storedMetadataURLs } }
    var downloadURLs: [URL] { lock.withLock { storedDownloadURLs } }
    var uploadURLs: [URL] { lock.withLock { storedUploadURLs } }
    var evictedRoots: [URL] { lock.withLock { storedEvictedRoots } }

    /// The storage under test: the real service over this system, with one readiness probe.
    func storage(root: URL) -> FileProviderArchiveStorage {
        FileProviderArchiveStorage(root: root, service: SystemFileProviderArchiveService(
            pollPolicy: .init(timeout: .seconds(10), initialBackoff: .milliseconds(1),
                maximumBackoff: .milliseconds(1), maximumReadinessProbes: 1),
            system: FileProviderSystemSeam(
                isUbiquitousItem: { [self] url in
                    lock.withLock { storedInspectedRoots.append(url) }
                    return behavior != .notUbiquitous
                },
                promisedMetadata: { [self] url, _ in
                    lock.withLock { storedMetadataURLs.append(url) }
                    if behavior == .metadataUnavailable { throw FileProviderArchiveStorageError.lookupUnavailable }
                    // A file that is not downloaded becomes current once its download was requested.
                    let waitsForDownload = behavior == .notDownloaded
                        && !lock.withLock { storedDownloadURLs.contains(url) }
                    return .init(type: .regularFile, size: 42, status: waitsForDownload ? .notDownloaded : .current)
                },
                startDownloading: { [self] url in lock.withLock { storedDownloadURLs.append(url) } },
                uploadState: { [self] url in
                    lock.withLock { storedUploadURLs.append(url) }
                    return .init(isRegularFile: true, isUploaded: behavior != .uploadPending,
                        hasUploadingError: behavior == .uploadFailed)
                },
                evict: { [self] url in
                    lock.withLock { storedEvictedRoots.append(url) }
                    if behavior == .evictionUnavailable { throw FileProviderArchiveStorageError.lookupUnavailable }
                }
            )
        ))
    }
}

private extension FileProviderSystemSeam {
    /// A system that answers only promised metadata and, when given, downloads. Any other
    /// call fails the test.
    static func stub(
        promisedMetadata: @escaping @Sendable (URL, NSFileCoordinator.ReadingOptions) throws -> FileProviderPromisedItemMetadata,
        downloader: StubFileProviderDownloader? = nil
    ) -> FileProviderSystemSeam {
        FileProviderSystemSeam(
            isUbiquitousItem: { url in
                XCTFail("unexpected inspection of \(url.path)")
                return false
            },
            promisedMetadata: promisedMetadata,
            startDownloading: { url in
                guard let downloader else { return XCTFail("unexpected download of \(url.path)") }
                try downloader.startDownloading(at: url)
            },
            uploadState: { url in
                XCTFail("unexpected upload check of \(url.path)")
                throw FileProviderArchiveStorageError.lookupUnavailable
            },
            evict: { url in
                XCTFail("unexpected eviction of \(url.path)")
                throw FileProviderArchiveStorageError.lookupUnavailable
            }
        )
    }
}

final class FileProviderArchiveStorageTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/tmp/provider-root", isDirectory: true)

    func testL340StoredDownloadErrorRequestsFreshDownloadBeforeWaitingForCurrent() async throws {
        let item = FileProviderExpectedItem(url: root.appendingPathComponent("Song.cpr"),
            expectedType: .regularFile, expectedByteCount: 42)
        let stale = FileProviderPromisedItemMetadata(type: .regularFile, size: 42,
            status: .unknown, hasDownloadingError: true)
        let coordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [item.url.path: [
            .metadata(stale), .metadata(stale),
            .metadata(.init(type: .regularFile, size: 42, status: .current)),
        ]])
        let downloader = StubFileProviderDownloader()
        let service = SystemFileProviderArchiveService(system: .stub(promisedMetadata: coordinator.metadata, downloader: downloader))
        let before = try await service.currentLocality(root: root, expectedItems: [item])
        XCTAssertEqual(before, .materializationRequired)
        try await service.materialize(root: root, expectedItems: [item])
        XCTAssertEqual(downloader.requestedURLs, [item.url])
    }

    func testL340DownloadErrorDoesNotHideWrongFileSizeOrClaimCurrent() async throws {
        let item = FileProviderExpectedItem(url: root.appendingPathComponent("Song.cpr"),
            expectedType: .regularFile, expectedByteCount: 42)
        let downloader = StubFileProviderDownloader()
        let wrong = SystemFileProviderArchiveService(system: .stub(promisedMetadata:
            StubFileProviderMetadataCoordinator(metadataByPath: [item.url.path:
                .init(type: .regularFile, size: 43, status: .current, hasDownloadingError: true)]).metadata,
            downloader: downloader))
        do {
            try await wrong.materialize(root: root, expectedItems: [item])
            XCTFail("A stale download error must not excuse changed file identity")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError,
                .expectedFileSizeMismatch(item.url, expected: 42, actual: 43))
        }
        XCTAssertTrue(downloader.requestedURLs.isEmpty)
        let stillFailed = SystemFileProviderArchiveService(
            pollPolicy: .init(timeout: .seconds(1), initialBackoff: .milliseconds(1),
                maximumBackoff: .milliseconds(1), maximumReadinessProbes: 1),
            system: .stub(promisedMetadata: StubFileProviderMetadataCoordinator(metadataByPath: [item.url.path:
                .init(type: .regularFile, size: 42, status: .current, hasDownloadingError: true)]).metadata,
                downloader: downloader))
        do {
            try await stillFailed.materialize(root: root, expectedItems: [item])
            XCTFail("A new request alone is not download success")
        } catch { XCTAssertEqual(error as? FileProviderArchiveStorageError, .operationTimedOut) }
        XCTAssertEqual(downloader.requestedURLs, [item.url])
    }

    func testL340PromisedSDKErrorIsRetainedAsRetryableMetadata() throws {
        let sdk = StubPromisedItemSDK(values: [
            .isRegularFileKey: true, .fileSizeKey: 42,
            .ubiquitousItemDownloadingErrorKey: NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError),
        ])
        let metadata = try FileProviderPromisedItemMetadata.read(
            at: root.appendingPathComponent("Song.cpr"),
            checkPromisedItemIsReachable: sdk.checkReachable, getPromisedItemResourceValue: sdk.resourceValue)
        XCTAssertEqual(metadata.type, .regularFile)
        XCTAssertEqual(metadata.size, 42)
        XCTAssertTrue(metadata.hasDownloadingError)
    }

    func testAvailableProviderReportsPublicCapabilities() async throws {
        let system = StubFileProviderSystem()
        let storage = system.storage(root: root)

        let capabilities = try await storage.capabilities()

        XCTAssertEqual(
            capabilities,
            StorageCapabilities(
                waitsForDurability: true,
                supportsMaterialization: true,
                supportsEviction: true
            )
        )
        XCTAssertEqual(system.inspectedRoots, [root.standardizedFileURL])
    }

    func testUnavailableProviderStatusFailsClosed() async {
        let storage = StubFileProviderSystem(.notUbiquitous).storage(root: root)

        do {
            _ = try await storage.capabilities()
            XCTFail("unavailable manager must not advertise provider capabilities")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .lookupUnavailable)
        }
    }

    func testCurrentLocalityUsesProviderMetadataWithoutMaterializing() async throws {
        let system = StubFileProviderSystem(.notDownloaded)
        let storage = system.storage(root: root)
        let manifest = VaultManifest(entries: [
            .init(
                relativePath: "Nested/Song.cpr",
                type: .regularFile,
                byteCount: 42,
                modifiedAt: .distantPast,
                sha256: "fixture"
            ),
            .init(
                relativePath: "Nested",
                type: .directory,
                byteCount: 0,
                modifiedAt: .distantPast,
                sha256: nil
            ),
        ])

        let locality = try await storage.currentLocality(at: root, manifest: manifest)

        XCTAssertEqual(locality, .materializationRequired)
        XCTAssertEqual(
            system.metadataURLs,
            [root.appendingPathComponent("Nested/Song.cpr").standardizedFileURL]
        )
        XCTAssertTrue(system.downloadURLs.isEmpty)
    }

    func testSystemLocalityCurrentForEveryExpectedFileIsFullyLocalCurrent() async throws {
        let expected = [
            FileProviderExpectedItem(
                url: root.appendingPathComponent("A.cpr"),
                expectedType: .regularFile,
                expectedByteCount: 42
            ),
            FileProviderExpectedItem(
                url: root.appendingPathComponent("Audio/take.wav"),
                expectedType: .regularFile,
                expectedByteCount: 42
            ),
        ]
        let coordinator = StubFileProviderMetadataCoordinator(
            metadataByPath: Dictionary(uniqueKeysWithValues: expected.map {
                ($0.url.path, .init(type: .regularFile, size: 42, status: .current))
            })
        )
        let downloader = StubFileProviderDownloader()
        let service = SystemFileProviderArchiveService(
            system: .stub(promisedMetadata: coordinator.metadata, downloader: downloader))

        let locality = try await service.currentLocality(
            root: root,
            expectedItems: expected
        )

        XCTAssertEqual(locality, .fullyLocalCurrent)
        XCTAssertEqual(coordinator.requests.map(\.url), expected.map(\.url))
        XCTAssertTrue(coordinator.requests.allSatisfy {
            $0.options.contains(.immediatelyAvailableMetadataOnly)
        })
        XCTAssertTrue(downloader.requestedURLs.isEmpty)
    }

    func testSystemLocalityExpectedMissingFailsClosed() async throws {
        try await assertSystemLocalityFailsClosed(
            for: .init(type: nil, size: nil, status: .unknown)
        )
    }

    func testSystemLocalityNilStatusFailsClosed() async throws {
        try await assertSystemLocalityFailsClosed(
            for: .init(type: .regularFile, size: 42, status: .unknown)
        )
    }

    func testSystemLocalityDownloadedRequiresMaterialization() async throws {
        try await assertSystemLocalityRequiresMaterialization(for: .downloaded)
    }

    func testSystemLocalityNotDownloadedRequiresMaterialization() async throws {
        try await assertSystemLocalityRequiresMaterialization(for: .notDownloaded)
    }

    func testSystemLocalityMetadataErrorFailsClosed() async throws {
        let expected = root.appendingPathComponent("A.cpr")
        let coordinator = StubFileProviderMetadataCoordinator(
            metadataByPath: [:],
            failingPaths: [expected.path]
        )
        let service = SystemFileProviderArchiveService(system: .stub(promisedMetadata: coordinator.metadata))

        do {
            _ = try await service.currentLocality(
                root: root,
                expectedItems: [
                    .init(url: expected, expectedType: .regularFile, expectedByteCount: 42),
                ]
            )
            XCTFail("metadata errors must not claim fully local bytes")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .lookupUnavailable)
        }
        XCTAssertEqual(coordinator.requests.map(\.url), [expected])
        XCTAssertTrue(coordinator.requests.allSatisfy {
            $0.options.contains(.immediatelyAvailableMetadataOnly)
        })
    }

    func testPromisedMetadataUsesMetadataOnlyCoordinatorAndPromisedValues() throws {
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("promised-metadata-\(UUID().uuidString)", isDirectory: true)
        let item = fixtureRoot.appendingPathComponent("Song.cpr")
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        try Data(repeating: 0x2A, count: 42).write(to: item)
        let sdk = StubPromisedItemSDK(
            values: [
                .isRegularFileKey: true,
                .fileSizeKey: 42,
                .ubiquitousItemDownloadingStatusKey: URLUbiquitousItemDownloadingStatus.current,
            ]
        )
        let metadata = try FileProviderPromisedItemMetadata.coordinatedRead(
            at: item,
            options: [.immediatelyAvailableMetadataOnly]
        ) { coordinatedURL in
            try FileProviderPromisedItemMetadata.read(
                at: coordinatedURL,
                checkPromisedItemIsReachable: sdk.checkReachable,
                getPromisedItemResourceValue: sdk.resourceValue
            )
        }

        XCTAssertEqual(
            metadata,
            FileProviderPromisedItemMetadata(
                type: .regularFile,
                size: 42,
                status: .current
            )
        )
        XCTAssertEqual(sdk.reachabilityURLs, [item])
        XCTAssertEqual(
            Set(sdk.requestedKeys),
            Set([
                .isDirectoryKey,
                .isRegularFileKey,
                .fileSizeKey,
                .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemDownloadingErrorKey,
            ])
        )
    }

    func testCurrentLocalityRejectsSamePathSizeGrowthWithoutDownload() async throws {
        let item = FileProviderExpectedItem(
            url: root.appendingPathComponent("Song.cpr"),
            expectedType: .regularFile,
            expectedByteCount: 42
        )
        let coordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
            item.url.path: [.metadata(.init(type: .regularFile, size: 43, status: .current))],
        ])
        let downloader = StubFileProviderDownloader()
        let service = SystemFileProviderArchiveService(
            system: .stub(promisedMetadata: coordinator.metadata, downloader: downloader))

        do {
            _ = try await service.currentLocality(root: root, expectedItems: [item])
            XCTFail("same-path size growth must fail before locality is trusted")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .expectedFileSizeMismatch(item.url, expected: 42, actual: 43))
        }
        XCTAssertTrue(downloader.requestedURLs.isEmpty)
    }

    func testCurrentLocalityRejectsRegularFileReplacedByDirectoryWithoutDownload() async throws {
        let item = FileProviderExpectedItem(
            url: root.appendingPathComponent("Song.cpr"),
            expectedType: .regularFile,
            expectedByteCount: 42
        )
        let coordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
            item.url.path: [.metadata(.init(type: .directory, size: nil, status: .current))],
        ])
        let downloader = StubFileProviderDownloader()
        let service = SystemFileProviderArchiveService(
            system: .stub(promisedMetadata: coordinator.metadata, downloader: downloader))

        do {
            _ = try await service.currentLocality(root: root, expectedItems: [item])
            XCTFail("file-to-directory replacement must fail before locality is trusted")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .expectedItemMismatch)
        }
        XCTAssertTrue(downloader.requestedURLs.isEmpty)
    }

    func testMaterializePreflightsAllItemsBeforeLaterSizeDriftWithoutAnyDownload() async throws {
        let first = FileProviderExpectedItem(
            url: root.appendingPathComponent("First.cpr"),
            expectedType: .regularFile,
            expectedByteCount: 42
        )
        let later = FileProviderExpectedItem(
            url: root.appendingPathComponent("Later.wav"),
            expectedType: .regularFile,
            expectedByteCount: 84
        )
        let preflightCoordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
            first.url.path: [.metadata(.init(type: .regularFile, size: 42, status: .downloaded))],
            later.url.path: [.metadata(.init(type: .regularFile, size: 85, status: .current))],
        ])
        let preflightDownloader = StubFileProviderDownloader()
        let preflightService = SystemFileProviderArchiveService(
            system: .stub(promisedMetadata: preflightCoordinator.metadata, downloader: preflightDownloader))

        await XCTAssertThrowsErrorAsync(
            try await preflightService.materialize(root: root, expectedItems: [first, later]),
            equals: FileProviderArchiveStorageError.expectedFileSizeMismatch(later.url, expected: 84, actual: 85)
        )
        XCTAssertTrue(preflightDownloader.requestedURLs.isEmpty)

        let pollingCoordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
            first.url.path: [
                .metadata(.init(type: .regularFile, size: 42, status: .downloaded)),
                .metadata(.init(type: .regularFile, size: 43, status: .current)),
            ],
        ])
        let pollingDownloader = StubFileProviderDownloader()
        let pollingService = SystemFileProviderArchiveService(
            pollPolicy: .init(
                timeout: .seconds(1),
                initialBackoff: .milliseconds(1),
                maximumBackoff: .milliseconds(1),
                maximumReadinessProbes: 2
            ),
            system: .stub(promisedMetadata: pollingCoordinator.metadata, downloader: pollingDownloader))
        await XCTAssertThrowsErrorAsync(
            try await pollingService.materialize(root: root, expectedItems: [first]),
            equals: FileProviderArchiveStorageError.expectedFileSizeMismatch(first.url, expected: 42, actual: 43)
        )
        XCTAssertEqual(pollingDownloader.requestedURLs, [first.url])
    }

    func testMaterializePreflightsAllItemsBeforeLaterTypeDriftWithoutAnyDownload() async throws {
        let first = FileProviderExpectedItem(
            url: root.appendingPathComponent("First.cpr"),
            expectedType: .regularFile,
            expectedByteCount: 42
        )
        let later = FileProviderExpectedItem(
            url: root.appendingPathComponent("Later.wav"),
            expectedType: .regularFile,
            expectedByteCount: 84
        )
        let preflightCoordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
            first.url.path: [.metadata(.init(type: .regularFile, size: 42, status: .notDownloaded))],
            later.url.path: [.metadata(.init(type: .directory, size: nil, status: .current))],
        ])
        let preflightDownloader = StubFileProviderDownloader()
        let preflightService = SystemFileProviderArchiveService(
            system: .stub(promisedMetadata: preflightCoordinator.metadata, downloader: preflightDownloader))

        await XCTAssertThrowsErrorAsync(
            try await preflightService.materialize(root: root, expectedItems: [first, later]),
            equals: FileProviderArchiveStorageError.expectedItemMismatch
        )
        XCTAssertTrue(preflightDownloader.requestedURLs.isEmpty)

        let pollingCoordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
            first.url.path: [
                .metadata(.init(type: .regularFile, size: 42, status: .notDownloaded)),
                .metadata(.init(type: .directory, size: nil, status: .current)),
            ],
        ])
        let pollingDownloader = StubFileProviderDownloader()
        let pollingService = SystemFileProviderArchiveService(
            pollPolicy: .init(
                timeout: .seconds(1),
                initialBackoff: .milliseconds(1),
                maximumBackoff: .milliseconds(1),
                maximumReadinessProbes: 2
            ),
            system: .stub(promisedMetadata: pollingCoordinator.metadata, downloader: pollingDownloader))
        await XCTAssertThrowsErrorAsync(
            try await pollingService.materialize(root: root, expectedItems: [first]),
            equals: FileProviderArchiveStorageError.expectedItemMismatch
        )
        XCTAssertEqual(pollingDownloader.requestedURLs, [first.url])
    }

    func testPromisedMissingNilNegativeUnknownAndErrorFailClosedWithoutDownload() async throws {
        let item = FileProviderExpectedItem(
            url: root.appendingPathComponent("Song.cpr"),
            expectedType: .regularFile,
            expectedByteCount: 42
        )
        let cases: [SequencedPromisedMetadataCoordinator.Outcome] = [
            .failure(.lookupUnavailable),
            .metadata(.init(type: nil, size: 42, status: .current)),
            .metadata(.init(type: .regularFile, size: nil, status: .current)),
            .metadata(.init(type: .regularFile, size: -1, status: .current)),
            .metadata(.init(type: .regularFile, size: 42, status: .unknown)),
        ]

        for outcome in cases {
            let coordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
                item.url.path: [outcome],
            ])
            let downloader = StubFileProviderDownloader()
            let service = SystemFileProviderArchiveService(
                system: .stub(promisedMetadata: coordinator.metadata, downloader: downloader))
            do {
                _ = try await service.currentLocality(root: root, expectedItems: [item])
                XCTFail("invalid promised metadata must fail closed: \(outcome)")
            } catch {}
            XCTAssertTrue(downloader.requestedURLs.isEmpty)
        }

        let pollingDriftCases: [(String, SequencedPromisedMetadataCoordinator.Outcome)] = [
            ("type", .metadata(.init(type: .directory, size: nil, status: .current))),
            ("size", .metadata(.init(type: .regularFile, size: 43, status: .current))),
            ("status", .metadata(.init(type: .regularFile, size: 42, status: .unknown))),
            ("error", .failure(.lookupUnavailable)),
        ]

        for (label, pollingOutcome) in pollingDriftCases {
            let pollingCoordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
                item.url.path: [
                    .metadata(.init(type: .regularFile, size: 42, status: .downloaded)),
                    pollingOutcome,
                ],
            ])
            let pollingDownloader = StubFileProviderDownloader()
            let pollingService = SystemFileProviderArchiveService(
                pollPolicy: .init(
                    timeout: .seconds(1),
                    initialBackoff: .milliseconds(1),
                    maximumBackoff: .milliseconds(1),
                    maximumReadinessProbes: 2
                ),
                system: .stub(promisedMetadata: pollingCoordinator.metadata, downloader: pollingDownloader))
            do {
                try await pollingService.materialize(root: root, expectedItems: [item])
                XCTFail("polling \(label) drift must fail closed")
            } catch {}
            XCTAssertEqual(
                pollingDownloader.requestedURLs,
                [item.url],
                "polling \(label) drift must not request any extra or unexpected URL"
            )
        }
    }

    func testSystemManifestMaterializationStartsOnlyExpectedFilesAndNeverRootOrUnexpected() async throws {
        let expected = [
            FileProviderExpectedItem(
                url: root.appendingPathComponent("Expected/Song.cpr"),
                expectedType: .regularFile,
                expectedByteCount: 42
            ),
            FileProviderExpectedItem(
                url: root.appendingPathComponent("Expected/Audio/take.wav"),
                expectedType: .regularFile,
                expectedByteCount: 84
            ),
        ]
        let unexpected = root.appendingPathComponent("Unexpected/online-only.wav")
        let coordinator = SequencedPromisedMetadataCoordinator(outcomesByPath: [
            expected[0].url.path: [
                .metadata(.init(type: .regularFile, size: 42, status: .downloaded)),
                .metadata(.init(type: .regularFile, size: 42, status: .current)),
            ],
            expected[1].url.path: [
                .metadata(.init(type: .regularFile, size: 84, status: .notDownloaded)),
                .metadata(.init(type: .regularFile, size: 84, status: .current)),
            ],
        ])
        let downloader = StubFileProviderDownloader()
        let service = SystemFileProviderArchiveService(
            pollPolicy: .init(
                timeout: .seconds(1),
                initialBackoff: .milliseconds(1),
                maximumBackoff: .milliseconds(1),
                maximumReadinessProbes: 1
            ),
            system: .stub(promisedMetadata: coordinator.metadata, downloader: downloader))

        try await service.materialize(root: root, expectedItems: expected)

        XCTAssertEqual(downloader.requestedURLs, expected.map(\.url))
        XCTAssertFalse(downloader.requestedURLs.contains(root))
        XCTAssertFalse(downloader.requestedURLs.contains(unexpected))
        XCTAssertEqual(
            coordinator.requests.map(\.url),
            expected.map(\.url) + expected.map(\.url),
            "materialization must validate every expected item before download and again while polling"
        )
        XCTAssertTrue(coordinator.requests.allSatisfy {
            $0.options.contains(.immediatelyAvailableMetadataOnly)
        })
    }

    private func assertSystemLocalityRequiresMaterialization(
        for status: FileProviderPromisedItemStatus
    ) async throws {
        let expected = root.appendingPathComponent("A.cpr")
        let coordinator = StubFileProviderMetadataCoordinator(
            metadataByPath: [
                expected.path: .init(type: .regularFile, size: 42, status: status),
            ]
        )
        let service = SystemFileProviderArchiveService(system: .stub(promisedMetadata: coordinator.metadata))

        let locality = try await service.currentLocality(
            root: root,
            expectedItems: [
                .init(url: expected, expectedType: .regularFile, expectedByteCount: 42),
            ]
        )

        XCTAssertEqual(locality, .materializationRequired)
        XCTAssertEqual(coordinator.requests.map(\.url), [expected])
        XCTAssertTrue(coordinator.requests.allSatisfy {
            $0.options.contains(.immediatelyAvailableMetadataOnly)
        })
    }

    private func assertSystemLocalityFailsClosed(
        for metadata: FileProviderPromisedItemMetadata
    ) async throws {
        let expected = root.appendingPathComponent("A.cpr")
        let coordinator = StubFileProviderMetadataCoordinator(
            metadataByPath: [expected.path: metadata]
        )
        let service = SystemFileProviderArchiveService(system: .stub(promisedMetadata: coordinator.metadata))

        do {
            _ = try await service.currentLocality(
                root: root,
                expectedItems: [
                    .init(url: expected, expectedType: .regularFile, expectedByteCount: 42),
                ]
            )
            XCTFail("invalid promised metadata must fail closed")
        } catch {
            XCTAssertNotNil(error as? FileProviderArchiveStorageError)
        }
        XCTAssertEqual(coordinator.requests.map(\.url), [expected])
        XCTAssertTrue(coordinator.requests.allSatisfy {
            $0.options.contains(.immediatelyAvailableMetadataOnly)
        })
    }

    func testDurabilityRequiresSuccessfulProviderBarrier() async throws {
        let tree = try makeProviderTree()
        defer { try? FileManager.default.removeItem(at: tree) }
        let system = StubFileProviderSystem()
        let storage = system.storage(root: tree)

        let durability = try await storage.waitUntilDurable(tree)
        XCTAssertEqual(durability, .syncedToProvider)
        XCTAssertEqual(system.inspectedRoots, [tree])
        XCTAssertEqual(system.uploadURLs.map(\.lastPathComponent), ["Song.cpr"])
    }

    func testUploadTimeoutRemainsPendingAndCancellationStaysCancellation() async throws {
        let tree = try makeProviderTree()
        defer { try? FileManager.default.removeItem(at: tree) }

        let pending = StubFileProviderSystem(.uploadPending).storage(root: tree)
        do {
            _ = try await pending.waitUntilDurable(tree)
            XCTFail("Pending upload must never claim durability")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .uploadPending)
        }

        // Every file is uploaded here, so only the cancelled task can stop the wait.
        let uploaded = StubFileProviderSystem().storage(root: tree)
        let cancelledWait = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await uploaded.waitUntilDurable(tree)
        }
        do {
            _ = try await cancelledWait.value
            XCTFail("Cancelled upload must never claim durability")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAmbiguousDurabilityNeverClaimsProviderSync() async throws {
        let tree = try makeProviderTree()
        defer { try? FileManager.default.removeItem(at: tree) }
        for behavior in [StubFileProviderSystem.Behavior.notUbiquitous, .uploadFailed] {
            do {
                _ = try await StubFileProviderSystem(behavior).storage(root: tree).waitUntilDurable(tree)
                XCTFail("ambiguous durability must fail closed: \(behavior)")
            } catch {
                XCTAssertEqual(error as? FileProviderArchiveStorageError, .durabilityUnavailable, "\(behavior)")
            }
        }
    }

    func testTreeWithoutARegularFileIsNeverDurable() async throws {
        let tree = try makeProviderTree()
        defer { try? FileManager.default.removeItem(at: tree) }
        try FileManager.default.removeItem(at: tree.appendingPathComponent("Song.cpr"))
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("Audio"), withIntermediateDirectories: false)
        let system = FileProviderSystemSeam(
            isUbiquitousItem: { _ in true },
            promisedMetadata: { _, _ in throw FileProviderArchiveStorageError.lookupUnavailable },
            startDownloading: { _ in },
            uploadState: { _ in .init(isRegularFile: false, isUploaded: true) },
            evict: { _ in }
        )
        let storage = FileProviderArchiveStorage(root: tree, service: SystemFileProviderArchiveService(
            pollPolicy: .init(timeout: .seconds(10), initialBackoff: .milliseconds(1),
                maximumBackoff: .milliseconds(1), maximumReadinessProbes: 1),
            system: system
        ))
        do {
            _ = try await storage.waitUntilDurable(tree)
            XCTFail("a tree with no uploaded file is no evidence of an upload")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .uploadPending)
        }
    }

    func testManifestBoundMaterializationRequestsOnlyExpectedFilesAndFailureIsVisible() async throws {
        let system = StubFileProviderSystem(.notDownloaded)
        let storage = system.storage(root: root)
        let manifest = VaultManifest(entries: [
            .init(
                relativePath: "Expected/Song.cpr",
                type: .regularFile,
                byteCount: 42,
                modifiedAt: .distantPast,
                sha256: "fixture"
            ),
        ])
        try await storage.materialize(root, manifest: manifest)
        let expected = root.appendingPathComponent("Expected/Song.cpr").standardizedFileURL
        XCTAssertEqual(system.inspectedRoots, [root.standardizedFileURL])
        XCTAssertEqual(system.downloadURLs, [expected])
        XCTAssertEqual(Set(system.metadataURLs), [expected])
        XCTAssertFalse(
            system.downloadURLs.contains(root.appendingPathComponent("Unexpected/online-only.wav")),
            "an unexpected provider placeholder must never be requested"
        )

        let unavailable = StubFileProviderSystem(.metadataUnavailable).storage(root: root)
        do {
            try await unavailable.materialize(root, manifest: manifest)
            XCTFail("failed materialization must remain a restore failure")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .materializationUnavailable)
        }
    }

    func testManifestMaterializeRethrowsCancellation() async throws {
        let system = StubFileProviderSystem(.notDownloaded)
        let storage = system.storage(root: root)
        let manifest = VaultManifest(entries: [
            .init(
                relativePath: "Expected/Song.cpr",
                type: .regularFile,
                byteCount: 42,
                modifiedAt: .distantPast,
                sha256: "fixture"
            ),
        ])
        let cancelledDownload = Task { [root] in
            withUnsafeCurrentTask { $0?.cancel() }
            try await storage.materialize(root, manifest: manifest)
        }
        do {
            try await cancelledDownload.value
            XCTFail("a cancelled download must not finish")
        } catch {
            XCTAssertTrue(error is CancellationError, "a stopped download is not a provider failure: \(error)")
        }
        XCTAssertEqual(system.metadataURLs.count, 1)
        XCTAssertTrue(system.downloadURLs.isEmpty, "a cancelled task starts no download")
    }

    func testEvictionFailureClearlyDegradesToUnsupported() async throws {
        let system = StubFileProviderSystem(.evictionUnavailable)

        let result = try await system.storage(root: root).evictIfSupported(root)
        XCTAssertEqual(result, .unsupported)
        XCTAssertEqual(system.evictedRoots, [root.standardizedFileURL])
    }

    func testSuccessfulEvictionReportsEvicted() async throws {
        let result = try await StubFileProviderSystem().storage(root: root).evictIfSupported(root)
        XCTAssertEqual(result, .evicted)
    }

    /// A real folder with one project file, for the upload check, which walks the tree.
    private func makeProviderTree() throws -> URL {
        let tree = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-tree-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try Data("project".utf8).write(to: tree.appendingPathComponent("Song.cpr"))
        return tree
    }

    func testReadinessPollingUsesBoundedExponentialBackoff() async throws {
        let probe = PollOutcomeProbe(outcomes: [false, false, false, true])
        let sleeper = PollDelayRecorder()
        let policy = FileProviderPollPolicy(
            timeout: .seconds(10),
            initialBackoff: .milliseconds(250),
            maximumBackoff: .seconds(5),
            maximumReadinessProbes: 8
        )

        try await FileProviderReadinessPoller.pollUntilReady(
            policy: policy,
            probe: { _ in await probe.next() },
            sleep: { delay in await sleeper.record(delay) }
        )

        let probeCount = await probe.count
        let recordedDelays = await sleeper.delays
        XCTAssertEqual(probeCount, 4)
        XCTAssertEqual(recordedDelays, [.milliseconds(250), .milliseconds(500), .seconds(1)])
    }

    func testReadinessPollingFailsClosedAtProbeCapWithoutTightLooping() async {
        let probe = PollOutcomeProbe(outcomes: [])
        let policy = FileProviderPollPolicy(
            timeout: .seconds(10),
            initialBackoff: .milliseconds(1),
            maximumBackoff: .milliseconds(4),
            maximumReadinessProbes: 3
        )

        do {
            try await FileProviderReadinessPoller.pollUntilReady(
                policy: policy,
                probe: { _ in await probe.next() },
                sleep: { _ in }
            )
            XCTFail("pending provider state must not loop forever")
        } catch {
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .operationTimedOut)
        }
        let probeCount = await probe.count
        XCTAssertEqual(probeCount, 3)
    }

    func testProviderEnumerationStopsWhenTheOperationCanNoLongerContinue() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<3 {
            try Data("fixture".utf8).write(to: root.appendingPathComponent("\(index).cpr"))
        }

        var continuationChecks = 0
        var visits = 0
        XCTAssertThrowsError(
            try SystemFileProviderArchiveService.forEachItem(
                fileManager: .default,
                at: root,
                keys: [.isRegularFileKey],
                shouldContinue: {
                    continuationChecks += 1
                    if continuationChecks >= 3 { throw FileProviderArchiveStorageError.operationTimedOut }
                }
            ) { _ in
                visits += 1
            }
        ) { error in
            XCTAssertEqual(error as? FileProviderArchiveStorageError, .operationTimedOut)
        }
        XCTAssertLessThan(visits, 3)
    }

    func testProviderDurabilityEnumerationIgnoresOnlyExactDSStoreMetadataFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("root metadata".utf8).write(to: root.appendingPathComponent(".DS_Store"))
        try Data("nested metadata".utf8).write(to: nested.appendingPathComponent(".DS_Store"))
        try Data("keep exact-prefix".utf8).write(to: root.appendingPathComponent(".DS_Store.keep"))
        try Data("keep exact-suffix".utf8).write(to: nested.appendingPathComponent("song.DS_Store"))
        try Data("project".utf8).write(to: nested.appendingPathComponent("Song.cpr"))
        var regularFileNames: [String] = []

        try SystemFileProviderArchiveService.forEachItem(
            fileManager: .default,
            at: root,
            keys: [.isRegularFileKey]
        ) { url in
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                regularFileNames.append(url.lastPathComponent)
            }
        }

        XCTAssertFalse(regularFileNames.contains(".DS_Store"))
        XCTAssertTrue(regularFileNames.contains(".DS_Store.keep"))
        XCTAssertTrue(regularFileNames.contains("song.DS_Store"))
        XCTAssertTrue(regularFileNames.contains("Song.cpr"))
    }

    func testSystemProviderEnumerationFailsClosedOnUnreadableSubtree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let blocked = root.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("hidden".utf8).write(to: blocked.appendingPathComponent("hidden.cpr"))
        defer {
            chmod(blocked.path, S_IRWXU)
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertEqual(chmod(blocked.path, 0), 0)

        XCTAssertThrowsError(
            try SystemFileProviderArchiveService.forEachItem(
                fileManager: .default,
                at: root,
                keys: [.isRegularFileKey]
            ) { _ in }
        )
    }
}

private final class StubFileProviderMetadataCoordinator: @unchecked Sendable {
    struct Request {
        let url: URL
        let options: NSFileCoordinator.ReadingOptions
    }

    private let lock = NSLock()
    private let metadataByPath: [String: FileProviderPromisedItemMetadata]
    private let failingPaths: Set<String>
    private var storedRequests: [Request] = []

    init(
        metadataByPath: [String: FileProviderPromisedItemMetadata],
        failingPaths: Set<String> = []
    ) {
        self.metadataByPath = metadataByPath
        self.failingPaths = failingPaths
    }

    var requests: [Request] { lock.withLock { storedRequests } }

    func metadata(
        at url: URL,
        options: NSFileCoordinator.ReadingOptions
    ) throws -> FileProviderPromisedItemMetadata {
        lock.withLock { storedRequests.append(.init(url: url, options: options)) }
        if failingPaths.contains(url.path) {
            throw FileProviderArchiveStorageError.lookupUnavailable
        }
        return metadataByPath[url.path] ?? .init(type: nil, size: nil, status: .unknown)
    }
}

private final class StubFileProviderDownloader: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequestedURLs: [URL] = []

    var requestedURLs: [URL] { lock.withLock { storedRequestedURLs } }

    func startDownloading(at url: URL) throws {
        lock.withLock { storedRequestedURLs.append(url) }
    }
}

private final class StubPromisedItemSDK: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [URLResourceKey: Any]
    private var storedReachabilityURLs: [URL] = []
    private var storedRequestedKeys: [URLResourceKey] = []

    init(values: [URLResourceKey: Any]) {
        self.values = values
    }

    var reachabilityURLs: [URL] { lock.withLock { storedReachabilityURLs } }
    var requestedKeys: [URLResourceKey] { lock.withLock { storedRequestedKeys } }

    func checkReachable(_ url: URL) throws {
        lock.withLock { storedReachabilityURLs.append(url) }
    }

    func resourceValue(_ url: URL, _ key: URLResourceKey) throws -> Any? {
        lock.withLock { storedRequestedKeys.append(key) }
        return values[key]
    }
}

private final class SequencedPromisedMetadataCoordinator: @unchecked Sendable {
    enum Outcome: Sendable, CustomStringConvertible {
        case metadata(FileProviderPromisedItemMetadata)
        case failure(FileProviderArchiveStorageError)

        var description: String {
            switch self {
            case .metadata(let metadata): "metadata(\(metadata))"
            case .failure(let error): "failure(\(error))"
            }
        }
    }

    struct Request {
        let url: URL
        let options: NSFileCoordinator.ReadingOptions
    }

    private let lock = NSLock()
    private var outcomesByPath: [String: [Outcome]]
    private var storedRequests: [Request] = []

    init(outcomesByPath: [String: [Outcome]]) {
        self.outcomesByPath = outcomesByPath
    }

    var requests: [Request] { lock.withLock { storedRequests } }

    func metadata(
        at url: URL,
        options: NSFileCoordinator.ReadingOptions
    ) throws -> FileProviderPromisedItemMetadata {
        try lock.withLock {
            storedRequests.append(.init(url: url, options: options))
            guard var outcomes = outcomesByPath[url.path], !outcomes.isEmpty else {
                throw FileProviderArchiveStorageError.lookupUnavailable
            }
            let outcome = outcomes.count == 1 ? outcomes[0] : outcomes.removeFirst()
            outcomesByPath[url.path] = outcomes
            switch outcome {
            case .metadata(let metadata): return metadata
            case .failure(let error): throw error
            }
        }
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    equals expected: FileProviderArchiveStorageError,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("expected \(expected)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? FileProviderArchiveStorageError, expected, file: file, line: line)
    }
}

private actor PollOutcomeProbe {
    private var outcomes: [Bool]
    private(set) var count = 0

    init(outcomes: [Bool]) {
        self.outcomes = outcomes
    }

    func next() -> Bool {
        count += 1
        return outcomes.isEmpty ? false : outcomes.removeFirst()
    }
}

private actor PollDelayRecorder {
    private(set) var delays: [Duration] = []

    func record(_ delay: Duration) {
        delays.append(delay)
    }
}
