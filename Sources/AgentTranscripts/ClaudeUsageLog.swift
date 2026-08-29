import Foundation

// MARK: - What a breakdown is made of

/// One named share of the total: a model, or a project.
public struct ClaudeUsageSlice: Identifiable, Equatable {
    public var id: String { label }
    public let label: String
    public let tokens: Int

    public init(label: String, tokens: Int) {
        self.label = label
        self.tokens = tokens
    }
}

/// One calendar day's worth of tokens, and which models spent them.
public struct ClaudeUsageDay: Identifiable, Equatable {
    public var id: Date { date }
    public let date: Date
    public let tokens: Int
    /// Keyed by the same label `byModel` uses, so a column and the legend
    /// beside it cannot disagree about what a colour means.
    public let byModel: [String: Int]

    public init(date: Date, tokens: Int, byModel: [String: Int]) {
        self.date = date
        self.tokens = tokens
        self.byModel = byModel
    }
}

/// Where the tokens went, over a window of whole days.
public struct ClaudeUsageBreakdown: Equatable {
    /// How many days the window covers, ending today.
    public let days: Int
    public let total: Int
    public let today: Int
    /// The last seven days, today included.
    public let week: Int
    /// Oldest first, exactly `days` entries, gaps filled with zero.
    public let byDay: [ClaudeUsageDay]
    /// Sorted by tokens, descending.
    public let byModel: [ClaudeUsageSlice]
    public let byProject: [ClaudeUsageSlice]
    /// How many transcripts contributed, for the "read from N sessions" line.
    public let sessions: Int
    public let generatedAt: Date

    public init(
        days: Int,
        total: Int,
        today: Int,
        week: Int,
        byDay: [ClaudeUsageDay],
        byModel: [ClaudeUsageSlice],
        byProject: [ClaudeUsageSlice],
        sessions: Int,
        generatedAt: Date
    ) {
        self.days = days
        self.total = total
        self.today = today
        self.week = week
        self.byDay = byDay
        self.byModel = byModel
        self.byProject = byProject
        self.sessions = sessions
        self.generatedAt = generatedAt
    }

    public var isEmpty: Bool { total == 0 }
    public var busiestDay: Int { byDay.map(\.tokens).max() ?? 0 }

    public static let empty = ClaudeUsageBreakdown(
        days: 0, total: 0, today: 0, week: 0,
        byDay: [], byModel: [], byProject: [],
        sessions: 0, generatedAt: .distantPast
    )
}

// MARK: - Reading it

/// What Claude Code has actually spent, read from its own logs.
///
/// The quota endpoint answers "how full is the bucket". It does not say
/// where the tokens went, and that is the part somebody looking at a
/// number wants: which project, which model, which day.
///
/// Claude Code writes one JSONL per session under
/// `~/.claude/projects/<mangled cwd>/`, and every assistant turn in it
/// carries the usage the API billed, the model that produced it and the
/// `cwd` the session runs in. That is the whole source: local files, no
/// network, no credentials, nothing to ask permission for.
///
/// The files are large, half a gigabyte for a heavy user, so the scan
/// is deliberately cheap. A byte-level pre-filter drops every line that
/// cannot be a billed turn; the six fields that matter are read straight
/// out of the bytes instead of building the line into objects; each file
/// is remembered by its size and mtime, and one that has only grown is
/// re-read from where the last scan stopped. Measured on a month of real
/// transcripts: 510 MB read in 0.9s inside 8 MB, against 4.7s and 154 MB
/// for the obvious version.
public enum ClaudeUsageLog {

    // MARK: Public

