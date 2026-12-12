import Foundation

/// What the connector reads and the one file it writes, all in Cantator's own data folder.
/// It never writes the library or the settings: it leaves the queue it was asked for in a
/// request file, and the app takes it from there, at once if open or when it next opens.
public struct ConnectorStore: Sendable {
    public let support: URL

    public init(support: URL = AppPaths.support) {
        self.support = support
    }

    private var requestURL: URL { support.appendingPathComponent("connector-queue.json") }

    /// Reads a data file without ever moving or repairing it; the app owns that.
    private func read<Value: Decodable>(_ name: String) -> Value? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let url = support.appendingPathComponent(name)
        for candidate in [url, url.appendingPathExtension("bak")] {
            if let data = try? Data(contentsOf: candidate), let value = try? decoder.decode(Value.self, from: data) { return value }
        }
        return nil
    }

    public func library() -> Library? { read("library.json") }
    public func settings() -> AppSettings? { read("settings.json") }

    /// The queue a connector asked for that the app has not taken yet.
    public func pendingQueue() -> [UUID]? {
        guard let data = try? Data(contentsOf: requestURL) else { return nil }
        return try? JSONDecoder().decode([UUID].self, from: data)
    }

    public func requestQueue(_ ids: [UUID]) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try JSONEncoder().encode(ids).write(to: requestURL, options: .atomic)
    }

    /// The app's side: the requested queue, once. Nil when there is none.
    /// The file moves aside before it is read, so a request written meanwhile is a new file, left for next time.
    public func takeQueueRequest() -> [UUID]? {
        let taken = support.appendingPathComponent("connector-queue.taking.json")
        try? FileManager.default.removeItem(at: taken)
        guard (try? FileManager.default.moveItem(at: requestURL, to: taken)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: taken) }
        guard let data = try? Data(contentsOf: taken) else { return nil }
        return try? JSONDecoder().decode([UUID].self, from: data)
    }
}

/// A Model Context Protocol server over standard input and output, for Claude. It can look
/// through the library and fill the Simple view's queue. It cannot arm, play, stop or edit
/// anything: the queue is a list, and only the operator's GO makes sound.
public struct ClaudeConnector: Sendable {
    public static let launchArgument = "--mcp"

    private let store: ConnectorStore
    private let version: String
    private let isAppOpen: @Sendable () -> Bool

    public init(store: ConnectorStore = ConnectorStore(), version: String, isAppOpen: @escaping @Sendable () -> Bool) {
        self.store = store
        self.version = version
        self.isAppOpen = isAppOpen
    }

    /// Serves until Claude closes the pipe. One JSON message per line, each way.
    public func run() {
        while let line = readLine(strippingNewline: true) {
            guard let reply = respond(to: line) else { continue }
            FileHandle.standardOutput.write(Data((reply + "\n").utf8))
        }
    }

