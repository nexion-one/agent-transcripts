import XCTest
@testable import AgentTranscripts

/// Reading what an agent said, from the file it says it in.
///
/// The screen is the wrong source and this is why: on 26 August 2026 an
/// agent answered a question twice, and both times its screen showed an
/// empty input box, because a TUI redraws in place. The transcript had
/// both answers, in order, with roles.
///
/// The fixtures below are the real shapes, cut down: Claude Code writes
/// one event per line with `message.content` blocks, Codex wraps a
/// `payload` of `type: message`.
final class TranscriptReaderTests: XCTestCase {

    func testClaudeTurns() {
        let jsonl = """
        {"type":"user","message":{"role":"user","content":[{"type":"text","text":"che cartella?"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"/tmp/x"}]}}
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl), [
            .init(role: "user", text: "che cartella?"),
            .init(role: "assistant", text: "/tmp/x"),
        ])
    }

    func testThinkingAndToolsAreNotWhatItSaid() {
        // A tool result is what the machine answered, not the agent, and
        // thinking is not an answer at all. Both would otherwise drown
        // the reply they surround.
        let jsonl = """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"a.txt"}]}}
        """
        XCTAssertTrue(TranscriptReader.parse(jsonl).isEmpty)
    }

    func testCodexTurns() {
        let jsonl = """
        {"type":"session_meta","payload":{"id":"abc"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"ciao"}]}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"eccomi"}]}}
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl), [
            .init(role: "user", text: "ciao"),
            .init(role: "assistant", text: "eccomi"),
        ])
    }

    func testCodexDeveloperTurnsAreHarnessNoise() {
        // The permissions preamble the harness sends is not a turn
        // anybody had, and it is long.
        let jsonl = """
        {"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"<permissions instructions>"}]}}
        """
        XCTAssertTrue(TranscriptReader.parse(jsonl).isEmpty)
    }

    func testAHalfWrittenLineIsSkippedRatherThanFatal() {
        // The agent is writing while we read: the last line is half an
        // object. It parses as nothing now and arrives whole next tick.
        let jsonl = """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"prima"}]}}
        {"type":"assistant","message":{"role":"assist
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl), [.init(role: "assistant", text: "prima")])
    }

    func testRubbishIsNotATurn() {
        XCTAssertTrue(TranscriptReader.parse("non json\n\n{}\n{\"type\":\"system\"}").isEmpty)
    }

    // MARK: - Rendering

    func testRenderKeepsTheLastTurns() {
        let turns = (1...5).map { TranscriptReader.Turn(role: "assistant", text: "\($0)") }
        XCTAssertEqual(TranscriptReader.render(turns, limit: 2), "assistant: 4\n\nassistant: 5")
    }

    func testRenderWithoutLimit() {
        let turns = [TranscriptReader.Turn(role: "user", text: "a"), .init(role: "assistant", text: "b")]
        XCTAssertEqual(TranscriptReader.render(turns, limit: nil), "user: a\n\nassistant: b")
    }
}

extension TranscriptReaderTests {

    // MARK: - Gemini

    func testGeminiOldFormatIsOneObjectHoldingEverything() {
        // The older files are not JSONL at all: the whole conversation is
        // one JSON object, which the line loop would find nothing in.
        let json = """
        {"sessionId":"x","messages":[
          {"type":"user","content":[{"text":"ciao"}]},
          {"type":"gemini","content":"Ciao! Come posso aiutarti?"},
          {"type":"info","content":"Update available"}
        ]}
        """
        XCTAssertEqual(TranscriptReader.parse(json), [
            .init(role: "user", text: "ciao"),
            .init(role: "assistant", text: "Ciao! Come posso aiutarti?"),
        ])
    }

    func testGeminiNewFormatRewritesTheWholeArrayInOneLine() {
        // The newer files are JSONL, and some lines are not a turn but a
        // fresh copy of every turn so far.
        let jsonl = """
        {"sessionId":"x","projectHash":"abc","kind":"header"}
        {"$set":{"messages":[{"type":"user","content":[{"text":"prima"}]},{"type":"gemini","content":"seconda"}]}}
        {"type":"info","content":"rumore"}
        {"type":"gemini","content":"terza"}
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl), [
            .init(role: "user", text: "prima"),
            .init(role: "assistant", text: "seconda"),
            .init(role: "assistant", text: "terza"),
        ])
    }

    func testGeminiInfoAndErrorLinesAreTheCliTalkingAboutItself() {
        let jsonl = """
        {"type":"info","content":"Authentication succeeded"}
        {"type":"error","content":"[API Error: quota]"}
        """
        XCTAssertTrue(TranscriptReader.parse(jsonl).isEmpty)
    }

    func testGeminiFilesUnderASha256OfTheFolder() {
        // Checked against this machine's own directories rather than
        // assumed: the folder for $HOME is the sha256 of that path.
        XCTAssertEqual(
            TranscriptReader.geminiProjectHash("/Users/ramin"),
            "204c2036de6e4567ed44c4a440c0c7dc424bc22d3826533bb34208f17dd336aa"
        )
    }

    // MARK: - Where a conversation lives

    func testAnUnknownAgentHasNowhereToLook() {
        XCTAssertNil(TranscriptReader.locateSource(agentName: "amp", sessionID: nil, cwd: "/tmp"))
        XCTAssertNil(TranscriptReader.locateSource(agentName: nil, sessionID: nil, cwd: "/tmp"))
    }

    func testOpencodeIsASessionRatherThanAPath() {
        // Its conversation is in SQLite, so "the transcript" is an id and
        // a database. The describedPath says so instead of pretending to
        // be a file somebody could open.
        let source = TranscriptReader.Source.opencode(sessionID: "ses_123")
        XCTAssertEqual(source.describedPath, "opencode:ses_123")
    }
}

