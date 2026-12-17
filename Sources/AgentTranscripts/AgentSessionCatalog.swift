import Foundation

/// One past conversation of an agent, as offered in the "New Task" sheet.
public struct AgentSession: Identifiable, Hashable {
    public let id: String
    public let agentID: String
    /// The agent's own title for the conversation when it keeps one,
    /// otherwise the first thing the user typed.
    public let title: String?
    public let lastUsed: Date
    /// Directory the conversation belongs to. Checked, not trusted from
    /// the folder name: see the note on Claude's path mangling below.
    public let cwd: String
    /// Transcript this was read from.
    public var path: String = ""
    /// True when another process still has the transcript open, which for
    /// Codex means the conversation is running somewhere else and
    /// `codex resume` will refuse it.
    public var isBusy: Bool = false

    public init(
        id: String,
        agentID: String,
        title: String?,
        lastUsed: Date,
        cwd: String,
        path: String = "",
        isBusy: Bool = false
    ) {
        self.id = id
        self.agentID = agentID
        self.title = title
        self.lastUsed = lastUsed
        self.cwd = cwd
        self.path = path
        self.isBusy = isBusy
    }

    public var displayTitle: String {
        guard let title, !title.isEmpty else { return String(id.prefix(8)) }
        return title
    }
}

/// Reads the transcript stores the agent CLIs keep, so a new task can
/// pick up a conversation instead of starting one.
///
/// Everything here is READ-ONLY and best effort: these are private,
/// undocumented, version-fragile formats owned by other tools. A change
/// on their side must degrade to "no sessions offered", never to an
/// error the user has to deal with, which is why every step is a
/// `try?` and every unparseable file is skipped.
///
/// Claude Code, Codex, opencode and Pi are supported. The others were checked
/// against their stores on disk and left out for reasons that are about
/// them, not about effort:
///
/// - **copilot** keeps a directory per session under `session-state/` and
///   its hooks report that same id, but `--resume=<id>` refuses it, so
///   there is nothing here worth listing. See the note in `AgentCatalog`.
///
/// - **gemini** resumes by INDEX (`--resume latest`, `--resume 5`), never
///   by id, so an id read out of its store would not address anything.
///   It does have `--list-sessions`, but an index moves whenever another
///   session is created, and resuming the wrong conversation is worse
///   than not offering the choice.
/// - **antigravity** keeps one SQLite file per conversation plus a
///   `conversation_summaries.db` index, and that index has the right
///   shape: `conversation_id`, `title`, `workspace_uris`. On a real
///   machine those last two columns are empty for every row, so nothing
///   says which folder a conversation belongs to. The path does appear
///   inside each conversation's own blobs, mixed in with every other path
///   the agent touched, which is not a project association. When
///   Antigravity starts filling `workspace_uris` this becomes six lines.
public enum AgentSessionCatalog {