    /// The last `days` whole days, ending today.
    ///
    /// `home` and `now` are injected so the tests can point at a fixture
    /// tree and a fixed clock. Safe to call off the main thread; it does
    /// nothing else.
    public static func breakdown(
        days: Int = 30,
        now: Date = Date(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        calendar: Calendar = .current
    ) -> ClaudeUsageBreakdown {
        let days = max(1, days)
        let startOfToday = calendar.startOfDay(for: now)
        guard let windowStart = calendar.date(byAdding: .day, value: -(days - 1), to: startOfToday),
              let weekStart = calendar.date(byAdding: .day, value: -6, to: startOfToday) else {
            return .empty
        }

        // A file untouched since before the window can hold nothing inside
        // it. One day of slack covers a clock that moved and a file whose
        // mtime is older than its last line.
        let scanCutoff = calendar.date(byAdding: .day, value: -1, to: windowStart) ?? windowStart

        var dayTokens = [Int](repeating: 0, count: days)
        var dayModelTokens = [[String: Int]](repeating: [:], count: days)
        var modelTokens: [String: Int] = [:]
        // `modelLabel` does string work, and the same handful of ids come
        // back tens of thousands of times.
        var labels: [String: String] = [:]
        var projectTokens: [String: Int] = [:]
        var seen = Set<UInt64>()
        var today = 0
        var week = 0
        var total = 0
        var sessions = 0

        for file in transcripts(under: projectsDirectory(home: home), modifiedAfter: scanCutoff) {
            let entries = cache.entries(for: file)
            var contributed = false
            for entry in entries {
                guard entry.timestamp >= windowStart else { continue }
                // The same turn is written to more than one transcript when
                // a session is resumed or forked; counting it twice nearly
                // doubled the total on this Mac.
                if entry.key != 0 {
                    guard seen.insert(entry.key).inserted else { continue }
                }
                let dayIndex = calendar.dateComponents(
                    [.day],
                    from: windowStart,
                    to: calendar.startOfDay(for: entry.timestamp)
                ).day ?? -1
                guard dayIndex >= 0, dayIndex < days else { continue }

                contributed = true
                let label = labels[entry.model] ?? {
                    let made = modelLabel(entry.model)
                    labels[entry.model] = made
                    return made
                }()
                total += entry.tokens
                dayTokens[dayIndex] += entry.tokens
                dayModelTokens[dayIndex][label, default: 0] += entry.tokens
                modelTokens[label, default: 0] += entry.tokens
                projectTokens[entry.project, default: 0] += entry.tokens
                if entry.timestamp >= weekStart { week += entry.tokens }
                if entry.timestamp >= startOfToday { today += entry.tokens }
            }
            if contributed { sessions += 1 }
        }

        let byDay = (0..<days).map { index -> ClaudeUsageDay in
            let date = calendar.date(byAdding: .day, value: index, to: windowStart) ?? windowStart
            return ClaudeUsageDay(date: date, tokens: dayTokens[index], byModel: dayModelTokens[index])
        }

        return ClaudeUsageBreakdown(
            days: days,
            total: total,
            today: today,
            week: week,
            byDay: byDay,
            byModel: slices(modelTokens.map { ($0.key, $0.value) }, top: 6),
            byProject: slices(labelledProjects(projectTokens), top: 5),
            sessions: sessions,
            generatedAt: now
        )
    }

    /// Forget every parsed file. Used by an explicit Refresh, so a user
    /// who suspects the panel is stale can force the whole re-read.
    public static func invalidate() {
        cache.removeAll()
    }

    // MARK: - Naming

    /// `claude-opus-4-8` becomes `Opus 4.8`, `claude-3-5-sonnet-20241022`
    /// becomes `Sonnet 3.5`. An id we do not recognise is shown as it is:
    /// a wrong name is worse than an unfamiliar one.
    public static func modelLabel(_ model: String) -> String {
        let id = model.lowercased()
        let families = ["opus", "sonnet", "haiku", "fable", "mythos"]
        guard let family = families.first(where: { id.contains($0) }) else { return model }
        let name = family.prefix(1).uppercased() + family.dropFirst()

        // Current ids put the version after the family (`opus-4-8`);
        // legacy ones put it before (`claude-3-5-sonnet`).
        let parts = id.split(separator: "-").map(String.init)
        guard let familyIndex = parts.firstIndex(of: family) else { return name }

        func version(at index: Int) -> String? {
            guard index >= 0, index < parts.count, let major = Int(parts[index]), major < 100 else { return nil }
            let nextIndex = index + 1
            if nextIndex < parts.count, let minor = Int(parts[nextIndex]), minor < 100,
               // A date stamp (20241022) is not a minor version.
               parts[nextIndex].count <= 2 {
                return "\(major).\(minor)"
            }
            return "\(major)"
        }

        if let after = version(at: familyIndex + 1) { return "\(name) \(after)" }
        if let before = version(at: familyIndex - 2) { return "\(name) \(before)" }
        if let single = version(at: familyIndex - 1) { return "\(name) \(single)" }
        return name
    }

    /// Project paths become their folder name, and two projects that share
    /// one keep their parent so the panel does not show `web` twice.
    private static func labelledProjects(_ tokens: [String: Int]) -> [(String, Int)] {
        let byName = Dictionary(grouping: tokens.keys) { URL(fileURLWithPath: $0).lastPathComponent }
        var out: [String: Int] = [:]
        for (name, paths) in byName {
            for path in paths {
                let url = URL(fileURLWithPath: path)
                var label = name.isEmpty ? path : name
                if paths.count > 1 {
                    let parent = url.deletingLastPathComponent().lastPathComponent
                    if !parent.isEmpty { label = "\(parent)/\(label)" }
                }
                out[label, default: 0] += tokens[path] ?? 0
            }
        }
        return out.map { ($0.key, $0.value) }
    }

    /// Sorted, with everything past `top` folded into one row rather than
    /// a list nobody scrolls.
    private static func slices(_ pairs: [(String, Int)], top: Int) -> [ClaudeUsageSlice] {
        let sorted = pairs
            .filter { $0.1 > 0 }
            .sorted { ($0.1, $1.0) > ($1.1, $0.0) }
        guard sorted.count > top else {
            return sorted.map { ClaudeUsageSlice(label: $0.0, tokens: $0.1) }
        }
        let head = sorted.prefix(top).map { ClaudeUsageSlice(label: $0.0, tokens: $0.1) }
        let rest = sorted.dropFirst(top)
        let other = rest.reduce(0) { $0 + $1.1 }
        return head + [ClaudeUsageSlice(label: "Other (\(rest.count))", tokens: other)]
    }

    // MARK: - Where the files are

    private static func projectsDirectory(home: URL) -> URL {
        // Claude Code honours CLAUDE_CONFIG_DIR, and people with more than
        // one account set it. It only speaks for the real home directory:
        // a caller that named one (the tests, a fixture tree) is asking
        // about that tree and nothing else.
        if home == FileManager.default.homeDirectoryForCurrentUser,
           let custom = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"],
           !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
                .appendingPathComponent("projects")
        }
        return home.appendingPathComponent(".claude/projects")
    }

