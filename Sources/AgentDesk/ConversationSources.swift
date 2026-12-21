import Foundation
import Darwin
import SQLite3
import AppKit
import Security

// Separate from WorkBuddy's Profile: a source is never a WorkBuddy instance or group.
enum ConversationSource: String, CaseIterable, Identifiable, Sendable {
    case workBuddy = "WorkBuddy", codex = "Codex", chatGPT = "ChatGPT", dot = "Dot"
    var id: String { rawValue }
    static let gptSources:[Self]=[.codex,.chatGPT,.dot]
    var isCloud: Bool { self == .chatGPT || self == .dot }
    var icon: String {
        switch self {
        case .workBuddy: return "square.grid.2x2"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .chatGPT: return "bubble.left.and.bubble.right"
        case .dot: return "circle.dotted"
        }
    }
    func feed(in home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/BuddyDesk/Feeds/\(rawValue.lowercased()).json")
    }
}

struct ConversationRow: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let updated: Date
    let source: ConversationSource
    var recordedPhase: RunPhase = .unknown
    var phaseDate: Date? = nil
    var phaseIsHistorical = false
    // Local identifier namespace only; never exported or shown to the user.
    var accountScope:String?
    var explicitTaskReport=false
    var pinnedPrivateLink=false
    var listKey:String { source.rawValue+"|"+(pinnedPrivateLink ? "explicit-link" : (accountScope ?? "single-local-scope"))+"|"+id }
    var platformLabel:String {
        if source == .codex {return "Codex · 本机"}
        if source == .chatGPT && explicitTaskReport {return "ChatGPT Work"}
        return source.rawValue
    }

    // An unfinished turn is not a heartbeat. Age only EXPIRES explicit evidence;
    // neither an app process nor an mtime can turn something into a running task.
    func phase(at now: Date) -> RunPhase {
        switch recordedPhase {
        case .running, .planning, .waiting:
            guard let stamp = phaseDate, now >= stamp, now.timeIntervalSince(stamp) < (explicitTaskReport ? TaskReportEvent.silenceSeconds : 30) else { return .unknown }
        default: break
        }
        return recordedPhase
    }

    var destination: URL? {
        guard !explicitTaskReport,let uuid = UUID(uuidString: id)?.uuidString.lowercased() else { return nil }
        switch source {
        case .codex: return URL(string: "codex://threads/\(uuid)")
        case .chatGPT: return URL(string: "https://chatgpt.com/c/\(uuid)")
        case .workBuddy, .dot: return nil
        }
    }

    static func cleanName(_ input: String?, source: ConversationSource) -> String {
        let text = String((input ?? "").prefix(160)).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !(0x202a...0x202e).contains($0.value)
                && !(0x2066...0x2069).contains($0.value)
        }
        let clean = String(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "未命名的 \(source.rawValue) 会话" : clean
    }
}

struct ConversationSnapshot: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case disabled, checking, missing, protectedData, unsupported, readingError
        case local(phaseIndex: Bool), feed, bridgeWaiting, bridgeLive, bridgeDisconnected, taskJournal
    }
    var mode: Mode
    var rows: [ConversationRow] = []
    var syncDate: Date?
    var ready: Bool {
        switch mode { case .local, .feed, .bridgeLive, .taskJournal: return true; default: return false }
    }
}