    /// Most recent conversations of `agentID` that belong to `projectPath`.
    ///
    /// Blocking: it stats and reads files. Call it off the main thread.
    /// - Parameter home: where the agents keep their stores. A parameter
    ///   only so a test can point it somewhere it wrote itself: nothing
    ///   in the app passes it.
    public static func recentSessions(
        agentID: String,
        projectPath: String,
        limit: Int = 8,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [AgentSession] {
        switch agentID {
        case "claude": return claudeSessions(projectPath: projectPath, limit: limit, home: home)
        case "codex": return codexSessions(projectPath: projectPath, limit: limit, home: home)
        case "opencode": return opencodeSessions(projectPath: projectPath, limit: limit)
        case "pi": return piSessions(projectPath: projectPath, limit: limit, home: home)
        default: return []
        }
    }

    public static func supportsPicker(agentID: String) -> Bool {
        ["claude", "codex", "opencode", "pi"].contains(agentID)
    }

    // MARK: - Claude Code

    /// `~/.claude/projects/<mangled cwd>/<session-id>.jsonl`, where the
    /// directory name is the path with `/`, `.` and `_` all replaced by
    /// `-`.
    ///
    /// That mangling is LOSSY: `/a/b.c` and `/a/b/c` produce the same
    /// name. It is fine for finding the directory, and useless for
    /// deciding what a transcript belongs to, so the `cwd` recorded
    /// inside each file is what actually filters the list.
    private static func claudeSessions(projectPath: String, limit: Int, home: URL) -> [AgentSession] {
        // Both spellings of the same folder. The name is mangled from the
        // path the agent was started in, and that path may be a symlink:
        // a pane opened on `/tmp/x` has its conversation filed under
        // `-private-tmp-x`, so looking only where the pane says it is
        // finds nothing at all.
        let projects = home.appendingPathComponent(".claude/projects")
        let resolved = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().path
        var files: [URL] = []
        for candidate in Set([projectPath, resolved]) {
            let mangled = candidate
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ".", with: "-")
                .replacingOccurrences(of: "_", with: "-")
            let dir = projects.appendingPathComponent(mangled)
            files += (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        }
        guard !files.isEmpty else { return [] }

        let transcripts = files
            .filter { $0.pathExtension == "jsonl" }
            .compactMap { url -> (URL, Date)? in
                guard let date = modificationDate(url) else { return nil }
                return (url, date)
            }
            .sorted { $0.1 > $1.1 }
            // Read a bounded number: an active project has dozens of
            // transcripts and the newest is the only one anybody scrolls to.
            .prefix(limit * 2)

        var out: [AgentSession] = []
        for (url, date) in transcripts {
            let id = url.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: id) != nil else { continue }
            let head = readChunk(url, fromStart: true, bytes: 48_000)
            guard let cwd = firstStringValue(in: head, key: "cwd") else { continue }
            guard samePath(cwd, projectPath) else { continue }
            // `ai-title` lines are written as the conversation goes, so the
            // useful one is near the END of the file.
            let tail = readChunk(url, fromStart: false, bytes: 48_000)
            let title = lastStringValue(in: tail, key: "aiTitle")
                ?? firstUserMessage(in: head)
            out.append(AgentSession(
                id: id,
                agentID: "claude",
                title: title,
                lastUsed: date,
                cwd: cwd,
                path: url.path
            ))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: - Codex

    /// `~/.codex/sessions/YYYY/MM/DD/rollout-<stamp>-<uuid>.jsonl`, whose
    /// FIRST line is a `session_meta` record carrying both the id and the
    /// cwd. `~/.codex/session_index.jsonl` has nicer titles but is
    /// incomplete (16 entries against 227 rollouts here), so it is used
    /// only to decorate what the rollouts already found.
    private static func codexSessions(projectPath: String, limit: Int, home: URL) -> [AgentSession] {
        let root = home.appendingPathComponent(".codex/sessions")
        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var candidates: [(URL, Date)] = []
        for case let url as URL in walker {
            guard url.pathExtension == "jsonl",
                  url.lastPathComponent.hasPrefix("rollout-"),
                  let date = modificationDate(url) else { continue }
            candidates.append((url, date))
        }
        candidates.sort { $0.1 > $1.1 }

        let titles = codexIndexTitles()
        var out: [AgentSession] = []
        for (url, date) in candidates.prefix(limit * 6) {
            let head = readChunk(url, fromStart: true, bytes: 8_000)
            guard let cwd = firstStringValue(in: head, key: "cwd"),
                  samePath(cwd, projectPath),
                  let id = firstStringValue(in: head, key: "session_id") else { continue }
            out.append(AgentSession(
                id: id,
                agentID: "codex",
                title: titles[id],
                lastUsed: date,
                cwd: cwd,
                path: url.path
            ))
            if out.count >= limit { break }
        }

        // A conversation that is open somewhere else cannot be resumed:
        // `codex resume` answers "thread … already has an active writer"
        // and leaves the user with a dead pane. Offering it and letting it
        // fail is worse than not offering it, so the ones still held open
        // are marked here and the picker leaves them out.
        let held = openFiles(out.map(\.path))
        guard !held.isEmpty else { return out }
        return out.map { session in
            var copy = session
            copy.isBusy = held.contains(session.path)
            return copy
        }
    }

    /// Which of `paths` some process currently has open.
    ///
    /// One `lsof` over the explicit list, never a scan of the whole
    /// machine, and killed if it does not answer quickly: this runs while
    /// the user waits for a sheet to fill in, and an empty answer only
    /// costs an entry that should have been hidden.
    private static func openFiles(_ paths: [String]) -> Set<String> {
        let candidates = paths.filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        // `-F n` prints one field per line: names come through as `n<path>`.
        process.arguments = ["-F", "n", "--"] + candidates
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return []
        }
        let deadline = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: deadline)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()

        // lsof exits non-zero when none of the files are open, which is a
        // perfectly good answer, so the status is not checked.
        let wanted = Set(candidates)
        var out: Set<String> = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard line.first == "n" else { continue }
            let name = String(line.dropFirst())
            if wanted.contains(name) { out.insert(name) }
        }
        return out
    }

    private static func codexIndexTitles() -> [String: String] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/session_index.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["id"] as? String else { continue }
            if let name = object["thread_name"] as? String, !name.isEmpty { out[id] = name }
        }
        return out
    }

    // MARK: - Pi

    /// `~/.pi/agent/sessions/--<cwd>--/<iso>_<id>.jsonl`, whose first line
    /// is a `session` header with the id and the cwd. The title is the
    /// name `/name` gave it (a `session_info` entry, the newest wins),
    /// else the first thing the user typed.
    private static func piSessions(projectPath: String, limit: Int, home: URL) -> [AgentSession] {
        let root = TranscriptReader.piSessionsRoot(home: home)
        let resolved = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().path
        var files: [URL] = []
        for candidate in Set([projectPath, resolved]) {
            let dir = root.appendingPathComponent(TranscriptReader.piSessionFolder(cwd: candidate))
            files += (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        }
        let transcripts = files
            .filter { $0.pathExtension == "jsonl" }
            .compactMap { url -> (URL, Date)? in
                guard let date = modificationDate(url) else { return nil }
                return (url, date)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit * 2)

        var out: [AgentSession] = []
        for (url, date) in transcripts {
            let head = readChunk(url, fromStart: true, bytes: 48_000)
            guard let header = head.split(separator: "\n").first,
                  let data = header.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["type"] as? String) == "session",
                  let id = object["id"] as? String, !id.isEmpty,
                  let cwd = object["cwd"] as? String,
                  samePath(cwd, projectPath) else { continue }
            let tail = readChunk(url, fromStart: false, bytes: 48_000)
            let title = piSessionName(in: tail) ?? piSessionName(in: head) ?? piFirstUserMessage(in: head)
            out.append(AgentSession(
                id: id,
                agentID: "pi",
                title: title,
                lastUsed: date,
                cwd: cwd,
                path: url.path
            ))
            if out.count >= limit { break }
        }
        return out
    }

    private static func piSessionName(in text: String) -> String? {
        var found: String?
        for line in text.split(separator: "\n") where line.contains("\"session_info\"") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["type"] as? String) == "session_info" else { continue }
            let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            // A name set to nothing clears the one before it.
            found = (name?.isEmpty == false) ? name : nil
        }
        return found
    }

    private static func piFirstUserMessage(in text: String) -> String? {
        for line in text.split(separator: "\n") where line.contains("\"user\"") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["type"] as? String) == "message",
                  let message = object["message"] as? [String: Any],
                  (message["role"] as? String) == "user" else { continue }
            if let content = message["content"] as? String { return summarize(content) }
            if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks where (block["type"] as? String) == "text" {
                    if let text = block["text"] as? String, !text.isEmpty { return summarize(text) }
                }
            }
        }
        return nil
    }

    // MARK: - opencode

    /// `~/.local/share/opencode/opencode.db`, table `session`, which
    /// carries the id, the title opencode wrote itself, the directory the
    /// conversation ran in and when it was last touched.
    ///
    /// Read through `/usr/bin/sqlite3 -readonly`, not by linking the
    /// library: opencode keeps the database open with a write-ahead log
    /// while it runs, and a read-only connection through the command line
    /// tool is the shortest way to look at it without holding a lock of
    /// our own. Archived conversations are left out, because opencode
    /// hides them too.
    private static func opencodeSessions(projectPath: String, limit: Int) -> [AgentSession] {
        let db = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/opencode.db")
        guard FileManager.default.fileExists(atPath: db.path) else { return [] }
        // A generous window, then filtered by directory here: matching
        // paths in SQL would miss the ones that differ only by a symlink.
        let query = """
        SELECT id, title, directory, time_updated FROM session \
        WHERE time_archived IS NULL ORDER BY time_updated DESC LIMIT 400
        """
        guard let rows = sqliteRows(db: db.path, query: query) else { return [] }

        var out: [AgentSession] = []
        for row in rows {
            guard let id = row["id"] as? String,
                  let directory = row["directory"] as? String,
                  samePath(directory, projectPath) else { continue }
            let millis = (row["time_updated"] as? NSNumber)?.doubleValue ?? 0
            let title = (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            out.append(AgentSession(
                id: id,
                agentID: "opencode",
                title: title,
                lastUsed: Date(timeIntervalSince1970: millis / 1000),
                cwd: directory
            ))
            if out.count >= limit { break }
        }
        return out
    }

    /// Rows of a query, run through the system `sqlite3` in read-only
    /// mode. Nil when the tool is missing or the database refuses.
    /// Internal rather than private since the transcript reader needs the
    /// same read-only query runner for opencode, and two copies of a
    /// subprocess with a timeout is one copy too many.
    static func sqliteRows(db: String, query: String) -> [[String: Any]]? {
        let tool = "/usr/bin/sqlite3"
        guard FileManager.default.isExecutableFile(atPath: tool) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-readonly", "-json", db, query]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: deadline)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        guard process.terminationStatus == 0, !data.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    // MARK: - Reading helpers

    private static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Reads at most `bytes` from either end of a file. Transcripts run to
    /// megabytes (7 MB for an active one here), so they are never read whole.
    private static func readChunk(_ url: URL, fromStart: Bool, bytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let length = UInt64(bytes)
        let offset: UInt64 = fromStart ? 0 : (size > length ? size - length : 0)
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.read(upToCount: bytes) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// First value of `key` across the JSON lines in `text`.
    ///
    /// Line-by-line rather than one big parse: these files are JSONL with
    /// heterogeneous record types, and a chunk read from the middle of one
    /// starts and ends mid-line.
    private static func firstStringValue(in text: String, key: String) -> String? {
        for line in text.split(separator: "\n") {
            guard let value = stringValue(in: line, key: key) else { continue }
            return value
        }
        return nil
    }

    private static func lastStringValue(in text: String, key: String) -> String? {
        var found: String?
        for line in text.split(separator: "\n") {
            if let value = stringValue(in: line, key: key) { found = value }
        }
        return found
    }

    private static func stringValue(in line: Substring, key: String) -> String? {
        guard line.contains("\"\(key)\"") else { return nil }
        if let data = line.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let value = object[key] as? String, !value.isEmpty { return value }
            // Codex nests session_meta fields one level down.
            if let payload = object["payload"] as? [String: Any],
               let value = payload[key] as? String, !value.isEmpty {
                return value
            }
            return nil
        }
        // The line did not parse, which for these files means it was cut
        // rather than malformed. Codex writes its entire system prompt
        // into the `session_meta` record, so that first line runs to tens
        // of kilobytes (48 KB here) while the bounded read takes far less:
        // every Codex conversation was being dropped for want of the two
        // fields that sit in its first 250 bytes. Read them off the text.
        return scanQuotedValue(in: line, key: key)
    }

    /// Value of `"key": "…"` read straight from the text, for a line that
    /// is valid JSON only up to the point where it was truncated.
    ///
    /// Deliberately narrow: string values only, first occurrence wins, and
    /// nothing is inferred about the structure around it. It exists to
    /// rescue a cut record, not to be a second JSON parser.
    ///
    /// Internal rather than private so the tests can reach it: everything
    /// else here reads the user's own home directory, which is not
    /// something a test can stand on.
    static func scanQuotedValue(in line: Substring, key: String) -> String? {
        guard let keyRange = line.range(of: "\"\(key)\"") else { return nil }
        var index = keyRange.upperBound
        // Skip the separator: whitespace, then the colon, then whitespace.
        while index < line.endIndex, line[index] == " " { index = line.index(after: index) }
        guard index < line.endIndex, line[index] == ":" else { return nil }
        index = line.index(after: index)
        while index < line.endIndex, line[index] == " " { index = line.index(after: index) }
        guard index < line.endIndex, line[index] == "\"" else { return nil }
        index = line.index(after: index)

        var out = ""
        var escaped = false
        while index < line.endIndex {
            let character = line[index]
            if escaped {
                // Only the escapes these files actually contain in a path
                // or an id. Anything else is passed through as written.
                switch character {
                case "n": out.append("\n")
                case "t": out.append("\t")
                default: out.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                return out.isEmpty ? nil : out
            } else {
                out.append(character)
            }
            index = line.index(after: index)
        }
        // Ran off the end of the truncated line without closing the quote.
        return nil
    }

    /// First thing the user typed, as a fallback title.
    private static func firstUserMessage(in text: String) -> String? {
        for line in text.split(separator: "\n") {
            guard line.contains("\"type\":\"user\""),
                  let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = object["message"] as? [String: Any] else { continue }
            if let content = message["content"] as? String {
                return summarize(content)
            }
            if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    if let text = block["text"] as? String, !text.isEmpty { return summarize(text) }
                }
            }
        }
        return nil
    }

    private static func summarize(_ text: String) -> String? {
        let firstLine = text
            .split(separator: "\n")
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let firstLine else { return nil }
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 70 ? String(trimmed.prefix(70)) + "…" : trimmed
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).standardizedFileURL.resolvingSymlinksInPath().path
            == URL(fileURLWithPath: b).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
