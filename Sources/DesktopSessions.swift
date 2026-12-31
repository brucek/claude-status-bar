import Foundation

// Fork addition: reads the Claude desktop app's own session records, for the three things the
// documented hooks don't carry: a session's title, whether it is waiting on the person (also after
// its process has exited), and the id that opens it. The record format is undocumented, so every
// field is optional and a missing or renamed one falls back to upstream behavior.
struct DesktopRecord {
    let localId: String        // "local_<uuid>", the id in the app's session links
    let cliSessionId: String   // the hook session id
    let title: String
    let detail: String         // one-line status the app writes after a turn
    let cwd: String
    let blocked: Bool          // the last turn ended waiting on the person
    let archived: Bool
    let lastActivity: Double   // unix seconds
    let inProject: Bool        // started by a project, as one of its threads
    var log = ThreadLog()      // what the transcript of a project's thread says; empty for the rest

    init?(json o: [String: Any]) {
        guard let local = o["sessionId"] as? String, Self.isLocalId(local) else { return nil }
        localId = local
        cliSessionId = o["cliSessionId"] as? String ?? ""
        title = Self.oneLine(o["title"] as? String)
        cwd = o["cwd"] as? String ?? ""
        archived = o["isArchived"] as? Bool ?? true  // unknown: keep it out of the waiting list
        lastActivity = ((o["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0) / 1000
        inProject = (o["remoteControlSpawn"] as? [String: Any])?["projectThreadChild"] as? Bool ?? false
        let summary = o["postTurnSummary"] as? [String: Any] ?? [:]
        detail = Self.oneLine(summary["status_detail"] as? String)
        // The summary is written shortly after a turn ends; until then it describes the turn before.
        let last = o["lastAssistantUuid"] as? String
        let current = last != nil && summary["summarizes_uuid"] as? String == last
        blocked = current && summary["status_category"] as? String == "blocked"
    }

    // Threads a project starts on this Mac can keep this placeholder; their status line says more.
    static let placeholderTitle = "Local session (from a project)"
    var name: String? {
        if !title.isEmpty, title != Self.placeholderTitle { return title }
        return detail.isEmpty ? nil : detail
    }

    var url: URL? { URL(string: "claude://claude.ai/epitaxy/" + localId) }

    // Opens the project with this thread beside its chat; nil if the thread has no project or its ids
    // can't be found. The record doesn't hold them, but the session's own instructions, saved near the
    // start of its transcript, include the thread's web link. Read on click only.
    func projectURL(transcripts: URL = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".claude/projects")) -> URL? {
        if let path = log.thread { return URL(string: "claude://claude.ai/" + path) }
        guard inProject, Self.isHookId(cliSessionId),
              let folders = try? FileManager.default.contentsOfDirectory(at: transcripts, includingPropertiesForKeys: nil)
        else { return nil }
        for folder in folders {
            let file = folder.appendingPathComponent(cliSessionId + ".jsonl")
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let h = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? h.close() }
            if let head = try? h.read(upToCount: 4 << 20), let path = Self.projectPath(in: head) {
                return URL(string: "claude://claude.ai/" + path)
            }
        }
        return nil
    }

    // Only the saved instructions count: messages and tool output can quote other threads' links.
    // A line cut off by the read limit isn't valid JSON, so it is skipped.
    static func projectPath(in transcript: Data) -> String? {
        let marker = Data("\"prompt_snapshot\"".utf8)
        let link = "(?<=\\[project thread\\]\\(https://claude\\.ai/)code/project/chan_[A-Za-z0-9]{6,120}\\?thread=cmsg_[A-Za-z0-9]{6,120}(?=\\))"
        for line in transcript.split(separator: 0x0A) where line.range(of: marker) != nil {
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let a = o["attachment"] as? [String: Any], a["type"] as? String == "prompt_snapshot",
                  let prompt = a["systemPrompt"] as? [String] else { continue }
            for text in prompt {
                if let r = text.range(of: link, options: .regularExpression) { return String(text[r]) }
            }
        }
        return nil
    }

    // Finished a turn and still open: nothing is running, and nobody resolved it. Sessions that never
    // wrote to the person are helpers of another thread, not threads of their own.
    var idle: Bool { inProject && !archived && !blocked && log.speaks && !log.resolved }

    static func isLocalId(_ s: String) -> Bool {
        s.range(of: "^local_[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil
    }
    static func isHookId(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil
    }
    static func oneLine(_ s: String?) -> String {
        (s ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// The state of a project's thread, from its transcript: the desktop records don't say whether a thread
// was resolved. Transcripts are append-only and can be large, so only new lines are read each time.
struct ThreadLog {
    private(set) var thread: String?   // the thread's link path; sessions of the same thread share it
    private(set) var posted = false    // has written to the person
    private(set) var speaks = false    // has written to the person, or resolved or reopened the thread
    private(set) var resolved = false  // resolved, with no message to the thread since
    private var offset: UInt64 = 0
    private var tail = Data()          // the last bytes read, to notice a rewritten file
    private enum Call { case post, resolve(Bool) }
    private var calls: [String: Call] = [:]  // calls without a result yet; a failed one changes nothing

    // Without one of these strings a line can't change the state, so it isn't parsed.
    private static let always = markers("set_thread_resolved", "<wake ", "<relay ", "<coordinator-relay")
    private static let forThread = markers("\"prompt_snapshot\"")
    private static let forPosted = markers("post_message", "post_widget", "request_decision")
    private static func markers(_ s: String...) -> [Data] { s.map { Data($0.utf8) } }

    private func matters(_ line: Data) -> Bool {
        func has(_ m: [Data]) -> Bool { m.contains { Self.contains(line, $0) } }
        return has(calls.keys.map { Data($0.utf8) }) || has(Self.always) || (thread == nil && has(Self.forThread)) || (!posted && has(Self.forPosted))
    }

    mutating func update(from file: URL) {
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let h = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return }
        let from = offset - UInt64(tail.count)
        if size < offset || (try? h.seek(toOffset: from)) == nil || (try? h.read(upToCount: tail.count)) ?? Data() != tail {
            self = ThreadLog()
        }
        guard size > offset, (try? h.seek(toOffset: offset)) != nil else { return }
        var rest = Data()
        while true {
            let more = autoreleasepool { () -> Bool in
                guard let chunk = try? h.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
                let start = rest.count
                rest.append(chunk)
                guard let end = rest[start...].lastIndex(of: 0x0A) else { return true }
                let lines = rest[...end]
                Self.eachLine(in: lines) { read($0) }
                offset += UInt64(lines.count)
                tail = Data(lines.suffix(256))
                rest = Data(rest[(end + 1)...])  // a line still being written is read next time
                return true
            }
            if !more { return }
        }
    }

    mutating func read(_ line: Data) {
        guard matters(line),
              let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              o["isSidechain"] as? Bool != true else { return }
        let content = (o["message"] as? [String: Any])?["content"]
        let blocks = content as? [[String: Any]] ?? []
        switch o["type"] as? String {
        case "assistant":
            for b in blocks where b["type"] as? String == "tool_use" {
                // The project's own tools only: other services have a post_message too.
                guard let name = b["name"] as? String, name.hasPrefix("mcp__hearthbot__") else { continue }
                let tool = name.dropFirst("mcp__hearthbot__".count)
                guard let id = b["id"] as? String, !id.isEmpty else { continue }
                if !posted, ["post_message", "post_widget", "request_decision"].contains(tool) { calls[id] = .post }
                if tool == "set_thread_resolved", let on = (b["input"] as? [String: Any])?["resolved"] as? Bool { calls[id] = .resolve(on) }
            }
        case "user":
            for b in blocks where b["type"] as? String == "tool_result" {
                guard let id = b["tool_use_id"] as? String, let call = calls.removeValue(forKey: id),
                      b["is_error"] as? Bool != true else { continue }
                switch call {
                case .post: posted = true; speaks = true
                case .resolve(let on): resolved = on; speaks = true
                }
            }
            let text = content as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if Self.reopens(text) { resolved = false }
        case "attachment":
            guard let a = o["attachment"] as? [String: Any] else { return }
            if a["type"] as? String == "prompt_snapshot" {
                if thread == nil { thread = DesktopRecord.projectPath(in: line) }
            } else if a["type"] as? String == "queued_command" {  // a message that arrived mid-turn
                let parts = (a["prompt"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                if Self.reopens(a["prompt"] as? String ?? parts.joined(separator: "\n")) { resolved = false }
            }
        default: break
        }
    }

    // A message to the thread, from the person or passed on by the project's coordinator, reopens it.
    // Other wakes, such as pull request events, don't.
    private static func reopens(_ text: String) -> Bool {
        let t = text.drop(while: \.isWhitespace)
        return t.hasPrefix("<relay ") || t.hasPrefix("<coordinator-relay")
            || (t.hasPrefix("<wake ") && t.contains("trust=\"principal\""))
    }

    // Data's own split goes byte by byte, which takes seconds on large transcripts.
    private static func eachLine(in data: Data, _ body: (Data) -> Void) {
        data.withUnsafeBytes { raw in
            guard var p = raw.baseAddress else { return }
            let end = p + raw.count
            while p < end {
                let stop = memchr(p, 0x0A, end - p).map { UnsafeRawPointer($0) } ?? end
                if stop > p { body(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: p), count: stop - p, deallocator: .none)) }
                p = stop + 1
            }
        }
    }

    private static func contains(_ line: Data, _ needle: Data) -> Bool {
        line.withUnsafeBytes { l in needle.withUnsafeBytes { n in
            memmem(l.baseAddress!, l.count, n.baseAddress!, n.count) != nil
        } }
    }
}

struct DesktopSnapshot {
    static let waitingMaxAge: Double = 7 * 86400
    static let idleMaxAge: Double = 30 * 86400
    private(set) var byCLI: [String: DesktopRecord] = [:]
    private var records: [DesktopRecord] = []  // newest first, one per hook session id

    // Without a hook id a record can't be matched to its live session, so it is left out: it could
    // otherwise show as waiting while that session works.
    init(_ all: [DesktopRecord] = []) {
        var seen = Set<String>()
        for r in all.sorted(by: { ($0.lastActivity, $0.localId) > ($1.lastActivity, $1.localId) })
        where !r.cliSessionId.isEmpty && byCLI[r.cliSessionId] == nil && seen.insert(r.localId).inserted {
            byCLI[r.cliSessionId] = r
            records.append(r)
        }
    }

    // Newest first. `busy`: hook ids that are working or have their own permission row right now.
    // `hidden`: local id -> the activity time it was hidden at; new activity brings the row back.
    func waiting(now: Double, busy: Set<String>, hidden: [String: Double]) -> [DesktopRecord] {
        listed(maxAge: Self.waitingMaxAge, now: now, busy: busy, hidden: hidden) { $0.blocked && !$0.log.resolved }
    }

    // Open project threads that aren't running and didn't say they need the person: often the forgotten ones.
    func idle(now: Double, busy: Set<String>, hidden: [String: Double]) -> [DesktopRecord] {
        listed(maxAge: Self.idleMaxAge, now: now, busy: busy, hidden: hidden, where: \.idle)
    }

    private func listed(maxAge: Double, now: Double, busy: Set<String>, hidden: [String: Double],
                        where matches: (DesktopRecord) -> Bool) -> [DesktopRecord] {
        // A thread can move to a new session; the newest one that wrote to the person, or
        // resolved or reopened it, speaks for it.
        var newest: [String: String] = [:]
        return records.filter { r in
            if let t = r.log.thread {
                if newest[t] != nil { return false }
                if r.log.speaks { newest[t] = r.localId }
            }
            return matches(r) && !r.archived && (-3600...maxAge).contains(now - r.lastActivity)
                && !busy.contains(r.cliSessionId) && hidden[r.localId] != r.lastActivity
        }
    }
}

// Scans off the main thread and re-parses only files whose modification date changed.
final class DesktopSessions {
    private let root: URL
    private let queue = DispatchQueue(label: "claudestatusbar.desktop-sessions", qos: .utility)
    private var cache: [String: (mtime: Date, record: DesktopRecord?)] = [:]  // queue only
    private var logs: [String: (file: URL, log: ThreadLog)] = [:]             // queue only, by hook session id
    private var missing: [String: Double] = [:]                               // queue only: when to look again
    private let transcripts: URL
    private var scanning = false                                              // main thread only
    private var lastScan = Date.distantPast                                   // main thread only
    private(set) var snapshot = DesktopSnapshot()                             // main thread only

    init(root: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"),
         transcripts: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects")) {
        self.root = root
        self.transcripts = transcripts
    }

    func refresh(every interval: TimeInterval = 3) {
        guard !scanning, Date().timeIntervalSince(lastScan) >= interval else { return }
        scanning = true; lastScan = Date()
        queue.async { [weak self] in
            guard let self else { return }
            // The first read of the transcripts takes seconds, so show what the records alone say meanwhile.
            if self.cache.isEmpty {
                let early = DesktopSnapshot(self.readRecords(now: Date()))
                DispatchQueue.main.async { self.snapshot = early }
            }
            let next = self.scan()
            DispatchQueue.main.async { self.snapshot = next; self.scanning = false }
        }
    }

    func scan(now: Date = Date()) -> DesktopSnapshot {
        DesktopSnapshot(withLogs(readRecords(now: now), now: now.timeIntervalSince1970))
    }

    private func readRecords(now: Date) -> [DesktopRecord] {
        let fm = FileManager.default
        func children(_ u: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: [.contentModificationDateKey],
                                         options: .skipsHiddenFiles)) ?? []
        }
        var next: [String: (mtime: Date, record: DesktopRecord?)] = [:]
        for file in children(root).flatMap(children).flatMap(children)
        where file.pathExtension == "json" && file.lastPathComponent.hasPrefix("local_") {
            guard let m = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            if let hit = cache[file.path], hit.mtime == m { next[file.path] = hit; continue }
            autoreleasepool {
                let json = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                // Caught mid-write: keep the previous record for a minute at most, uncached so the next scan retries.
                guard let json else {
                    if let old = cache[file.path], now.timeIntervalSince(m) < 60 { next[file.path] = (.distantPast, old.record) }
                    return
                }
                next[file.path] = (m, DesktopRecord(json: json))
            }
        }
        cache = next
        return next.values.compactMap(\.record)
    }

    // Reads the transcripts of recent project threads. Archived ones too: one may have resolved a thread
    // that also has an older session.
    private func withLogs(_ records: [DesktopRecord], now: Double) -> [DesktopRecord] {
        let wanted = Set(records.filter { $0.inProject && now - $0.lastActivity < DesktopSnapshot.idleMaxAge }
            .map(\.cliSessionId))
        logs = logs.filter { wanted.contains($0.key) }
        missing = missing.filter { wanted.contains($0.key) }
        var folders: [URL]?
        return records.map { r in
            let id = r.cliSessionId
            guard wanted.contains(id), DesktopRecord.isHookId(id) else { return r }
            if logs[id] == nil, now - (missing[id] ?? 0) >= 60 {
                if folders == nil {
                    folders = (try? FileManager.default.contentsOfDirectory(at: transcripts, includingPropertiesForKeys: nil)) ?? []
                }
                let file = folders!.map { $0.appendingPathComponent(id + ".jsonl") }
                    .first { FileManager.default.fileExists(atPath: $0.path) }
                if let file { logs[id] = (file, ThreadLog()); missing[id] = nil } else { missing[id] = now }
            }
            guard var entry = logs[id] else { return r }
            logs[id] = nil
            entry.log.update(from: entry.file)
            if FileManager.default.fileExists(atPath: entry.file.path) { logs[id] = entry }  // moved: look again
            var out = r
            out.log = entry.log
            return out
        }
    }
}
