// Run with tests/run-swift.sh
import Foundation

@main struct DesktopSessionsTests {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        print((ok ? "ok   " : "FAIL ") + what); if !ok { failures += 1 }
    }
    static let now = Date().timeIntervalSince1970
    static func json(_ n: Int, status: String = "blocked", age: Double = 60, _ extra: [String: Any] = [:]) -> [String: Any] {
        var o: [String: Any] = [
            "sessionId": "local_\(n)", "cliSessionId": "cli-\(n)", "title": "Thread \(n)", "cwd": "/tmp/p\(n)",
            "isArchived": false, "lastActivityAt": (now - age) * 1000, "lastAssistantUuid": "u\(n)",
            "postTurnSummary": ["status_category": status, "status_detail": "detail \(n)", "summarizes_uuid": "u\(n)"],
        ]
        o.merge(extra) { $1 }
        return o
    }
    static func rec(_ n: Int, status: String = "blocked", age: Double = 60, _ extra: [String: Any] = [:]) -> DesktopRecord {
        DesktopRecord(json: json(n, status: status, age: age, extra))!
    }
    static func ids(_ r: [DesktopRecord], busy: Set<String> = [], hidden: [String: Double] = [:]) -> [String] {
        DesktopSnapshot(r).waiting(now: now, busy: busy, hidden: hidden).map(\.localId)
    }

    static func main() throws {
        check(ids([rec(1, age: 500), rec(2, age: 5)]) == ["local_2", "local_1"], "waiting, newest first")
        check(ids([rec(1, status: "completed"), rec(2, status: "review_ready")]).isEmpty, "finished threads aren't waiting")
        check(ids([rec(1, ["isArchived": true])]).isEmpty, "archived threads aren't waiting")
        check(ids([rec(1, age: 8 * 86400)]).isEmpty, "week-old threads drop off")
        check(ids([rec(1)], busy: ["cli-1"]).isEmpty, "a working thread isn't waiting")
        check(ids([rec(1, ["lastAssistantUuid": "newer"])]).isEmpty, "a summary of an earlier turn is ignored")
        let r = rec(1)
        check(ids([r], hidden: [r.localId: r.lastActivity]).isEmpty, "hidden")
        check(ids([r], hidden: [r.localId: r.lastActivity - 1]) == ["local_1"], "new activity unhides")

        check(ids([rec(1, ["cliSessionId": ""])]).isEmpty, "a record without a hook id is left out")
        check(ids([rec(1, age: 90), rec(2, status: "completed", ["cliSessionId": "cli-1"])]).isEmpty, "the newest record for a session wins")

        check(ids([rec(1), rec(1, ["cliSessionId": "cli-2"])]).count == 1, "one row per thread")
        check(ids([rec(1, ["isArchived": "no"])]).isEmpty, "unknown archive state isn't waiting")
        check(ids([rec(1, age: -9e8)]).isEmpty, "times in another unit are ignored")

        check(r.name == "Thread 1", "title is the name")
        check(rec(1, ["title": DesktopRecord.placeholderTitle]).name == "detail 1", "placeholder title uses the status line")
        check(rec(1, ["title": "a\n b"]).name == "a b", "titles are one line")
        check(r.url?.absoluteString == "claude://claude.ai/epitaxy/local_1", "link")
        check(DesktopRecord(json: ["sessionId": "local_../x"]) == nil, "odd ids are rejected")
        let bare = DesktopRecord(json: ["sessionId": "local_9", "title": 4, "postTurnSummary": "x"])
        check(bare != nil && bare?.name == nil && bare?.blocked == false, "changed fields fall back")

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        check(DesktopSessions(root: root).scan().byCLI.isEmpty, "missing folder")
        let dir = root.appendingPathComponent("org/account")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("local_1.json")
        try JSONSerialization.data(withJSONObject: json(1)).write(to: file)
        try Data("{".utf8).write(to: dir.appendingPathComponent("local_2.json"))
        let d = DesktopSessions(root: root)
        check(d.scan().byCLI["cli-1"]?.title == "Thread 1", "reads records and skips broken ones")
        try Data("{".utf8).write(to: file)
        check(d.scan().byCLI["cli-1"]?.title == "Thread 1", "keeps the last record while a file is half written")
        check(d.scan(now: Date().addingTimeInterval(120)).byCLI.isEmpty, "a file that stays broken is dropped")
        try JSONSerialization.data(withJSONObject: json(1, ["title": "Renamed"])).write(to: file)
        check(d.scan().byCLI["cli-1"]?.title == "Renamed", "picks up changes")
        try fm.removeItem(at: file)
        check(d.scan().byCLI.isEmpty, "removed records go away")

        let folder = root.appendingPathComponent("transcripts/-some-folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = "code/project/chan_01AbCdEf?thread=cmsg_01GhIjKl"
        func md(_ path: String) -> String { "é [project thread](https://claude.ai/\(path))" }
        func line(_ text: String, type: String = "prompt_snapshot") throws -> String {
            let o: [String: Any] = ["type": "attachment", "attachment": ["type": type, "systemPrompt": ["intro", text]]]
            return String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self) + "\n"
        }
        func write(_ s: String) throws { try Data(s.utf8).write(to: folder.appendingPathComponent("cli-1.jsonl")) }
        func opened(_ extra: [String: Any] = ["remoteControlSpawn": ["projectThreadChild": true]]) -> String? {
            rec(1, extra).projectURL(transcripts: folder.deletingLastPathComponent())?.absoluteString
        }
        check(opened() == nil, "no transcript: no project link")
        let quoted = try line(md("code/project/chan_01Other?thread=cmsg_01Other"), type: "message")
        try write(quoted + line(md(link)))
        check(opened() == "claude://claude.ai/" + link, "project link, not one quoted in a message")
        check(opened([:]) == nil, "a thread outside a project keeps its own link")
        check(opened(["remoteControlSpawn": ["projectThreadChild": true], "cliSessionId": "../cli-1"]) == nil, "odd session ids are rejected")
        try write(line("see https://claude.ai/" + link))
        check(opened() == nil, "other links in the instructions are ignored")
        try write(String(line(md(link)).dropLast(12)))
        check(opened() == nil, "a cut-off line is ignored")
        try fm.removeItem(at: folder.appendingPathComponent("cli-1.jsonl"))
        check(mkfifo(folder.appendingPathComponent("cli-1.jsonl").path, 0o600) == 0 && opened() == nil, "a pipe doesn't hang the menu")
        exit(failures == 0 ? 0 : 1)
    }
}