    private struct Transcript {
        let url: URL
        let size: Int
        let modified: Date
    }

    private static func transcripts(under root: URL, modifiedAfter cutoff: Date) -> [Transcript] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var out: [Transcript] = []
        for case let url as URL in walker {
            guard url.pathExtension == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  let size = values.fileSize else { continue }
            guard modified >= cutoff, size > 0 else { continue }
            out.append(Transcript(url: url, size: size, modified: modified))
        }
        // Sorted, because the answer must not depend on the order the
        // filesystem hands the files back. The same turn genuinely can
        // appear in two transcripts with two different `cwd`s (a session
        // that was resumed after a `cd`, and 71 of them on this Mac worth
        // 17M tokens), and whichever copy is met first decides which
        // project is charged for it. First by path, always, so two runs
        // over the same logs cannot disagree.
        return out.sorted { $0.url.path < $1.url.path }
    }

    // MARK: - One parsed turn

    struct Entry: Equatable {
        let timestamp: Date
        /// The raw model id, labelled only when it is displayed.
        let model: String
        let tokens: Int
        /// The absolute working directory the session ran in.
        let project: String
        /// Message id plus request id, hashed: the same turn appearing in
        /// two transcripts. Hashed rather than kept, because a month of
        /// turns is tens of thousands of them and two ids per entry is
        /// several megabytes held for the life of the app. Zero means the
        /// turn had neither id and cannot be recognised again.
        let key: UInt64
    }

    // MARK: - The cache

    private final class Cache {
        private struct Parsed {
            var size: Int
            var modified: Date
            /// Byte offset just past the last complete line consumed.
            var consumed: Int
            var entries: [Entry]
        }

        private var files: [URL: Parsed] = [:]
        private let lock = NSLock()

        func entries(for transcript: Transcript) -> [Entry] {
            lock.lock()
            let known = files[transcript.url]
            lock.unlock()

            if let known, known.size == transcript.size, known.modified == transcript.modified {
                return known.entries
            }

            // Transcripts are append-only, so a file that has grown only
            // needs its tail read. Anything else (a rewrite, a truncation,
            // a file that shrank) is read from the top.
            var entries: [Entry] = []
            var from = 0
            if let known, transcript.size > known.size, known.consumed <= transcript.size {
                entries = known.entries
                from = known.consumed
            }

            let (fresh, consumed) = ClaudeUsageLog.parse(transcript.url, from: from)
            entries += fresh

            lock.lock()
            files[transcript.url] = Parsed(
                size: transcript.size,
                modified: transcript.modified,
                consumed: from + consumed,
                entries: entries
            )
            lock.unlock()
            return entries
        }

        func removeAll() {
            lock.lock()
            files.removeAll()
            lock.unlock()
        }
    }

    private static let cache = Cache()

    // MARK: - Parsing


    /// Reads whole lines from `offset` and returns how many bytes of them
    /// it consumed, so the next pass can start exactly there. A trailing
    /// partial line, the turn being written right now, is left for it.
    static func parse(_ url: URL, from offset: Int) -> (entries: [Entry], consumed: Int) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), offset <= data.count else {
            return ([], 0)
        }
        var entries: [Entry] = []
        var consumed = 0

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = offset
            var index = offset
            while index < bytes.count {
                guard bytes[index] == 0x0A else {
                    index += 1
                    continue
                }
                defer {
                    consumed = index + 1 - offset
                    start = index + 1
                    index += 1
                }
                let end = index
                guard end > start else { continue }
                // The pre-filter: a billed turn always carries `"usage":{`,
                // and the lines that do not are the huge ones (tool output,
                // pasted files) we must not hand to a JSON parser.
                guard contains(bytes, usageNeedle, from: start, to: end) else { continue }
                if let entry = entry(bytes, from: start, to: end) { entries.append(entry) }
            }
        }
        return (entries, consumed)
    }

    private static let usageNeedle = Array(#""usage":{"#.utf8)

    /// One line, read without building it.
    ///
    /// The obvious version of this hands the line to `JSONSerialization`
    /// and reads five fields off the dictionary. Measured over a month of
    /// real transcripts that cost 150 MB of allocation and most of the
    /// scan time, because an assistant line carries the entire turn: every
    /// content block, every tool result, sometimes a pasted file. We want
    /// six small values out of it and none of that.
    ///
    /// So the line is walked instead: keys are compared as bytes, values
    /// are byte ranges, and the only thing parsed as JSON is the `usage`
    /// object, which is a few hundred bytes. Depth matters, because a tool
    /// result can quote a line that looks exactly like this one, so the walk
    /// only ever looks at the top level of the line, and at the top level
    /// of its `message`.
    private static func entry(_ b: UnsafeBufferPointer<UInt8>, from lineStart: Int, to lineEnd: Int) -> Entry? {
        var isAssistant = false
        var timestamp: Range<Int>?
        var cwd: Range<Int>?
        var request: Range<Int>?
        var uuid: Range<Int>?
        var message: Range<Int>?

        JSONWalk.pairs(b, from: lineStart, to: lineEnd) { key, value in
            switch key {
            case _ where JSONWalk.equals(b, key, Key.type):
                isAssistant = JSONWalk.equals(b, value, Key.assistantValue)
            case _ where JSONWalk.equals(b, key, Key.timestamp): timestamp = value
            case _ where JSONWalk.equals(b, key, Key.cwd): cwd = value
            case _ where JSONWalk.equals(b, key, Key.requestId): request = value
            case _ where JSONWalk.equals(b, key, Key.uuid): uuid = value
            case _ where JSONWalk.equals(b, key, Key.message): message = value
            default: break
            }
        }

        guard isAssistant, let message, let timestamp else { return nil }

        var model: Range<Int>?
        var id: Range<Int>?
        var usage: Range<Int>?
        JSONWalk.pairs(b, from: message.lowerBound, to: message.upperBound) { key, value in
            switch key {
            case _ where JSONWalk.equals(b, key, Key.model): model = value
            case _ where JSONWalk.equals(b, key, Key.id): id = value
            case _ where JSONWalk.equals(b, key, Key.usage): usage = value
            default: break
            }
        }

        guard let usage, let model,
              // Claude Code's own bookkeeping messages are not billed.
              !JSONWalk.equals(b, model, Key.syntheticValue) else { return nil }

        let tokens = self.tokens(b, in: usage)
        guard tokens > 0 else { return nil }

        guard let stamp = JSONWalk.string(b, timestamp), let when = date(from: stamp) else { return nil }
        guard let modelName = JSONWalk.string(b, model), !modelName.isEmpty else { return nil }

        var key: UInt64 = 0
        let idRange = id ?? nil
        let requestRange = request ?? uuid
        if idRange != nil || requestRange != nil {
            var hasher = Hasher()
            hasher.combine(idRange.flatMap { JSONWalk.string(b, $0) } ?? "")
            hasher.combine(requestRange.flatMap { JSONWalk.string(b, $0) } ?? "")
            key = UInt64(bitPattern: Int64(hasher.finalize()))
        }

        return Entry(
            timestamp: when,
            model: modelName,
            tokens: tokens,
            project: cwd.flatMap { JSONWalk.string(b, $0) } ?? "",
            key: key
        )
    }

    /// The keys the walk looks for, as bytes.
    private enum Key {
        static let type = Array("type".utf8)
        static let assistantValue = Array("\"assistant\"".utf8)
        static let syntheticValue = Array("\"<synthetic>\"".utf8)
        static let timestamp = Array("timestamp".utf8)
        static let cwd = Array("cwd".utf8)
        static let requestId = Array("requestId".utf8)
        static let uuid = Array("uuid".utf8)
        static let message = Array("message".utf8)
        static let model = Array("model".utf8)
        static let id = Array("id".utf8)
        static let usage = Array("usage".utf8)
        static let iterations = Array("iterations".utf8)
        /// The four counts that make up a turn's bill. Only ever matched
        /// at the top level of `usage`, so the nested breakdowns beside
        /// them (`cache_creation`, `server_tool_use`) cannot be added in
        /// twice.
        static let billed = [
            Array("input_tokens".utf8),
            Array("output_tokens".utf8),
            Array("cache_read_input_tokens".utf8),
            Array("cache_creation_input_tokens".utf8),
        ]
    }

    /// Everything the turn was billed for: what went in, what came out,
    /// and the cache both ways. The cache is the bulk of an agent's bill
    /// and leaving it out shows a tenth of the real number.
    static func tokens(_ b: UnsafeBufferPointer<UInt8>, in usage: Range<Int>) -> Int {
        var top = 0
        var iterations = 0
        JSONWalk.pairs(b, from: usage.lowerBound, to: usage.upperBound) { key, value in
            if isBilled(b, key) {
                top += JSONWalk.integer(b, value) ?? 0
            } else if JSONWalk.equals(b, key, Key.iterations) {
                JSONWalk.elements(b, from: value.lowerBound, to: value.upperBound) { element in
                    JSONWalk.pairs(b, from: element.lowerBound, to: element.upperBound) { key, value in
                        if isBilled(b, key) { iterations += JSONWalk.integer(b, value) ?? 0 }
                    }
                }
            }
        }
        // A turn that took several passes is written as `iterations`, with
        // the total mirrored at the top level. Measured over 32k turns the
        // two always agreed; a handful of older entries carry only one of
        // them. The larger is right in every case, and taking the larger
        // never double counts, because it never adds them.
        return max(top, iterations)
    }

    private static func isBilled(_ b: UnsafeBufferPointer<UInt8>, _ key: Range<Int>) -> Bool {
        Key.billed.contains { JSONWalk.equals(b, key, $0) }
    }

    @inline(__always)
    private static func contains(
        _ haystack: UnsafeBufferPointer<UInt8>,
        _ needle: [UInt8],
        from: Int,
        to: Int
    ) -> Bool {
        guard to - from >= needle.count, let first = needle.first else { return false }
        let last = to - needle.count
        var i = from
        while i <= last {
            if haystack[i] == first {
                var j = 1
                while j < needle.count, haystack[i + j] == needle[j] { j += 1 }
                if j == needle.count { return true }
            }
            i += 1
        }
        return false
    }
}

