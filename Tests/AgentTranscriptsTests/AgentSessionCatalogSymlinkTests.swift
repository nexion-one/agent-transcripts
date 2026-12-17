import XCTest
@testable import AgentTranscripts

/// Finding the conversations a project already had, when the project
/// sits behind a symlink.
///
/// Claude files a conversation under a folder whose name is mangled
/// from the directory the agent was started in, and that directory is
/// the RESOLVED one: a project opened on `/tmp/x` has its conversations
/// filed under `-private-tmp-x`. Looking only where the pane says it is
/// found nothing at all, and the resume list came up empty for a
/// project that had a month of history.
final class AgentSessionCatalogSymlinkTests: XCTestCase {

    private var home: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("session-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func writeSession(id: String, cwd: String) throws {
        let mangled = cwd
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ".", with: "-")
            .replacingOccurrences(of: "_", with: "-")
        let dir = home
            .appendingPathComponent(".claude/projects")
            .appendingPathComponent(mangled)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let line: [String: Any] = [
            "type": "user",
            "cwd": cwd,
            "message": ["role": "user", "content": "ciao"],
        ]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: line), as: UTF8.self)
        try (text + "\n").write(
            to: dir.appendingPathComponent("\(id).jsonl"), atomically: true, encoding: .utf8
        )
    }

    func testAProjectBehindASymlinkStillFindsItsSessions() throws {
        let real = home.appendingPathComponent("real-project")
        let link = home.appendingPathComponent("linked-project")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let id = UUID().uuidString
        try writeSession(id: id, cwd: real.resolvingSymlinksInPath().path)

        let found = AgentSessionCatalog.recentSessions(
            agentID: "claude", projectPath: link.path, home: home
        )
        XCTAssertEqual(found.map(\.id), [id])
    }

    /// The spelling the pane knows works too, so the fix adds a place to
    /// look rather than moving the one that already worked.
    func testTheUnresolvedSpellingStillWorks() throws {
        let plain = home.appendingPathComponent("plain-project")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        let id = UUID().uuidString
        try writeSession(id: id, cwd: plain.path)

        let found = AgentSessionCatalog.recentSessions(
            agentID: "claude", projectPath: plain.path, home: home
        )
        XCTAssertEqual(found.map(\.id), [id])
    }

    // MARK: - Pi

    private func writePiSession(id: String, cwd: String, lines: [String]) throws -> URL {
        let dir = home
            .appendingPathComponent(".pi/agent/sessions")
            .appendingPathComponent(TranscriptReader.piSessionFolder(cwd: cwd))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let header = #"{"type":"session","version":3,"id":"\#(id)","timestamp":"2026-12-11T10:00:00.000Z","cwd":"\#(cwd)"}"#
        let url = dir.appendingPathComponent("2026-12-11T10-00-00-000Z_\(id).jsonl")
        try (([header] + lines).joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testPiSessionsAreListedWithTheirNameOrFirstPrompt() throws {
        let project = home.appendingPathComponent("pi-project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let cwd = project.resolvingSymlinksInPath().path
        let user = #"{"type":"message","id":"u1","parentId":null,"timestamp":"t","message":{"role":"user","content":[{"type":"text","text":"add a login page"}]}}"#
        _ = try writePiSession(id: "first", cwd: cwd, lines: [user])
        _ = try writePiSession(id: "named", cwd: cwd, lines: [
            user,
            #"{"type":"session_info","id":"n1","parentId":"u1","timestamp":"t","name":"Login work"}"#,
        ])

        let found = AgentSessionCatalog.recentSessions(agentID: "pi", projectPath: cwd, home: home)
        let titles = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0.displayTitle) })
        XCTAssertEqual(titles, ["first": "add a login page", "named": "Login work"])
        XCTAssertTrue(AgentSessionCatalog.supportsPicker(agentID: "pi"))
    }

    func testAPiSessionOfAnotherFolderIsNotOffered() throws {
        let project = home.appendingPathComponent("pi-a")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let cwd = project.resolvingSymlinksInPath().path
        // Filed under this project's folder, but the header says otherwise.
        let dir = home.appendingPathComponent(".pi/agent/sessions")
            .appendingPathComponent(TranscriptReader.piSessionFolder(cwd: cwd))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"type":"session","version":3,"id":"x","timestamp":"t","cwd":"/elsewhere"}"#
            .write(to: dir.appendingPathComponent("t_x.jsonl"), atomically: true, encoding: .utf8)

        XCTAssertEqual(AgentSessionCatalog.recentSessions(agentID: "pi", projectPath: cwd, home: home), [])
    }
}
