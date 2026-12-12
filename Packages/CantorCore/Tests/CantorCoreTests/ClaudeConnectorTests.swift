@testable import CantorCore
import XCTest

final class ClaudeConnectorTests: XCTestCase {
    private var folder: URL!
    private var store: ConnectorStore!
    private var tracks: [Track] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("connector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = ConnectorStore(support: folder)
        tracks = ["Am Fost Salvat", "Oștirile Cerești", "Oștirile Cerești - Instrumental", "Psalm 103 (Bless the Lord)"].map { title in
            var track = Track(files: [TrackFile(path: "/music/\(title).wav", locality: .local)], title: title, durationSec: 125)
            track.tags = ["choir"]
            return track
        }
        try JSONFile<Library>(url: folder.appendingPathComponent("library.json")).save(Library(tracks: tracks))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func connector(open: Bool = true) -> ClaudeConnector {
        ClaudeConnector(store: store, version: "1.0") { open }
    }

    private func send(_ method: String, _ params: [String: Any] = [:], open: Bool = true) throws -> [String: Any] {
        let line = String(decoding: try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 7, "method": method, "params": params]), as: UTF8.self)
        let reply = try XCTUnwrap(connector(open: open).respond(to: line))
        XCTAssertFalse(reply.contains("\n"), "one message per line")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        XCTAssertEqual(object["id"] as? Int, 7)
        return object
    }

    /// A tool's answer, decoded from its text, and whether it was an error.
    private func call(_ tool: String, _ arguments: [String: Any] = [:], open: Bool = true) throws -> (value: [String: Any], text: String, isError: Bool) {
        let result = try XCTUnwrap(try send("tools/call", ["name": tool, "arguments": arguments], open: open)["result"] as? [String: Any])
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        let value = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        return (value, text, result["isError"] as? Bool ?? false)
    }

    private func titles(_ value: [String: Any], _ key: String) -> [String] {
        (value[key] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
    }

    func testInitializeNamesTheServerAndEchoesTheVersion() throws {
        let result = try XCTUnwrap(try send("initialize", ["protocolVersion": "2025-03-26"])["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-03-26")
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "cantator")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
    }

    func testNotificationsAndBlankLinesGetNoReply() {
        XCTAssertNil(connector().respond(to: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNil(connector().respond(to: "  "))
    }

    func testUnknownMethodIsAnError() throws {
        XCTAssertEqual((try send("resources/list")["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testToolsListHasTheThreeTools() throws {
        let tools = try XCTUnwrap((try send("tools/list")["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["list_songs", "get_queue", "set_queue"])
    }

    func testListSongsFindsWithoutDiacritics() throws {
        XCTAssertEqual(titles(try call("list_songs").value, "songs").count, 4)
        XCTAssertEqual(titles(try call("list_songs", ["query": "ostirile ceresti"]).value, "songs"), ["Oștirile Cerești", "Oștirile Cerești - Instrumental"])
        XCTAssertEqual(titles(try call("list_songs", ["query": "OSTIRILE instrumental"]).value, "songs"), ["Oștirile Cerești - Instrumental"])
    }

    func testListSongsFallsBackToAnyWord() throws {
        XCTAssertEqual(titles(try call("list_songs", ["query": "psalm 104 bless"]).value, "songs"), ["Psalm 103 (Bless the Lord)"])
        XCTAssertEqual(titles(try call("list_songs", ["query": "nothing like it"]).value, "songs"), [])
    }

    func testListSongsLeavesOutExcludedTracksAndFiltersByTag() throws {
        var library = Library(tracks: tracks)
        library.tracks[0].exclusion = Exclusion(reason: "stem", byOperator: true)
        library.tracks[1].tags = ["special"]
        try JSONFile<Library>(url: folder.appendingPathComponent("library.json")).save(library)
        XCTAssertEqual(titles(try call("list_songs").value, "songs").count, 3)
        XCTAssertEqual(titles(try call("list_songs", ["tag": "Special"]).value, "songs"), ["Oștirile Cerești"])
    }

    func testSetQueueLeavesARequestInOrderForTheApp() throws {
        let ids = [tracks[3].id, tracks[0].id]
        let answer = try call("set_queue", ["song_ids": ids.map(\.uuidString) + [ids[0].uuidString]])
        XCTAssertFalse(answer.isError)
        XCTAssertEqual(titles(answer.value, "queue"), ["Psalm 103 (Bless the Lord)", "Am Fost Salvat"])
        XCTAssertEqual(titles(try call("get_queue").value, "queue"), ["Psalm 103 (Bless the Lord)", "Am Fost Salvat"])
        XCTAssertEqual(store.takeQueueRequest(), ids)
        XCTAssertNil(store.takeQueueRequest(), "taken once")
    }

    func testTakingARequestLeavesNothingBehind() throws {
        try store.requestQueue([tracks[0].id])
        XCTAssertEqual(store.takeQueueRequest(), [tracks[0].id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["library.json"])
        try store.requestQueue([tracks[1].id])
        XCTAssertEqual(store.pendingQueue(), [tracks[1].id], "a later request is a new file")
    }

    func testAppendAddsToTheSavedQueue() throws {
        var settings = AppSettings()
        settings.simpleQueue = [tracks[1].id]
        try JSONFile<AppSettings>(url: folder.appendingPathComponent("settings.json")).save(settings)
        _ = try call("set_queue", ["song_ids": [tracks[0].id.uuidString], "mode": "append"])
        XCTAssertEqual(store.takeQueueRequest(), [tracks[1].id, tracks[0].id])
        _ = try call("set_queue", ["song_ids": [String](), "mode": "replace"])
        XCTAssertEqual(store.takeQueueRequest(), [])
    }

    func testAnUnknownIdQueuesNothing() throws {
        let answer = try call("set_queue", ["song_ids": [tracks[0].id.uuidString, "not-a-song"]])
        XCTAssertTrue(answer.isError)
        XCTAssertTrue(answer.text.contains("not-a-song"))
        XCTAssertNil(store.pendingQueue())
    }

    func testStatusSaysWhereTheQueueShows() throws {
        let closed = try call("set_queue", ["song_ids": [tracks[0].id.uuidString]], open: false).value
        XCTAssertEqual(closed["cantator_is_open"] as? Bool, false)
        XCTAssertEqual(closed["simple_view_is_showing"] as? Bool, false)
        XCTAssertTrue((closed["note"] as? String ?? "").contains("Simple"))
    }

    func testNoLibraryIsAToolError() throws {
        try FileManager.default.removeItem(at: folder.appendingPathComponent("library.json"))
        XCTAssertTrue(try call("list_songs").isError)
    }

    func testTheConnectorNeverChangesTheLibraryOrSettings() throws {
        let library = try Data(contentsOf: folder.appendingPathComponent("library.json"))
        _ = try call("list_songs", ["query": "psalm"])
        _ = try call("set_queue", ["song_ids": [tracks[0].id.uuidString]])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("library.json")), library)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("settings.json").path))
    }
}
