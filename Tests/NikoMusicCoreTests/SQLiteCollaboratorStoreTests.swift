import NikoMusicCore
import XCTest

final class SQLiteCollaboratorStoreTests: XCTestCase {
    func testRoundtripAndDeleteCollaborator() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("collaborator-\(UUID().uuidString).sqlite")
        let store = try SQLiteCollaboratorStore(databaseURL: databaseURL)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let collaborator = Collaborator(displayName: "Jamie")

        try store.upsert(collaborator)

        let loaded = try store.loadAll()
        XCTAssertEqual(loaded.map(\.displayName), ["Jamie"])
        XCTAssertEqual(loaded.map(\.id), [collaborator.id])

        try store.delete(id: collaborator.id)

        XCTAssertTrue(try store.loadAll().isEmpty)
    }
}
