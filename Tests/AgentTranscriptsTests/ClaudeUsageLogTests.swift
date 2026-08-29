import XCTest
@testable import AgentTranscripts

/// Where Claude's tokens went, read off the disk.
///
/// The numbers in this panel are somebody's bill. Every rule below was
/// found by counting the real logs on a working Mac and being wrong the
/// first time: a turn written twice, a turn whose totals moved into a
/// nested field, a folder name that says `web` for three different
/// projects. A fixture tree is used rather than the real one so the test
/// answers the same on any machine.
final class ClaudeUsageLogTests: XCTestCase {

    private var root: URL!
    private let calendar = Calendar.current
    private let now = Date()

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("claude-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".claude/projects"),
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        ClaudeUsageLog.invalidate()
    }

    // MARK: - Fixtures

    private func write(_ lines: [String], to name: String, append: Bool = false) {
        let url = root.appendingPathComponent(".claude/projects/\(name)")
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let body = lines.map { $0 + "\n" }.joined()
        if append, let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(body.utf8))
            try? handle.close()
        } else {
            try? Data(body.utf8).write(to: url)
        }
    }

    private func turn(
        id: String = UUID().uuidString,
        request: String = UUID().uuidString,
        model: String = "claude-opus-5",
        input: Int = 0,
        output: Int = 0,
        cacheRead: Int = 0,
        cacheWrite: Int = 0,
        iterations: String? = nil,
        daysAgo: Int = 0,
        cwd: String = "/Volumes/Personal/Nexion",
        type: String = "assistant"
    ) -> String {
        let date = calendar.date(byAdding: .day, value: -daysAgo, to: now) ?? now
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var usage = """
        "input_tokens":\(input),"output_tokens":\(output),\
        "cache_read_input_tokens":\(cacheRead),"cache_creation_input_tokens":\(cacheWrite)
        """
        if let iterations { usage += ",\"iterations\":\(iterations)" }
        return """
        {"type":"\(type)","cwd":"\(cwd)","requestId":"\(request)","timestamp":"\(formatter.string(from: date))",\
        "message":{"id":"\(id)","model":"\(model)","usage":{\(usage)}}}
        """
    }

    private func breakdown(days: Int = 30) -> ClaudeUsageBreakdown {
        ClaudeUsageLog.invalidate()
        return ClaudeUsageLog.breakdown(days: days, now: now, home: root, calendar: calendar)
    }

    // MARK: - What a turn costs

    func testATurnCostsEverythingItWasBilledFor() {
        // The cache is the bulk of an agent's bill. Counting only the
        // prompt and the reply showed a tenth of the real number.
        write([turn(input: 10, output: 20, cacheRead: 300, cacheWrite: 40)], to: "nexion/a.jsonl")
        XCTAssertEqual(breakdown().total, 370)
    }

    func testATurnSplitIntoIterationsIsCountedOnce() {
        // Newer Claude Code writes each pass of a turn into `iterations`
        // and mirrors the total at the top level. Adding both doubled the
        // month.
        write([turn(input: 2, output: 451, cacheRead: 993_382, cacheWrite: 1_748,
                    iterations: """
                    [{"input_tokens":2,"output_tokens":451,"cache_read_input_tokens":993382,"cache_creation_input_tokens":1748}]
                    """)],
              to: "nexion/a.jsonl")
        XCTAssertEqual(breakdown().total, 995_583)
    }

    func testATurnThatONLYHasIterationsIsStillCounted() {
        // A handful of entries zero the top level and put the real
        // numbers inside. Trusting the top level alone silently lost them.
        write([turn(iterations: """
              [{"input_tokens":5,"output_tokens":7,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}]
              """)],
              to: "nexion/a.jsonl")
        XCTAssertEqual(breakdown().total, 12)
    }

    func testTheSameTurnInTwoTranscriptsIsCountedOnce() {
        // Resuming or forking a session copies turns into the new
        // transcript. On this Mac it inflated the total by two thirds.
        let shared = turn(id: "msg_1", request: "req_1", output: 100)
        write([shared], to: "nexion/first.jsonl")
        write([shared], to: "nexion/second.jsonl")
        XCTAssertEqual(breakdown().total, 100)
    }

    func testATurnCopiedIntoASecondProjectIsChargedToOneOfThemAlways() {
        // A session resumed after a `cd` writes the same turn again under
        // the new directory. Both copies are real, only one may be
        // counted, and which one it is must not depend on the order the
        // filesystem lists the folders in: the transcripts are read in
        // path order, so the first path wins, every time.
        let shared = turn(id: "msg_1", request: "req_1", output: 100, cwd: "/work/alpha")
        let moved = turn(id: "msg_1", request: "req_1", output: 100, cwd: "/work/beta")
        write([shared], to: "a-alpha/x.jsonl")
        write([moved], to: "b-beta/x.jsonl")

        for _ in 0..<3 {
            let result = breakdown()
            XCTAssertEqual(result.total, 100)
            XCTAssertEqual(result.byProject.map(\.label), ["alpha"])
        }
    }

    func testClaudeCodesOwnBookkeepingIsNotBilled() {
        write([
            turn(model: "<synthetic>", output: 999),
            turn(output: 1),
        ], to: "nexion/a.jsonl")
        XCTAssertEqual(breakdown().total, 1)
    }

    func testOnlyAssistantTurnsCount() {
        // A user line can carry the word usage (a pasted log, a question
        // about this very feature) and must not be read as a bill.
        write([
            turn(output: 500, type: "user"),
            turn(output: 3),
        ], to: "nexion/a.jsonl")
        XCTAssertEqual(breakdown().total, 3)
    }

    func testAQuotedTurnInsideAnotherTurnIsNotABill() {
        // A conversation about this very feature pastes lines that look
        // exactly like a billed turn. They arrive escaped inside a content
        // block, and a scan that searched for the fields instead of
        // walking the structure charged the account for them.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let quoted = #"{\"usage\":{\"output_tokens\":999999},\"model\":\"claude-haiku-4-5\"}"#
        let line = """
        {"type":"assistant","cwd":"/work/a","requestId":"r1","timestamp":"\(formatter.string(from: now))",\
        "message":{"id":"m1","model":"claude-opus-5","content":[{"type":"text","text":"\(quoted)"}],\
        "usage":{"output_tokens":7}}}
        """
        write([line], to: "a/x.jsonl")

        let result = breakdown()
        XCTAssertEqual(result.total, 7)
        XCTAssertEqual(result.byModel.map(\.label), ["Opus 5"])
    }

    func testAnEscapedPathStillNamesItsProject() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = """
        {"type":"assistant","cwd":"/work/caf\\u00e9","requestId":"r1","timestamp":"\(formatter.string(from: now))",\
        "message":{"id":"m1","model":"claude-opus-5","usage":{"output_tokens":3}}}
        """
        write([line], to: "a/x.jsonl")
        XCTAssertEqual(breakdown().byProject.map(\.label), ["café"])
    }

    // MARK: - The window

    func testDaysAreBucketedOldestFirstWithGapsAtZero() {
        write([
            turn(output: 5, daysAgo: 0),
            turn(output: 7, daysAgo: 2),
        ], to: "nexion/a.jsonl")

        let result = breakdown(days: 5)
        XCTAssertEqual(result.byDay.count, 5)
        XCTAssertEqual(result.byDay.map(\.tokens), [0, 0, 7, 0, 5])
        XCTAssertEqual(result.today, 5)
        XCTAssertEqual(result.total, 12)
    }

    func testEachDayKnowsWhichModelSpentIt() {
        // The chart draws a day as segments, one per model, and takes the
        // colour from the ranking beside it. Both come from here, so they
        // have to be the same labels.
        write([
            turn(model: "claude-opus-5", output: 10, daysAgo: 0),
            turn(model: "claude-haiku-4-5-20251001", output: 4, daysAgo: 0),
            turn(model: "claude-opus-5", output: 6, daysAgo: 1),
        ], to: "nexion/a.jsonl")

        let result = breakdown(days: 2)
        XCTAssertEqual(result.byDay.last?.byModel, ["Opus 5": 10, "Haiku 4.5": 4])
        XCTAssertEqual(result.byDay.first?.byModel, ["Opus 5": 6])
        XCTAssertEqual(Set(result.byModel.map(\.label)), ["Opus 5", "Haiku 4.5"])
    }

    func testATurnOlderThanTheWindowIsNotCounted() {
        write([
            turn(output: 9, daysAgo: 0),
            turn(output: 1000, daysAgo: 40),
        ], to: "nexion/a.jsonl")
        XCTAssertEqual(breakdown().total, 9)
    }

    func testTheWeekIsTheLastSevenDaysWithTodayInIt() {
        write([
            turn(output: 1, daysAgo: 0),
            turn(output: 2, daysAgo: 6),
            turn(output: 4, daysAgo: 7),
        ], to: "nexion/a.jsonl")

        let result = breakdown()
        XCTAssertEqual(result.week, 3, "the seventh day back is in, the eighth is out")
        XCTAssertEqual(result.total, 7)
    }

    // MARK: - Naming

    func testProjectsAreNamedByTheirFolder() {
        write([turn(output: 10, cwd: "/Volumes/Personal/Nexion")], to: "nexion/a.jsonl")
        write([turn(output: 4, cwd: "/Users/ramin/site")], to: "site/a.jsonl")

        let names = breakdown().byProject.map(\.label)
        XCTAssertEqual(names, ["Nexion", "site"])
    }

    func testTwoProjectsWithTheSameFolderNameKeepTheirParent() {
        // `web` under two clients is the case that makes a bare basename
        // a lie: one row would silently hold both.
        write([turn(output: 10, cwd: "/work/alpha/web")], to: "a/a.jsonl")
        write([turn(output: 4, cwd: "/work/beta/web")], to: "b/a.jsonl")

        XCTAssertEqual(breakdown().byProject.map(\.label), ["alpha/web", "beta/web"])
    }

    func testModelsAreNamedTheWayPeopleSayThem() {
        XCTAssertEqual(ClaudeUsageLog.modelLabel("claude-opus-5"), "Opus 5")
        XCTAssertEqual(ClaudeUsageLog.modelLabel("claude-opus-4-8"), "Opus 4.8")
        XCTAssertEqual(ClaudeUsageLog.modelLabel("claude-haiku-4-5-20251001"), "Haiku 4.5")
        XCTAssertEqual(ClaudeUsageLog.modelLabel("claude-fable-5"), "Fable 5")
        // Legacy ids put the version before the family.
        XCTAssertEqual(ClaudeUsageLog.modelLabel("claude-3-5-sonnet-20241022"), "Sonnet 3.5")
        // And one we have never seen is shown as it is, rather than guessed at.
        XCTAssertEqual(ClaudeUsageLog.modelLabel("some-new-thing"), "some-new-thing")
    }

    func testTheLongTailIsFoldedIntoOneRow() {
        for index in 0..<9 {
            write([turn(output: 100 - index, cwd: "/work/p\(index)")], to: "p\(index)/a.jsonl")
        }
        let projects = breakdown().byProject
        XCTAssertEqual(projects.count, 6)
        XCTAssertEqual(projects.last?.label, "Other (4)")
        XCTAssertEqual(projects.last?.tokens, (95 + 94 + 93 + 92))
    }

    // MARK: - Reading the same file twice

    func testATranscriptThatGrewIsReadFromWhereWeStopped() {
        write([turn(output: 10)], to: "nexion/a.jsonl")
        // Warm the cache the way the app does, then append the way Claude
        // Code does.
        _ = ClaudeUsageLog.breakdown(days: 30, now: now, home: root, calendar: calendar)
        write([turn(output: 5)], to: "nexion/a.jsonl", append: true)

        let result = ClaudeUsageLog.breakdown(days: 30, now: now, home: root, calendar: calendar)
        XCTAssertEqual(result.total, 15, "the appended turn is counted, and the first one is not counted twice")
    }

    func testATurnStillBeingWrittenIsLeftForTheNextPass() {
        // Claude Code appends a line as it goes; a read that catches it
        // half-written must not consume the offset, or the finished line
        // is lost forever.
        let url = root.appendingPathComponent(".claude/projects/nexion/a.jsonl")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let complete = turn(output: 10)
        let partial = turn(output: 5)
        let half = String(partial.prefix(partial.count / 2))
        try? Data((complete + "\n" + half).utf8).write(to: url)

        XCTAssertEqual(ClaudeUsageLog.breakdown(days: 30, now: now, home: root, calendar: calendar).total, 10)

        try? Data((complete + "\n" + partial + "\n").utf8).write(to: url)
        XCTAssertEqual(ClaudeUsageLog.breakdown(days: 30, now: now, home: root, calendar: calendar).total, 15)
    }

    // MARK: - Timestamps

    func testTheFastTimestampReaderAgreesWithFoundation() {
        // Every turn carries one of these, and reading them with
        // Foundation was most of the scan. The hand-rolled reader is only
        // worth having if it cannot disagree.
        let reference = ISO8601DateFormatter()
        reference.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()

        for stamp in [
            "2026-08-23T08:59:35.230Z",
            "2026-01-01T00:00:00.000Z",
            "2024-02-29T23:59:59.999Z",
            "1999-12-31T23:59:59.500Z",
        ] {
            XCTAssertEqual(ClaudeUsageLog.date(from: stamp), reference.date(from: stamp), stamp)
        }
        for stamp in ["2026-08-23T08:59:35Z", "2020-03-01T12:00:00Z"] {
            XCTAssertEqual(ClaudeUsageLog.date(from: stamp), plain.date(from: stamp), stamp)
        }
    }

    func testATimestampInAnotherShapeStillReads() {
        // An offset instead of a Z is not what Claude Code writes, and if
        // it ever is, Foundation takes over rather than the turn vanishing.
        XCTAssertEqual(
            ClaudeUsageLog.date(from: "2026-08-23T10:59:35+02:00"),
            ISO8601DateFormatter().date(from: "2026-08-23T08:59:35Z")
        )
        XCTAssertNil(ClaudeUsageLog.date(from: "yesterday"))
        XCTAssertNil(ClaudeUsageLog.date(from: "2026-13-99T99:99:99.999Z"))
    }

    func testNoTranscriptsIsAnEmptyBreakdownAndNotACrash() {
        let result = breakdown()
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(result.byDay.count, 30)
        XCTAssertTrue(result.byProject.isEmpty)
    }
}