extension ClaudeUsageLog {
    /// Claude Code stamps its lines `2026-08-23T08:59:35.230Z`. The
    /// milliseconds are not guaranteed (older versions wrote whole
    /// seconds), and a stamp we cannot read drops the turn, so both
    /// spellings are tried.
    static let fractionalISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let plainISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// `ISO8601DateFormatter` costs about a tenth of a millisecond a
    /// call, which over the tens of thousands of turns in a month is most
    /// of the scan. The stamps are all the same shape and all in UTC, so
    /// the shape is read directly and the formatter is kept for anything
    /// that is not exactly it.
    static func date(from stamp: String) -> Date? {
        if let fast = fastUTCDate(from: stamp) { return fast }
        return fractionalISO.date(from: stamp) ?? plainISO.date(from: stamp)
    }

    /// `2026-08-23T08:59:35.230Z`, with the milliseconds optional.
    private static func fastUTCDate(from stamp: String) -> Date? {
        let b = Array(stamp.utf8)
        guard b.count == 20 || b.count == 24, b.last == UInt8(ascii: "Z") else { return nil }
        guard b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"),
              b[10] == UInt8(ascii: "T"), b[13] == UInt8(ascii: ":"),
              b[16] == UInt8(ascii: ":") else { return nil }

        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for index in range {
                let digit = Int(b[index]) - 48
                guard digit >= 0, digit <= 9 else { return nil }
                value = value * 10 + digit
            }
            return value
        }

        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              month >= 1, month <= 12, day >= 1, day <= 31,
              hour < 24, minute < 60, second <= 60 else { return nil }