enum ConversationFiles {
    struct Stamp: Equatable, Sendable {
        let inode: UInt64, size: Int64, time: Int, nanos: Int, changed: Int, changedNanos: Int
    }
    static func stamp(_ file: URL) -> Stamp? {
        var s = stat()
        guard lstat(file.path, &s) == 0 else { return nil }
        return Stamp(inode: UInt64(s.st_ino), size: s.st_size, time: s.st_mtimespec.tv_sec,
                     nanos: s.st_mtimespec.tv_nsec, changed: s.st_ctimespec.tv_sec, changedNanos: s.st_ctimespec.tv_nsec)
    }
    static func isOwned(_ url: URL, directory: Bool = false, privateOnly: Bool = false) -> Bool {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_uid == geteuid(),
              (s.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
              s.st_mode & (privateOnly ? 0o077 : 0o022) == 0 else { return false }
        return directory || s.st_nlink == 1
    }
    static func paths(_ source: ConversationSource, home: URL) -> [URL] {
        if source.isCloud {
            let f = source.feed(in: home)
            return [f, f.deletingLastPathComponent(), f.deletingLastPathComponent().deletingLastPathComponent()]
        }
        let folder = home.appendingPathComponent(".codex")
        return [folder] + ["state_5.sqlite", "thread_history_1.sqlite"].flatMap { db in
            ["", "-wal", "-journal"].map { folder.appendingPathComponent(db + $0) }
        }
    }
    // Data is local to this macOS user. A feed is a full atomic snapshot, never
    // append-only; removed or inaccessible rows must disappear on the next read.
    static func load(_ source: ConversationSource, home: URL, now: Date) -> ConversationSnapshot {
        if source == .codex { return CodexIndex.load(home: home, now: now) }
        guard source.isCloud else { return .init(mode: .unsupported) }
        let file = source.feed(in: home), folder = file.deletingLastPathComponent()
        guard stamp(file) != nil else { return .init(mode: .missing) }
        guard isOwned(folder, directory: true), isOwned(folder.deletingLastPathComponent(), directory: true),
              isOwned(file, privateOnly: true) else { return .init(mode: .protectedData) }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .init(mode: .readingError) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        let limit = 2 * 1024 * 1024
        guard fstat(fd,&st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0,
              st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_size > 0, st.st_size <= limit,
              let data = try? handle.read(upToCount: limit+1), data.count == st.st_size else { return .init(mode: .readingError) }
        return parseFeed(data, source: source, now: now)
    }

    static func parseFeed(_ data: Data, source: ConversationSource, now: Date) -> ConversationSnapshot {
        let bad = ConversationSnapshot(mode: .unsupported)
        guard source.isCloud, data.count <= 2 * 1024 * 1024,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
              Set(obj.keys) == Set(["version","source","syncedAtMs","sessions"]),
              let version = obj["version"] as? NSNumber, version.intValue == 1, version.stringValue == "1",
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              obj["source"] as? String == source.rawValue,
              let sync = History.date(obj["syncedAtMs"]), sync <= now.addingTimeInterval(30),
              let entries = obj["sessions"] as? [[String:Any]], entries.count <= 2000 else { return bad }
        var rows: [ConversationRow] = []
        var seen = Set<String>()
        for entry in entries {
            guard Set(entry.keys).isSubset(of: ["id","title","updatedAtMs","status","statusAtMs"]),
                  let value = entry["id"] as? String, let rawID = UUID(uuidString: value),
                  seen.insert(rawID.uuidString).inserted,
                  let updated = History.date(entry["updatedAtMs"]), updated <= sync.addingTimeInterval(1),
                  entry["title"] == nil || (entry["title"] as? String).map({ $0.utf8.count <= 640 }) == true,
                  entry["status"] == nil || entry["status"] is String,
                  let phase = RunPhase(rawValue: entry["status"] as? String ?? "unknown") else { return bad }
            let phaseDate = History.date(entry["statusAtMs"])
            if phase != .unknown {
                guard let stamp = phaseDate, stamp >= updated, stamp <= sync else { return bad }
            } else if entry["statusAtMs"] != nil { return bad }
            rows.append(.init(id: rawID.uuidString.lowercased(),
                              title: ConversationRow.cleanName(entry["title"] as? String, source: source),
                              updated: updated, source: source, recordedPhase: phase, phaseDate: phaseDate,
                              phaseIsHistorical: [.completed,.failed,.stopped].contains(phase)))
        }
        return .init(mode: .feed, rows: rows.sorted(by: newest), syncDate: sync)
    }
    static func newest(_ a: ConversationRow, _ b: ConversationRow) -> Bool {
        a.updated == b.updated ? a.id < b.id : a.updated > b.updated
    }
}

// Fixed local schema only. No app-storage, tokens, remote calls, prompt/preview
// columns, thread items, transcript logs, or SELECT * are used.
private final class MetadataDB {
    private let db: OpaquePointer
    init?(_ url: URL) {
        guard ConversationFiles.isOwned(url),
              ConversationFiles.stamp(URL(fileURLWithPath: url.path+"-journal")) == nil else { return nil }
        let wal = URL(fileURLWithPath: url.path+"-wal"), shm = URL(fileURLWithPath: url.path+"-shm")
        let sidecars = ConversationFiles.stamp(wal) != nil || ConversationFiles.stamp(shm) != nil
        if sidecars && !(ConversationFiles.isOwned(wal) && ConversationFiles.isOwned(shm)) { return nil }
        // When WAL has already closed, immutable prevents SQLite creating fresh
        // -wal / -shm files. The monitor rechecks file generation after each read.
        let path = url.absoluteString + (sidecars ? "?mode=ro" : "?mode=ro&immutable=1")
        var ptr: OpaquePointer?
        let options = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &ptr, options, nil) == SQLITE_OK, let target = ptr,
              sqlite3_db_readonly(target, "main") == 1 else {
            if let ptr { sqlite3_close(ptr) }
            return nil
        }
        db = target
        sqlite3_busy_timeout(db, 60)
        sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN", nil, nil, nil)
    }
    deinit { sqlite3_close_v2(db) }
    func prepare(_ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt, sqlite3_stmt_readonly(stmt) != 0 else { return nil }
        return stmt
    }
    func hasTable(_ table: String) -> Bool {
        // Table names only come from the two constants below, never a feed.
        guard let s = prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='\(table)'") else { return false }
        defer { sqlite3_finalize(s) }
        return sqlite3_step(s) == SQLITE_ROW
    }
    static func text(_ s: OpaquePointer, _ n: Int32) -> String? {
        guard let p = sqlite3_column_text(s,n), sqlite3_column_bytes(s,n) <= 1024 else { return nil }
        return String(bytes:UnsafeBufferPointer(start:p,count:Int(sqlite3_column_bytes(s,n))),encoding:.utf8)
    }
}

private enum CodexIndex {
    static func load(home: URL, now: Date) -> ConversationSnapshot {
        let dir = home.appendingPathComponent(".codex")
        let file = dir.appendingPathComponent("state_5.sqlite")
        guard ConversationFiles.stamp(file) != nil else { return .init(mode: .missing) }
        guard ConversationFiles.isOwned(dir, directory: true), ConversationFiles.isOwned(file) else {
            return .init(mode: .protectedData)
        }
        guard let state = MetadataDB(file) else { return .init(mode: .readingError) }
        guard state.hasTable("threads"),
              let scope = state.prepare("""
              SELECT count(DISTINCT NULLIF(creator_user_id,'')), count(DISTINCT NULLIF(creator_account_id,''))
              FROM threads
              """) else { return .init(mode: .unsupported) }
        defer { sqlite3_finalize(scope) }
        guard sqlite3_step(scope) == SQLITE_ROW else { return .init(mode: .readingError) }
        // Never mix sign-ins or revive unowned legacy rows.
        guard sqlite3_column_int(scope,0) == 1, sqlite3_column_int(scope,1) == 1 else {
            return .init(mode: .protectedData)
        }
        guard let names = state.prepare("""
            SELECT id, substr(name,1,160), COALESCE(NULLIF(updated_at_ms,0),updated_at*1000)
            FROM threads WHERE archived=0 AND thread_source='user'
              AND source IN ('vscode','cli','exec','appServer')
              AND creator_user_id<>'' AND creator_account_id<>''
              AND agent_role IS NULL AND attached_thread_parent_id IS NULL
            ORDER BY 3 DESC, 1 LIMIT 2000
            """) else { return .init(mode: .unsupported) }
        defer { sqlite3_finalize(names) }

        let history = MetadataDB(dir.appendingPathComponent("thread_history_1.sqlite"))
        defer { withExtendedLifetime(history) {} }
        let latest = history?.hasTable("thread_turns") == true ? history?.prepare("""
            SELECT status, started_at, completed_at FROM thread_turns
            WHERE thread_id=?1 ORDER BY rollout_ordinal DESC LIMIT 1
            """) : nil
        defer { if let latest { sqlite3_finalize(latest) } }
        var rows: [ConversationRow] = [], code = sqlite3_step(names)
        var seen = Set<String>()
        while code == SQLITE_ROW {
            defer { code = sqlite3_step(names) }
            guard let raw = MetadataDB.text(names,0), let uuid = UUID(uuidString:raw),
                  seen.insert(uuid.uuidString).inserted,
                  let date = History.date(NSNumber(value:sqlite3_column_int64(names,2))),
                  date <= now.addingTimeInterval(30) else { continue }
            var row = ConversationRow(id: uuid.uuidString.lowercased(),
                title: ConversationRow.cleanName(MetadataDB.text(names,1), source:.codex),
                updated: date, source: .codex)
            if let latest {
                sqlite3_reset(latest)
                sqlite3_bind_text(latest,1,raw,-1,unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                let result = sqlite3_step(latest)
                if result == SQLITE_ROW {
                    let start = Date(timeIntervalSince1970: Double(sqlite3_column_int64(latest,1)))
                    let end = Date(timeIntervalSince1970: Double(sqlite3_column_int64(latest,2)))
                    let status = MetadataDB.text(latest,0)
                    if status == "inProgress", sqlite3_column_type(latest,2) == SQLITE_NULL,
                       start <= now, start >= date.addingTimeInterval(-30) {
                        row.recordedPhase = .running
                        row.phaseDate = start
                    } else if end >= start, end <= now.addingTimeInterval(1), start.timeIntervalSince1970 > 946_684_800 {
                        row.recordedPhase = ["completed":.completed, "failed":.failed, "interrupted":.stopped][status ?? ""] ?? .unknown
                        row.phaseDate = end
                        row.phaseIsHistorical = row.recordedPhase != .unknown
                    }
                } else if result != SQLITE_DONE { return .init(mode: .readingError) }
            }
            rows.append(row)
        }
        guard code == SQLITE_DONE else { return .init(mode: .readingError) }
        return .init(mode: .local(phaseIndex:latest != nil), rows:rows, syncDate:now)
    }
}
