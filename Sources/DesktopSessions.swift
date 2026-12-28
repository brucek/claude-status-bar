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

    init?(json o: [String: Any]) {
        guard let local = o["sessionId"] as? String, Self.isLocalId(local) else { return nil }
        localId = local
        cliSessionId = o["cliSessionId"] as? String ?? ""
        title = Self.oneLine(o["title"] as? String)
        cwd = o["cwd"] as? String ?? ""
        archived = o["isArchived"] as? Bool ?? true  // unknown: keep it out of the waiting list
        lastActivity = ((o["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0) / 1000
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