        var fraction = 0.0
        if b.count == 24 {
            guard b[19] == UInt8(ascii: "."), let milliseconds = number(20..<23) else { return nil }
            fraction = Double(milliseconds) / 1000
        } else if b[19] != UInt8(ascii: "Z") {
            return nil
        }

        let seconds = Double(daysFromCivil(year: year, month: month, day: day)) * 86_400
            + Double(hour * 3600 + minute * 60 + second)
        return Date(timeIntervalSince1970: seconds + fraction)
    }

    /// Days between 1970-01-01 and a civil date, by Howard Hinnant's
    /// algorithm: no calendar object, no time zone, no allocation.
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}

// MARK: - Reading JSON without building it

/// The little that is needed to pick six fields out of a very large line.
///
/// Not a JSON parser: it does not validate, it does not decode numbers,
/// and it hands back byte ranges rather than values. What it does do is
/// respect structure (strings, escapes, nesting) so that a key found at
/// the top level really is at the top level, and a `"usage":{` quoted
/// inside a tool result is not mistaken for the turn's own.
enum JSONWalk {

    /// Calls `body` once per key/value pair of the object starting at
    /// `from`. `key` is the range inside the key's quotes; `value` is the
    /// raw value, quotes and braces included.
    static func pairs(
        _ b: UnsafeBufferPointer<UInt8>,
        from: Int,
        to: Int,
        _ body: (_ key: Range<Int>, _ value: Range<Int>) -> Void
    ) {
        var i = skipSpace(b, from, to)
        guard i < to, b[i] == UInt8(ascii: "{") else { return }
        i += 1
        while true {
            i = skipSpace(b, i, to)
            guard i < to, b[i] != UInt8(ascii: "}") else { return }
            guard b[i] == UInt8(ascii: "\"") else { return }
            guard let keyEnd = endOfString(b, i, to) else { return }
            let key = (i + 1)..<(keyEnd - 1)

            i = skipSpace(b, keyEnd, to)
            guard i < to, b[i] == UInt8(ascii: ":") else { return }
            i = skipSpace(b, i + 1, to)
            guard let valueEnd = endOfValue(b, i, to) else { return }
            body(key, i..<valueEnd)

            i = skipSpace(b, valueEnd, to)
            guard i < to, b[i] == UInt8(ascii: ",") else { return }
            i += 1
        }
    }

