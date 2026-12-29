import Foundation

// Fork addition: reads the Claude desktop app's own session records, for the three things the
// documented hooks don't carry: a session's title, whether it is waiting on the person (also after
// its process has exited), and the id that opens it. The record format is undocumented, so every
// field is optional and a missing or renamed one falls back to upstream behavior.
struct DesktopRecord: Equatable {
    let localId: String        // "local_<uuid>", the id in the app's session links
    let cliSessionId: String   // the hook session id
    let title: String
    let detail: String         // one-line status the app writes after a turn
    let cwd: String
    let blocked: Bool          // the last turn ended waiting on the person
    let archived: Bool
    let lastActivity: Double   // unix seconds
    let inProject: Bool        // started by a project, as one of its threads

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
        guard inProject, cliSessionId.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil,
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

    static func isLocalId(_ s: String) -> Bool {
        s.range(of: "^local_[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil
    }
    static func oneLine(_ s: String?) -> String {
        (s ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct DesktopSnapshot {
    static let waitingMaxAge: Double = 7 * 86400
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
        records.filter {
            $0.blocked && !$0.archived
                && (-3600...Self.waitingMaxAge).contains(now - $0.lastActivity)
                && !busy.contains($0.cliSessionId) && hidden[$0.localId] != $0.lastActivity
        }
    }
}

// Scans off the main thread and re-parses only files whose modification date changed.
final class DesktopSessions {
    private let root: URL
    private let queue = DispatchQueue(label: "claudestatusbar.desktop-sessions", qos: .utility)
    private var cache: [String: (mtime: Date, record: DesktopRecord?)] = [:]  // queue only
    private var scanning = false                                              // main thread only
    private var lastScan = Date.distantPast                                   // main thread only
    private(set) var snapshot = DesktopSnapshot()                             // main thread only

    init(root: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")) {
        self.root = root
    }

    func refresh(every interval: TimeInterval = 3) {
        guard !scanning, Date().timeIntervalSince(lastScan) >= interval else { return }
        scanning = true; lastScan = Date()
        queue.async { [weak self] in
            guard let self else { return }
            let next = self.scan()
            DispatchQueue.main.async { self.snapshot = next; self.scanning = false }
        }
    }

    func scan(now: Date = Date()) -> DesktopSnapshot {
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
        return DesktopSnapshot(next.values.compactMap(\.record))
    }
}
