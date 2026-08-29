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
}