    /// True when the bytes in `range` are exactly `ascii`.
    static func equals(_ b: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, _ ascii: [UInt8]) -> Bool {
        guard range.count == ascii.count else { return false }
        for (offset, byte) in ascii.enumerated() where b[range.lowerBound + offset] != byte {
            return false
        }
        return true
    }

    /// The text of a JSON string value, quotes stripped.
    ///
    /// An escape is rare here (these are timestamps, model ids and
    /// paths), and rather than hand-roll the decoding, the one case that
    /// has one is handed to Foundation.
    static func string(_ b: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String? {
        guard range.count >= 2,
              b[range.lowerBound] == UInt8(ascii: "\""),
              b[range.upperBound - 1] == UInt8(ascii: "\"") else { return nil }
        let inner = (range.lowerBound + 1)..<(range.upperBound - 1)
        var escaped = false
        for index in inner where b[index] == UInt8(ascii: "\\") {
            escaped = true
            break
        }
        if escaped {
            let data = Data(bytes: b.baseAddress!.advanced(by: range.lowerBound), count: range.count)
            return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? String
        }
        return String(decoding: UnsafeBufferPointer(rebasing: b[inner]), as: UTF8.self)
    }

    // MARK: Walking

    static func skipSpace(_ b: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) -> Int {
        var i = from
        while i < to, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0D || b[i] == 0x0A { i += 1 }
        return i
    }

    /// Index just past the closing quote.
    private static func endOfString(_ b: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) -> Int? {
        var i = from + 1
        while i < to {
            let c = b[i]
            if c == UInt8(ascii: "\\") { i += 2; continue }
            if c == UInt8(ascii: "\"") { return i + 1 }
            i += 1
        }
        return nil
    }

    /// Index just past a value of any kind.
    static func endOfValue(_ b: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) -> Int? {
        guard from < to else { return nil }
        switch b[from] {
        case UInt8(ascii: "\""):
            return endOfString(b, from, to)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            var i = from
            while i < to {
                let c = b[i]
                if c == UInt8(ascii: "\"") {
                    guard let end = endOfString(b, i, to) else { return nil }
                    i = end
                    continue
                }
                if c == UInt8(ascii: "{") || c == UInt8(ascii: "[") { depth += 1 }
                if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") {
                    depth -= 1
                    if depth == 0 { return i + 1 }
                }
                i += 1
            }
            return nil
        default:
            // A number, or true/false/null: it ends where the object does.
            var i = from
            while i < to, b[i] != UInt8(ascii: ","), b[i] != UInt8(ascii: "}"), b[i] != UInt8(ascii: "]") {
                i += 1
            }
            return i > from ? i : nil
        }
    }
}

