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
        try threadLogs()
        exit(failures == 0 ? 0 : 1)
    }

    // Lines as the transcripts have them.
    static func obj(_ o: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: o, options: .withoutEscapingSlashes), as: UTF8.self) + "\n"
    }
    static func call(_ tool: String, _ input: [String: Any] = [:], id: String = "t") -> String {
        obj(["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": "mcp__hearthbot__" + tool, "input": input]]]])
    }
    static func result(_ id: String = "t", error: Bool = false) -> String {
        obj(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": id, "is_error": error, "content": "ok"]]]])
    }
    static func user(_ text: String) -> String { obj(["type": "user", "message": ["content": text]]) }
    static func thread(_ id: String) -> String {
        obj(["type": "attachment", "attachment": ["type": "prompt_snapshot", "systemPrompt":
            ["[project thread](https://claude.ai/code/project/chan_01AbCdEf?thread=cmsg_\(id))"]]])
    }

    static func threadLogs() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let records = root.appendingPathComponent("r/org/account"), folder = root.appendingPathComponent("t/-folder")
        try fm.createDirectory(at: records, withIntermediateDirectories: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let child: [String: Any] = ["remoteControlSpawn": ["projectThreadChild": true]]
        func add(_ n: Int, status: String = "completed", age: Double = 60, _ log: String?, _ extra: [String: Any]? = nil) throws {
            try JSONSerialization.data(withJSONObject: json(n, status: status, age: age, extra ?? child))
                .write(to: records.appendingPathComponent("local_\(n).json"))
            if let log { try Data(log.utf8).write(to: folder.appendingPathComponent("cli-\(n).jsonl")) }
        }
        let post = call("post_message", ["text": "hi"], id: "p") + result("p")
        let resolve = call("set_thread_resolved", ["resolved": true]) + result()
        let wake = user("<wake reason=\"mention\"><message trust=\"principal\">hi</message></wake>")
        let d = DesktopSessions(root: root.appendingPathComponent("r"), transcripts: root.appendingPathComponent("t"))
        func idle() -> [String] { d.scan().idle(now: now, busy: [], hidden: [:]).map(\.localId) }
        func waiting() -> [String] { d.scan().waiting(now: now, busy: [], hidden: [:]).map(\.localId) }
        func one(_ log: String?, status: String = "completed", age: Double = 60, _ extra: [String: Any]? = nil) throws -> Bool {
            try add(1, status: status, age: age, log, extra)
            defer { try? fm.removeItem(at: records.appendingPathComponent("local_1.json"))
                    try? fm.removeItem(at: folder.appendingPathComponent("cli-1.jsonl")); _ = d.scan() }
            return idle() == ["local_1"]
        }
        check(try one(post), "a finished, unresolved thread is idle")
        check(try one(post, status: "review_ready"), "so is one ready for review")
        check(try one(post, ["lastAssistantUuid": "newer"].merging(child) { $1 }), "so is one without a current summary")
        check(try one(post, age: 20 * 86400), "older threads stay")
        check(try !one(post, age: 31 * 86400), "month-old threads drop off")
        check(try !one(post, status: "blocked"), "a waiting thread isn't listed twice")
        check(try !one(post, [:]), "sessions outside a project aren't listed")
        check(try !one(post, ["isArchived": true].merging(child) { $1 }), "archived threads aren't idle")
        check(try !one(nil), "no transcript: not listed")
        check(try !one(user("work")), "helpers that never wrote to the person aren't listed")
        check(try !one(call("post_message") + result(error: true)), "a failed message doesn't count")
        check(try !one(post.replacingOccurrences(of: "hearthbot", with: "chat")), "another service's message doesn't count")
        check(try !one(post + resolve), "resolved threads aren't listed")
        check(try one(post + call("set_thread_resolved", ["resolved": true]) + result(error: true)), "a failed resolve doesn't count")
        check(try one(post + resolve + wake), "a message reopens a thread")
        check(try one(post + resolve + user("<relay from=\"coordinator\">hi</relay>")), "so does a relayed one")
        check(try one(post + resolve + obj(["type": "attachment", "attachment": ["type": "queued_command", "prompt": "<relay from=\"x\">hi</relay>"]])), "and one sent mid-turn")
        check(try !one(post + resolve + user("<wake reason=\"external-event\"><event/></wake>")), "other events don't")
        check(try !one(post + resolve + user("quoting <relay from=")), "nor does quoted text")
        check(try one(post + resolve + call("set_thread_resolved", ["resolved": false]) + result()), "reopened by Claude")

        try add(1, post)
        check(idle() == ["local_1"], "listed before it is resolved")
        let file = folder.appendingPathComponent("cli-1.jsonl")
        let half = resolve.index(resolve.endIndex, offsetBy: -20)
        try Data((post + resolve[..<half]).utf8).write(to: file)
        check(idle() == ["local_1"], "a half-written line waits")
        try Data((post + resolve).utf8).write(to: file)
        check(idle().isEmpty, "and is read once complete")
        try Data(post.utf8).write(to: file)
        check(idle() == ["local_1"], "a rewritten transcript is read again")
        try fm.moveItem(at: folder, to: root.appendingPathComponent("t/-moved"))
        _ = d.scan()
        check(idle() == ["local_1"], "a moved transcript is found again")
        try fm.moveItem(at: root.appendingPathComponent("t/-moved"), to: folder)

        try add(1, age: 10, thread("01SameSame") + post)
        try add(2, age: 90, thread("01SameSame") + post)
        try add(3, status: "blocked", age: 95, thread("01SameSame") + post)
        try add(4, age: 5, thread("01SameSame"))
        try add(5, status: "blocked", age: 6, thread("01SameSame"))
        _ = d.scan()
        check(idle() == ["local_1"], "one row per thread, from its newest session")
        check(waiting() == ["local_5"], "an earlier session of a thread isn't waiting; a newer helper can be")
        try add(1, age: 10, thread("01SameSame") + post + resolve)
        check(idle().isEmpty, "resolved in the newest session, resolved in all")
        try add(1, age: 10, thread("01SameSame") + post)
        check(idle() == ["local_1"], "rewritten again")
        try add(7, age: 8, thread("01SameSame") + resolve)
        check(idle().isEmpty, "resolved by a newer session that wrote nothing")
        check(d.scan().byCLI["cli-1"]?.projectURL()?.absoluteString == "claude://claude.ai/code/project/chan_01AbCdEf?thread=cmsg_01SameSame", "the link comes from the scan")

        try add(7, age: 8, thread("01SameSame") + resolve, ["isArchived": true].merging(child) { $1 })
        check(idle().isEmpty, "also when that session is archived")
        try add(1, age: 10, thread("01SameSame") + post + resolve)
        try add(7, age: 8, thread("01SameSame") + call("set_thread_resolved", ["resolved": false]) + result())
        check(idle() == ["local_7"], "reopened by a newer session")
        try add(7, age: 8, thread("01SameSame") + resolve)

        try add(8, age: 50, nil)
        check(idle().isEmpty, "a transcript that isn't there yet")
        try Data(post.utf8).write(to: folder.appendingPathComponent("cli-8.jsonl"))
        check(d.scan(now: Date().addingTimeInterval(61)).idle(now: now, busy: [], hidden: [:]).map(\.localId) == ["local_8"], "is looked for again")

        try add(6, status: "blocked", post + resolve)
        check(waiting() == ["local_5"], "resolved threads aren't waiting")
    }
}