extension TranscriptReaderTests {

    // MARK: - Subagents

    func testASubagentsTurnIsNotTheAgentAnswering() {
        // Claude writes a Task subagent's turns into the SAME file,
        // marked. Counting one as the reply would end somebody's wait
        // with a stranger's sentence, seconds before the real answer.
        let jsonl = """
        {"type":"assistant","isSidechain":true,"message":{"role":"assistant","content":[{"type":"text","text":"sono un subagente"}]}}
        {"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"la risposta vera"}]}}
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl), [.init(role: "assistant", text: "la risposta vera")])
    }

    // MARK: - Reading a file that is being written

    func testAppendedReadsOnlyWhatIsNewAndSaysWhereItGotTo() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nexion-transcript-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let first = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"uno"}]}}"# + "\n"
        try first.write(to: url, atomically: true, encoding: .utf8)

        let firstLook = TranscriptReader.turnsAppended(path: url.path, after: 0)
        XCTAssertEqual(firstLook.turns.map(\.text), ["uno"])
        XCTAssertEqual(firstLook.readTo, UInt64(first.utf8.count))

        // Nothing new: nothing read, and the mark does not move.
        let idle = TranscriptReader.turnsAppended(path: url.path, after: firstLook.readTo)
        XCTAssertTrue(idle.turns.isEmpty)
        XCTAssertEqual(idle.readTo, firstLook.readTo)

        // A second turn, and only that one comes back.
        let second = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"due"}]}}"# + "\n"
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(second.utf8))
        try handle.close()

        let secondLook = TranscriptReader.turnsAppended(path: url.path, after: firstLook.readTo)
        XCTAssertEqual(secondLook.turns.map(\.text), ["due"])
    }

    func testAHalfWrittenLastLineDoesNotMoveTheMarkPastIt() throws {
        // The agent is mid-write. Moving the mark past the fragment would
        // lose the turn entirely when it lands a moment later.
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nexion-transcript-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let complete = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"intera"}]}}"# + "\n"
        let fragment = #"{"type":"assistant","message":{"role":"assist"#
        try (complete + fragment).write(to: url, atomically: true, encoding: .utf8)

        let look = TranscriptReader.turnsAppended(path: url.path, after: 0)
        XCTAssertEqual(look.turns.map(\.text), ["intera"])
        XCTAssertEqual(look.readTo, UInt64(complete.utf8.count), "the mark stops at the end of the last whole line")
    }

    func testAFloodIsCutToTheNewestPart() throws {
        // A single turn can write megabytes of tool results. The question
        // is "has it said anything new", so the newest part is the part
        // worth reading.
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nexion-transcript-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let noise = String(repeating: "{\"type\":\"system\",\"filler\":\"" + String(repeating: "x", count: 900) + "\"}\n", count: 900)
        let answer = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"in fondo"}]}}"# + "\n"
        try (noise + answer).write(to: url, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, Int(TranscriptReader.appendedReadLimit))

        let look = TranscriptReader.turnsAppended(path: url.path, after: 0)
        XCTAssertEqual(look.turns.map(\.text), ["in fondo"])
    }

    // MARK: - Pi

    /// Pi writes a tree: going back with `/tree` and writing on leaves the
    /// old branch in the file. Only the path from the newest entry back to
    /// the root is the conversation.
    func testPiReadsOnlyTheActiveBranch() {
        let jsonl = """
        {"type":"session","version":3,"id":"s1","timestamp":"2026-12-11T10:00:00.000Z","cwd":"/tmp/p"}
        {"type":"message","id":"u1","parentId":null,"timestamp":"t","message":{"role":"user","content":"fix the test"}}
        {"type":"message","id":"a1","parentId":"u1","timestamp":"t","message":{"role":"assistant","content":[{"type":"text","text":"which one?"}]}}
        {"type":"message","id":"u2","parentId":"a1","timestamp":"t","message":{"role":"user","content":[{"type":"text","text":"the old idea"}]}}
        {"type":"message","id":"a2","parentId":"u2","timestamp":"t","message":{"role":"assistant","content":[{"type":"text","text":"abandoned"}]}}
        {"type":"message","id":"u3","parentId":"a1","timestamp":"t","message":{"role":"user","content":[{"type":"text","text":"the login one"}]}}
        {"type":"message","id":"a3","parentId":"u3","timestamp":"t","message":{"role":"assistant","content":[{"type":"text","text":"fixed"}]}}
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl), [
            .init(role: "user", text: "fix the test"),
            .init(role: "assistant", text: "which one?"),
            .init(role: "user", text: "the login one"),
            .init(role: "assistant", text: "fixed"),
        ])
    }

    func testPiToolCallsThinkingAndResultsAreNotWhatItSaid() {
        let jsonl = """
        {"type":"message","id":"u1","parentId":null,"timestamp":"t","message":{"role":"user","content":"list files"}}
        {"type":"message","id":"a1","parentId":"u1","timestamp":"t","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"toolCall","id":"c1","name":"bash","arguments":{"command":"ls"}}],"stopReason":"toolUse"}}
        {"type":"message","id":"r1","parentId":"a1","timestamp":"t","message":{"role":"toolResult","toolCallId":"c1","toolName":"bash","content":[{"type":"text","text":"a.txt"}],"isError":false}}
        {"type":"compaction","id":"k1","parentId":"r1","timestamp":"t","summary":"listed files","firstKeptEntryId":"r1","tokensBefore":900}
        {"type":"message","id":"a2","parentId":"k1","timestamp":"t","message":{"role":"assistant","content":[{"type":"text","text":"one file: a.txt"}]}}
        {"type":"session_info","id":"n1","parentId":"a2","timestamp":"t","name":"files"}
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl), [
            .init(role: "user", text: "list files"),
            .init(role: "assistant", text: "one file: a.txt"),
        ])
    }

    func testAPiTailThatMissesTheRootStillReads() {
        // A bounded tail, or what was appended since the last look, starts
        // mid-tree: the walk stops where the parent is not in hand.
        let jsonl = """
        {"type":"message","id":"u9","parentId":"gone","timestamp":"t","message":{"role":"user","content":"and now?"}}
        {"type":"message","id":"a9","parentId":"u9","timestamp":"t","message":{"role":"assistant","content":[{"type":"text","text":"done"}]}}
        """
        XCTAssertEqual(TranscriptReader.parse(jsonl).map(\.text), ["and now?", "done"])
    }

    func testPiFilesSessionsUnderTheCwdWithSeparatorsAsDashes() {
        XCTAssertEqual(TranscriptReader.piSessionFolder(cwd: "/Users/me/my.proj"), "--Users-me-my.proj--")
        XCTAssertTrue(TranscriptReader.isPiSessionPath(
            "/Users/me/.pi/agent/sessions/--Users-me-p--/2026-12-11T10-00-00-000Z_abc.jsonl"
        ))
        XCTAssertFalse(TranscriptReader.isPiSessionPath("/Users/me/.codex/sessions/2026/12/11/rollout-x.jsonl"))
    }
}