extension JSONWalk {

    /// Calls `body` once per element of the array starting at `from`.
    static func elements(
        _ b: UnsafeBufferPointer<UInt8>,
        from: Int,
        to: Int,
        _ body: (Range<Int>) -> Void
    ) {
        var i = skipSpace(b, from, to)
        guard i < to, b[i] == UInt8(ascii: "[") else { return }
        i += 1
        while true {
            i = skipSpace(b, i, to)
            guard i < to, b[i] != UInt8(ascii: "]") else { return }
            guard let end = endOfValue(b, i, to) else { return }
            body(i..<end)
            i = skipSpace(b, end, to)
            guard i < to, b[i] == UInt8(ascii: ",") else { return }
            i += 1
        }
    }

    /// A whole number. A fraction is truncated rather than refused, which
    /// is what reading it through `NSNumber` used to do; token counts are
    /// integers and never have been anything else.
    static func integer(_ b: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Int? {
        var i = range.lowerBound
        guard i < range.upperBound else { return nil }
        var negative = false
        if b[i] == UInt8(ascii: "-") { negative = true; i += 1 }
        var value = 0
        var digits = 0
        while i < range.upperBound {
            let digit = Int(b[i]) - 48
            guard digit >= 0, digit <= 9 else { break }
            value = value * 10 + digit
            digits += 1
            i += 1
        }
        guard digits > 0 else { return nil }
        return negative ? -value : value
    }
}
