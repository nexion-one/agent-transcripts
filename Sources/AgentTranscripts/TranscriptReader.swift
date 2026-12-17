import CryptoKit
import Foundation

/// Reading what an agent actually said, from the file it writes it in.
///
/// The alternative is reading its screen, and a screen is the wrong
/// source: an agent TUI redraws in place, so what is left on it is not
/// what was said. Measured on 26 August 2026, an agent answered a
/// question twice and the screen showed an empty input box both times;
/// the answer was in the raw output, shredded between spinner frames and
/// colour instructions, where no search for a contiguous phrase could
/// find it either.
///
/// The transcript has none of those problems: one JSON object per line,
/// in order, with roles. It is also somebody else's private format, so
/// everything here is best effort and read-only: an unparseable line is
/// skipped, never an error, and a format that changes degrades to "no
/// turns" rather than to a crash.
public enum TranscriptReader {

    /// One thing somebody said.
    public struct Turn: Equatable {
        public let role: String
        public let text: String

        public init(role: String, text: String) {
            self.role = role
            self.text = text
        }
    }

    /// Turns out of a JSONL transcript, oldest first.
    ///
    /// Handles the two formats worth handling, which are the two we can
    /// read today:
    ///
    /// - **Claude Code**: one line per event, `type` of `assistant` or
    ///   `user`, the words under `message.content[]` in blocks of
    ///   `type: "text"`. Thinking, tool calls and tool results are
    ///   deliberately left out: the question this answers is "what did it
    ///   say", and a tool result is what the machine said back.
    /// - **Codex**: `type: "response_item"` wrapping a `payload` of
    ///   `type: "message"`, whose content blocks carry `input_text` or
    ///   `output_text`.
    ///
    /// A partial last line (the agent is writing while we read) simply
    /// fails to parse and is skipped, and arrives whole on the next look.
    public static func parse(_ text: String) -> [Turn] {
        // Gemini's older files are ONE JSON object holding the whole
        // conversation, not a line per turn. Tried first because a file
        // like that is a single line as far as the loop below is
        // concerned, and it would find nothing in it.
        if let data = text.data(using: .utf8),
           let whole = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let messages = whole["messages"] as? [[String: Any]] {
            return messages.compactMap { geminiTurn($0) }
        }
        var objects: [[String: Any]] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            objects.append(object)
        }
        // Pi writes a tree, not a list: read in file order it would mix
        // abandoned branches into the conversation.
        if objects.contains(where: isPiEntry) {
            return piTurns(objects)
        }
        var turns: [Turn] = []
        for object in objects {
            // Gemini's newer files sometimes rewrite the whole array in
            // one line rather than appending a turn.
            if let set = object["$set"] as? [String: Any],
               let messages = set["messages"] as? [[String: Any]] {
                turns.append(contentsOf: messages.compactMap { geminiTurn($0) })
                continue
            }
            if let turn = claudeTurn(object) ?? codexTurn(object) ?? geminiTurn(object) {
                turns.append(turn)
            }
        }
        return turns
    }

    private static func claudeTurn(_ object: [String: Any]) -> Turn? {
        guard let type = object["type"] as? String,
              type == "assistant" || type == "user",
              let message = object["message"] as? [String: Any] else { return nil }
        // A subagent's turns are written into the SAME file, marked. They
        // are not the agent answering you: a Task that finishes early
        // would otherwise end somebody's wait with a stranger's sentence.
        if (object["isSidechain"] as? Bool) == true { return nil }
        let role = (message["role"] as? String) ?? type
        let text = textFromContent(message["content"], keys: ["text"])
        guard !text.isEmpty else { return nil }
        return Turn(role: role, text: text)
    }

    private static func codexTurn(_ object: [String: Any]) -> Turn? {
        guard (object["type"] as? String) == "response_item",
              let payload = object["payload"] as? [String: Any],
              (payload["type"] as? String) == "message",
              let role = payload["role"] as? String else { return nil }
        // The developer role is the harness talking to the model about
        // permissions and environment, not a turn anybody had.
        guard role != "developer" else { return nil }
        let text = textFromContent(payload["content"], keys: ["text"])
        guard !text.isEmpty else { return nil }
        return Turn(role: role, text: text)
    }

    /// Content is a string in the simple case and an array of blocks in
    /// every interesting one.
    private static func textFromContent(_ content: Any?, keys: [String]) -> String {
        if let text = content as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let blocks = content as? [[String: Any]] else { return "" }
        var parts: [String] = []
        for block in blocks {
            let type = block["type"] as? String
            // `text`, `input_text`, `output_text`: the ones that carry
            // words. Everything else in there is machinery.
            //
            // A block with NO type at all counts too, because Gemini
            // writes the user's own words as a bare `{"text": "..."}`:
            // demanding a type dropped every question anybody had ever
            // asked it, and kept only the answers.
            if let type {
                guard type == "text" || type.hasSuffix("_text") else { continue }
            }
            for key in keys {
                if let value = block[key] as? String, !value.isEmpty {
                    parts.append(value)
                }
            }
        }
        return parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Render turns the way an agent reading them wants: who, then what.
    public static func render(_ turns: [Turn], limit: Int?) -> String {
        let kept: [Turn]
        if let limit, limit > 0, turns.count > limit {
            kept = Array(turns.suffix(limit))
        } else {
            kept = turns
        }
        return kept.map { "\($0.role): \($0.text)" }.joined(separator: "\n\n")
    }



    // MARK: - Gemini

    /// Gemini keeps a session file per conversation, and has changed its
    /// shape at least once: the older one is a single JSON object with a
    /// `messages` array, the newer is JSONL whose lines are messages,
    /// with the occasional `{"$set": {"messages": [...]}}` carrying the
    /// whole array at once. Both are handled because both are on disk.
    ///
    /// Its own turns are `type: "gemini"` with the text as a plain
    /// string; the user's are `type: "user"` with `content` as blocks.
    /// `info` and `error` lines are the CLI talking about itself.
    private static func geminiTurn(_ object: [String: Any]) -> Turn? {
        guard let type = object["type"] as? String else { return nil }
        switch type {
        case "user":
            let text = textFromContent(object["content"], keys: ["text"])
            guard !text.isEmpty else { return nil }
            return Turn(role: "user", text: text)
        case "gemini", "assistant", "model":
            if let text = object["content"] as? String, !text.isEmpty {
                return Turn(role: "assistant", text: text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let text = textFromContent(object["content"], keys: ["text"])
            guard !text.isEmpty else { return nil }
            return Turn(role: "assistant", text: text)
        default:
            return nil
        }
    }

    /// Gemini files its chats under a hash of the folder it was started
    /// in, which is a plain sha256 of the path (checked against this
    /// machine's own directories rather than assumed).
    static func geminiProjectHash(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Pi

    /// Pi files a session as `<agentDir>/sessions/--<cwd>--/<iso>_<id>.jsonl`:
    /// a `session` header line, then entries that each carry an `id` and
    /// the `parentId` they follow. `/tree` and `/fork` move back to an
    /// earlier entry and write on from there, so the file holds every
    /// branch ever taken, and the conversation is only the path from the
    /// newest entry back to the root.
    static func isPiEntry(_ object: [String: Any]) -> Bool {
        guard object["type"] is String, object["id"] is String else { return false }
        // `parentId` is null on a root, which is still the key being there.
        return object.keys.contains("parentId")
    }

    /// Turns on the active branch, oldest first.
    ///
    /// The leaf is the last entry in the file, which is also what Pi
    /// takes when it loads one. A tail of a long file, or the part
    /// appended since the last look, may not reach the root: the walk
    /// stops where the parent is not in hand, which is the right answer
    /// for both.
    ///
    /// Compaction entries are left out rather than standing in for the
    /// messages they absorbed: those messages are still on the path, and
    /// what was said is the question here, not what the model remembers.
    static func piTurns(_ objects: [[String: Any]]) -> [Turn] {
        var byID: [String: [String: Any]] = [:]
        var leaf: String?
        for object in objects where isPiEntry(object) {
            guard let id = object["id"] as? String else { continue }
            byID[id] = object
            leaf = id
        }
        var path: [[String: Any]] = []
        var seen: Set<String> = []
        var cursor = leaf
        while let id = cursor, !seen.contains(id), let entry = byID[id] {
            seen.insert(id)
            path.append(entry)
            cursor = entry["parentId"] as? String
        }
        return path.reversed().compactMap(piTurn)
    }

    private static func piTurn(_ entry: [String: Any]) -> Turn? {
        guard (entry["type"] as? String) == "message",
              let message = entry["message"] as? [String: Any],
              let role = message["role"] as? String,
              role == "user" || role == "assistant" else { return nil }
        // Thinking and tool calls are blocks of their own type, so only
        // the words come through, as for the other agents.
        let text = textFromContent(message["content"], keys: ["text"])
        guard !text.isEmpty else { return nil }
        return Turn(role: role, text: text)
    }

    /// The folder Pi files a directory's sessions in: the leading
    /// separator dropped, every `/`, `\` and `:` turned into `-`, the
    /// whole wrapped in `--`. Pi resolves the path but does not follow
    /// symlinks, so callers try both spellings.
    static func piSessionFolder(cwd: String) -> String {
        var path = cwd
        if let first = path.first, first == "/" || first == "\\" { path.removeFirst() }
        let safe = String(path.map { $0 == "/" || $0 == "\\" || $0 == ":" ? "-" : $0 })
        return "--\(safe)--"
    }

    /// Where Pi keeps its sessions: `PI_CODING_AGENT_DIR` when the app was
    /// started with it, `~/.pi/agent` otherwise.
    static func piSessionsRoot(home: URL) -> URL {
        if let custom = ProcessInfo.processInfo.environment["PI_CODING_AGENT_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
                .appendingPathComponent("sessions")
        }
        return home.appendingPathComponent(".pi/agent/sessions")
    }

    /// Whether a path is one of Pi's session files.
    static func isPiSessionPath(_ path: String) -> Bool {
        path.hasSuffix(".jsonl") && path.contains("/sessions/--")
    }

    // MARK: - opencode

    /// opencode keeps its conversations in SQLite rather than in files:
    /// a `session` row per conversation with the directory it belongs
    /// to, `message` rows carrying the role, and `part` rows carrying the
    /// words. Read-only, through the same runner the session catalogue
    /// uses.
    static func opencodeDatabase() -> String? {
        let db = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/opencode.db").path
        return FileManager.default.fileExists(atPath: db) ? db : nil
    }

    static func opencodeSessionID(cwd: String) -> String? {
        guard let db = opencodeDatabase() else { return nil }
        // Both spellings: opencode records the resolved path, and a pane
        // opened on /tmp is really on /private/tmp.
        let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        let quoted = Set([cwd, resolved])
            .map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }
            .joined(separator: ",")
        let query = "SELECT id FROM session WHERE directory IN (\(quoted)) ORDER BY time_updated DESC LIMIT 1;"
        return (AgentSessionCatalog.sqliteRows(db: db, query: query)?.first?["id"]) as? String
    }

    /// Turns of an opencode session, optionally only those written after
    /// a moment, which is how "has it answered since I asked" is asked of
    /// a database instead of a file offset.
    static func opencodeTurns(sessionID: String, after: Int64 = 0) -> [Turn] {
        guard let db = opencodeDatabase() else { return [] }
        let safeID = sessionID.replacingOccurrences(of: "'", with: "''")
        let query = """
        SELECT m.data AS message, p.data AS part, p.time_created AS at \
        FROM part p JOIN message m ON m.id = p.message_id \
        WHERE p.session_id = '\(safeID)' AND p.time_created > \(after) \
        ORDER BY p.time_created ASC;
        """
        guard let rows = AgentSessionCatalog.sqliteRows(db: db, query: query) else { return [] }
        var turns: [Turn] = []
        for row in rows {
            guard let partJSON = row["part"] as? String,
                  let partData = partJSON.data(using: .utf8),
                  let part = try? JSONSerialization.jsonObject(with: partData) as? [String: Any],
                  (part["type"] as? String) == "text",
                  let text = part["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            var role = "assistant"
            if let messageJSON = row["message"] as? String,
               let messageData = messageJSON.data(using: .utf8),
               let message = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
               let found = message["role"] as? String {
                role = found
            }
            turns.append(Turn(role: role, text: text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return turns
    }

    /// The high-water mark of what has been written, for "anything new
    /// since I looked".
    static func opencodeMark(sessionID: String) -> Int64 {
        guard let db = opencodeDatabase() else { return 0 }
        let safeID = sessionID.replacingOccurrences(of: "'", with: "''")
        let query = "SELECT MAX(time_created) AS m FROM part WHERE session_id = '\(safeID)';"
        guard let row = AgentSessionCatalog.sqliteRows(db: db, query: query)?.first else { return 0 }
        if let value = row["m"] as? Int64 { return value }
        if let value = row["m"] as? Int { return Int64(value) }
        if let value = row["m"] as? Double { return Int64(value) }
        return 0
    }

    // MARK: - What a pane's conversation is, and where

    /// Where a pane's conversation lives.
    ///
    /// Not always a file: opencode keeps its own in SQLite, so "the
    /// transcript" is a session id and a database rather than a path.
    /// Everything above this line reads text; this is what says where
    /// the text comes from.
    public enum Source: Equatable {
        case file(String)
        case opencode(sessionID: String)

        /// What to show a caller who asks where the answer came from.
        public var describedPath: String {
            switch self {
            case .file(let path): return path
            case .opencode(let id): return "opencode:\(id)"
            }
        }
    }

    /// The conversation of a pane running `agentName` in `cwd`.
    ///
    /// `how` is part of the answer, not decoration: `by-id` is the exact
    /// conversation, `by-folder` is the most recent one in that
    /// directory, which is a guess when two agents share it.
    public static func locateSource(agentName: String?, sessionID: String?, cwd: String) -> (source: Source, how: String)? {
        switch (agentName ?? "").lowercased() {
        case "claude", "codex", "pi":
            return locate(agentName: agentName, sessionID: sessionID, cwd: cwd)
                .map { (.file($0.path), $0.how) }

        case "gemini":
            // Filed under a sha256 of the directory it was started in.
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/tmp")
            let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            for spelling in [cwd, resolved] {
                let chats = dir
                    .appendingPathComponent(geminiProjectHash(spelling))
                    .appendingPathComponent("chats")
                if let id = sessionID, !id.isEmpty {
                    let matching = (try? FileManager.default.contentsOfDirectory(atPath: chats.path))?
                        .first { $0.contains(id) }
                    if let matching {
                        return (.file(chats.appendingPathComponent(matching).path), "by-id")
                    }
                }
                if let newest = newestFile(in: chats, extensions: ["json", "jsonl"]) {
                    return (.file(newest), "by-folder")
                }
            }
            return nil

        case "opencode":
            if let id = sessionID, !id.isEmpty { return (.opencode(sessionID: id), "by-id") }
            guard let id = opencodeSessionID(cwd: cwd) else { return nil }
            return (.opencode(sessionID: id), "by-folder")

        default:
            return nil
        }
    }

    private static func newestFile(in directory: URL, extensions: [String]) -> String? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { extensions.contains($0.pathExtension) }
            .compactMap { url -> (String, Date)? in
                guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate else { return nil }
                return (url.path, date)
            }
            .max(by: { $0.1 < $1.1 })?.0
    }

    /// Everything said so far, bounded.
    public static func turns(_ source: Source, maxBytes: Int) -> [Turn] {
        switch source {
        case .file(let path):
            guard let text = tail(path: path, maxBytes: maxBytes) else { return [] }
            return parse(text)
        case .opencode(let id):
            return opencodeTurns(sessionID: id)
        }
    }

    /// A mark to come back to: where the file ended, or when the last
    /// thing was written to the database.
    public static func mark(_ source: Source) -> UInt64 {
        switch source {
        case .file(let path): return size(path: path)
        case .opencode(let id): return UInt64(max(0, opencodeMark(sessionID: id)))
        }
    }

    /// What was said after that mark, and the mark to use next time.
    public static func appended(_ source: Source, after mark: UInt64) -> (turns: [Turn], next: UInt64) {
        switch source {
        case .file(let path):
            let result = turnsAppended(path: path, after: mark)
            return (result.turns, result.readTo)
        case .opencode(let id):
            let turns = opencodeTurns(sessionID: id, after: Int64(mark))
            // The database's own clock is the mark: the newest thing read
            // is where the next look starts.
            return (turns, max(mark, UInt64(max(0, opencodeMark(sessionID: id)))))
        }
    }

    // MARK: - Finding the file

    /// Where an agent's transcript is, when its hooks have not said.
    ///
    /// The hook path is exact and arrives with the first turn; before
    /// that, a caller asking to read a pane would be told there is
    /// nothing to read, which is a poor answer about an agent that is
    /// plainly running. So: derive it.
    ///
    /// Claude Code files a conversation under a folder named after the
    /// directory it was started in, with every `/`, `.` and `_` turned
    /// into `-`, and the file named after the conversation id. The path
    /// may be a symlink (`/tmp` is `/private/tmp`), and the agent uses
    /// the resolved spelling, so both are tried.
    ///
    /// The `how` that comes back is not decoration: an id gives the exact
    /// conversation, while a folder gives the most recent one in it,
    /// which is a guess when two agents run in the same directory.
    static func locate(agentName: String?, sessionID: String?, cwd: String) -> (path: String, how: String)? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch (agentName ?? "").lowercased() {
        case "claude":
            let projects = home.appendingPathComponent(".claude/projects")
            let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            var candidates: [URL] = []
            for spelling in Set([cwd, resolved]) {
                let mangled = spelling
                    .replacingOccurrences(of: "/", with: "-")
                    .replacingOccurrences(of: ".", with: "-")
                    .replacingOccurrences(of: "_", with: "-")
                let dir = projects.appendingPathComponent(mangled)
                if let id = sessionID, !id.isEmpty {
                    let exact = dir.appendingPathComponent("\(id).jsonl")
                    if FileManager.default.fileExists(atPath: exact.path) {
                        return (exact.path, "by-id")
                    }
                }
                candidates += (try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
                )) ?? []
            }
            let newest = candidates
                .filter { $0.pathExtension == "jsonl" }
                .compactMap { url -> (URL, Date)? in
                    guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate else { return nil }
                    return (url, date)
                }
                .max(by: { $0.1 < $1.1 })?.0
            return newest.map { ($0.path, "by-folder") }

        case "pi":
            let root = piSessionsRoot(home: home)
            let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            var newest: (String, Date)?
            for spelling in Set([cwd, resolved]) {
                let dir = root.appendingPathComponent(piSessionFolder(cwd: spelling))
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
                )) ?? []
                for url in files where url.pathExtension == "jsonl" {
                    // The id is the part after the timestamp: `<iso>_<id>.jsonl`.
                    if let id = sessionID, !id.isEmpty, url.lastPathComponent.hasSuffix("_\(id).jsonl") {
                        return (url.path, "by-id")
                    }
                    guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate else { continue }
                    if newest == nil || date > newest!.1 { newest = (url.path, date) }
                }
            }
            return newest.map { ($0.0, "by-folder") }

        case "codex":
            // Codex files by date, with the id in the name, so only an id
            // finds it. A folder scan would have to open every file to
            // read its `session_meta.cwd`, which is a lot of reading to
            // answer a question the id answers exactly.
            guard let id = sessionID, !id.isEmpty else { return nil }
            let sessions = home.appendingPathComponent(".codex/sessions")
            guard let walker = FileManager.default.enumerator(
                at: sessions, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { return nil }
            for case let url as URL in walker where url.lastPathComponent.hasSuffix("\(id).jsonl") {
                return (url.path, "by-id")
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: - The file

    /// Read the tail of a transcript, aligned to a line boundary.
    ///
    /// Bounded because a long conversation is megabytes and nobody wants
    /// the whole of it in an answer, and cut at a newline because half a
    /// JSON object parses as nothing.
    static func tail(path: String, maxBytes: Int) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let from = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: from)
        guard let data = try? handle.readToEnd() else { return nil }
        var text = String(decoding: data, as: UTF8.self)
        // Dropped rather than parsed: the first line of a tail is almost
        // always half an object, and a half object is not a turn.
        if from > 0, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return text
    }

    static func size(path: String) -> UInt64 {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64) ?? 0
    }

    /// Most that is read in one look at a growing transcript.
    ///
    /// A single agent turn can write megabytes of tool results, and the
    /// question being asked is only "has it said anything new", so there
    /// is no reason to carry the whole of it into memory. When more than
    /// this arrives between two looks, the newest part is what matters.
    static let appendedReadLimit: UInt64 = 512 * 1024

    /// The turns written after `offset`, and where reading got to.
    ///
    /// The offset comes back so a caller polling a growing file can move
    /// forward instead of re-reading the same tail five times a second,
    /// which is what the first version did: with an agent mid-turn that
    /// was megabytes of re-reading and re-parsing per second, for as long
    /// as the turn lasted.
    ///
    /// It advances only to the last COMPLETE line: the agent may be
    /// halfway through writing the next one, and half an object parses as
    /// nothing now and as a turn a moment later.
    static func turnsAppended(path: String, after offset: UInt64) -> (turns: [Turn], readTo: UInt64) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return ([], offset) }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end > offset else { return ([], offset) }
        var from = offset
        if end - from > appendedReadLimit {
            from = end - appendedReadLimit
        }
        try? handle.seek(toOffset: from)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return ([], offset) }
        var text = String(decoding: data, as: UTF8.self)
        // Skipped when we jumped: the first line of a window into the
        // middle of a file is half an object.
        if from > offset, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        // Where the last complete line ends, in bytes from `from`.
        var readTo = from
        if let lastNewline = text.lastIndex(of: "\n") {
            let complete = String(text[text.startIndex...lastNewline])
            readTo = from + UInt64(complete.utf8.count)
        }
        return (parse(text), max(readTo, offset))
    }
}