    /// The reply to one message, or nil for a notification or a blank line.
    public func respond(to line: String) -> String? {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            return Self.encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
        }
        // No id: a notification, which gets no reply.
        guard let id = message["id"], !(id is NSNull) else { return nil }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        func result(_ value: Any) -> String { Self.encode(["jsonrpc": "2.0", "id": id, "result": value]) }
        switch method {
        case "initialize":
            return result([
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "cantator", "title": "Cantator", "version": version],
                "instructions": Self.instructions,
            ])
        case "ping":
            return result([String: Any]())
        case "tools/list":
            return result(["tools": Self.tools])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let value = try call(name, arguments)
                return result(["content": [["type": "text", "text": Self.encode(value, pretty: true)]]])
            } catch {
                return result(["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
            }
        default:
            return Self.encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }

    // MARK: Tools

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static let instructions = """
    Cantator plays backing tracks in a church service. This connector reads its song library and fills \
    the queue of its Simple view. It cannot play, arm or stop anything, and it cannot change songs.
    When the user gives a list of songs, typed or as a picture, read the titles off it in order, find each \
    one with list_songs, then call set_queue once with the ids in the list's order. Titles are often \
    Romanian, written with or without diacritics, and a list may shorten or reword them; a song may have \
    several versions (for example an instrumental). When a line has no match, or more than one likely \
    match, say so and ask rather than guess. After set_queue, tell the user what was queued and what was left out.
    """

    private static let tools: [[String: Any]] = [
        [
            "name": "list_songs",
            "title": "List songs",
            "description": "Songs in the Cantator library that can be played. With no query, every song, by title. With a query, songs whose title or file name has every word of it, ignoring case and accents; if none has every word, songs with any of the words, best first. Each song has the id that set_queue takes.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Words from the title. Leave out to list every song."],
                    "tag": ["type": "string", "description": "Only songs with this tag, as list_songs returns tags."],
                    "limit": ["type": "integer", "description": "The most songs to return. 200 unless given."],
                ],
            ],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "get_queue",
            "title": "Read the queue",
            "description": "The songs in the Simple view's queue, in order.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "set_queue",
            "title": "Load the queue",
            "description": "Puts songs in the Simple view's queue, in the order given. Nothing plays: the operator picks a queued song, then presses Arm and GO. Replaces the queue unless mode is append. A song is in the queue once.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "song_ids": ["type": "array", "items": ["type": "string"], "description": "Song ids from list_songs, in playing order. An empty list with mode replace clears the queue."],
                    "mode": ["type": "string", "enum": ["replace", "append"], "description": "replace (default) or append to the end."],
                ],
                "required": ["song_ids"],
            ],
            "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true],
        ],
    ]

    private func songs() throws -> [Track] {
        guard let library = store.library() else { throw Failure("Cantator has no library yet. Open Cantator and add a folder of songs first.") }
        return library.playbackTracks.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private func currentQueue() -> [UUID] {
        store.pendingQueue() ?? store.settings()?.simpleQueue ?? []
    }

    private func call(_ name: String, _ arguments: [String: Any]) throws -> [String: Any] {
        switch name {
        case "list_songs":
            var found = try songs()
            let total = found.count
            if let tag = (arguments["tag"] as? String).map(Self.fold), !tag.isEmpty {
                found = found.filter { track in track.tags.contains { Self.fold($0) == tag || Self.fold(PlaybackCategory.display($0)) == tag } }
            }
            if let query = arguments["query"] as? String { found = Self.search(found, query) }
            let limit = max(1, (arguments["limit"] as? Int) ?? 200)
            return [
                "songs": found.prefix(limit).map(Self.describe),
                "matched": found.count,
                "songs_in_library": total,
            ]
        case "get_queue":
            let byID = Dictionary(try songs().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return ["queue": currentQueue().compactMap { byID[$0] }.map(Self.describe)].merging(status()) { a, _ in a }
        case "set_queue":
            guard let raw = arguments["song_ids"] as? [String] else { throw Failure("song_ids must be a list of song ids from list_songs.") }
            let mode = arguments["mode"] as? String ?? "replace"
            guard mode == "replace" || mode == "append" else { throw Failure("mode must be replace or append.") }
            let byID = Dictionary(try songs().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var unknown: [String] = []
            var queue = mode == "append" ? currentQueue().filter { byID[$0] != nil } : []
            for text in raw {
                guard let id = UUID(uuidString: text), byID[id] != nil else {
                    unknown.append(text)
                    continue
                }
                if !queue.contains(id) { queue.append(id) }
            }
            // A bad id means a line of the list would silently go missing, so nothing is loaded.
            guard unknown.isEmpty else {
                throw Failure("Nothing was queued: these are not ids of songs in the library: \(unknown.joined(separator: ", ")). Use the ids list_songs returns.")
            }
            try store.requestQueue(queue)
            return ["queue": queue.compactMap { byID[$0] }.map(Self.describe)].merging(status()) { a, _ in a }
        default:
            throw Failure("Unknown tool: \(name)")
        }
    }

    /// Where the queue will show, so Claude can tell the user what to look for.
    private func status() -> [String: Any] {
        let open = isAppOpen()
        let simple = store.settings()?.operatorMode == .simple
        var note = open ? "Cantator is open and shows the queue within a second." : "Cantator is not open. The queue will be there when it opens."
        if !simple { note += " The queue is in the Simple view: choose Simple at the top of the window." }
        return ["cantator_is_open": open, "simple_view_is_showing": simple, "note": note]
    }

    private static func describe(_ track: Track) -> [String: Any] {
        var song: [String: Any] = [
            "id": track.id.uuidString,
            "title": track.title,
            "length": length((track.endSec ?? track.durationSec) - track.startSec),
            "tags": track.tags.map(PlaybackCategory.display),
            "file": track.primaryFilename,
        ]
        if !track.isLocal { song["warning"] = "The file is not on this Mac right now, so it cannot be played until it is." }
        return song
    }

    private static func length(_ seconds: Double) -> String {
        let whole = max(Int(seconds.rounded()), 0)
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
    }

    private static func words(_ text: String) -> [String] {
        fold(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Every word, else any word with the most words first. Order within a rank stays by title.
    static func search(_ tracks: [Track], _ query: String) -> [Track] {
        let wanted = words(query)
        guard !wanted.isEmpty else { return tracks }
        let scored = tracks.map { track -> (Track, Int) in
            let text = fold(track.title + " " + track.primaryFilename)
            return (track, wanted.count { text.contains($0) })
        }
        let all = scored.filter { $0.1 == wanted.count }
        if !all.isEmpty { return all.map(\.0) }
        return scored.enumerated().filter { $0.element.1 > 0 }
            .sorted { ($0.element.1, -$0.offset) > ($1.element.1, -$1.offset) }
            .map(\.element.0)
    }

    private static func encode(_ value: Any, pretty: Bool = false) -> String {
        let options: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? JSONSerialization.data(withJSONObject: value, options: options)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
