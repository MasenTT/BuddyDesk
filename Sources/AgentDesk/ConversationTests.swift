import AppKit
import SwiftUI
import Foundation
import SQLite3

@MainActor enum ConversationTests {
    private static var fixtureRoot: URL {
        // Foundation may normalize /private/var back to /var, a symlink that
        // SQLite rejects with SQLITE_OPEN_NOFOLLOW. Resolve the root via POSIX.
        guard let raw = realpath(FileManager.default.temporaryDirectory.path,nil) else {
            fatalError("Temporary test directory unavailable")
        }
        defer { free(raw) }
        return URL(fileURLWithPath:String(cString:raw),isDirectory:true)
    }
    static func run() {
        check(!TimelineKeyboardOutline.shows(keyboard:false,focused:true) &&
              !TimelineKeyboardOutline.shows(keyboard:true,focused:false) &&
              TimelineKeyboardOutline.shows(keyboard:true,focused:true),
              "The toolbar has a thin inner outline only when focused by keyboard navigation")
        let fm = FileManager.default, now = Date(timeIntervalSince1970: 1_790_000_000)
        let home = fixtureRoot.appendingPathComponent("BuddyDesk-conversations-\(UUID().uuidString)")
        let folder = home.appendingPathComponent(".codex")
        try! fm.createDirectory(at: folder, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:home) }
        let state = folder.appendingPathComponent("state_5.sqlite")
        let history = folder.appendingPathComponent("thread_history_1.sqlite")
        let id = "11111111-1111-4111-8111-111111111111"
        let other = "22222222-2222-4222-8222-222222222222"
        let old = "33333333-3333-4333-8333-333333333333"
        let agents = "44444444-4444-4444-8444-444444444444"
        func edit(_ path: URL, _ format: String) {
            var db: OpaquePointer?
            precondition(sqlite3_open(path.path,&db) == SQLITE_OK)
            precondition(sqlite3_exec(db,format,nil,nil,nil) == SQLITE_OK)
            precondition(sqlite3_close(db) == SQLITE_OK)
        }
        func load(_ source: ConversationSource = .codex) -> ConversationSnapshot {
            ConversationFiles.load(source,home:home,now:now)
        }
        check(load().mode == .missing && load(.chatGPT).mode == .missing && load(.dot).mode == .missing,
              "No fabricated Codex, ChatGPT or Dot sessions on a new installation")
        edit(state,"""
            CREATE TABLE threads(id TEXT PRIMARY KEY, name TEXT, updated_at_ms INTEGER, updated_at INTEGER,
              source TEXT DEFAULT 'vscode', archived INTEGER DEFAULT 0, thread_source TEXT DEFAULT 'user',
              agent_role TEXT, attached_thread_parent_id TEXT, creator_user_id TEXT DEFAULT 'test-user',
              creator_account_id TEXT DEFAULT 'test-account');
            INSERT INTO threads(id,name,updated_at) VALUES ('\(id)','任务甲',1789999998),('\(other)',NULL,1789999100);
            INSERT INTO threads(id,name,updated_at,creator_user_id) VALUES ('\(old)','unowned',1789999999,NULL);
            INSERT INTO threads(id,name,updated_at,agent_role) VALUES ('\(agents)','hidden',1789999999,'worker');
            INSERT INTO threads(id,name,updated_at) VALUES ('not-a-uuid','invalid',1789999999);
            """)
        let noTurns = load()
        print("Fixture status=\(noTurns.mode) rows=\(noTurns.rows.count)")
        check(noTurns.mode == .local(phaseIndex:false) && noTurns.rows.map(\.id) == [id,other],
              "Unnamed and owned local threads load without a body table; unowned, subagent and invalid IDs stay hidden")
        check(noTurns.rows[0].phase(at:now) == .unknown && noTurns.rows[1].title == "未命名的 Codex 会话",
              "No phase or original prompt inferred from names or modification times")
        check(noTurns.rows[0].destination?.absoluteString == "codex://threads/\(id)", "Codex direct link is UUID-only")
        edit(history,"""
            CREATE TABLE thread_turns(thread_id TEXT,rollout_ordinal INTEGER,status TEXT,started_at INTEGER,completed_at INTEGER);
            CREATE INDEX idx_turns ON thread_turns(thread_id,rollout_ordinal);
            INSERT INTO thread_turns VALUES ('\(id)',1,'failed',1789999900,1789999903),
                 ('\(id)',2,'completed',1789999970,1789999998),('\(other)',1,'inProgress',1789999100,NULL);
            """)
        let original = try! Data(contentsOf:state), oldHistory = try! Data(contentsOf:history)
        let initial = load()
        check(initial.mode == .local(phaseIndex:true) && initial.rows[0].phase(at:now) == .completed &&
              initial.rows[0].phaseIsHistorical, "Latest completed turn selected by ordinal and labeled as historical")
        check(initial.rows[1].phase(at:now) == .unknown,"Abandoned inProgress is not a current run")
        check((try! Data(contentsOf:state)) == original && (try! Data(contentsOf:history)) == oldHistory &&
              (try! fm.contentsOfDirectory(atPath:folder.path)).count == 2,
              "Read-only observation does not alter the DB or create SQLite sidecars")
        // Same check interval as DeskView. Measure metadata write -> published model,
        // not the latency of opening an external client.
        let liveMonitor = ConversationMonitor(home:home,defaults:nil)
        func awaitDisplay(_ label:String) -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            var nextPoll = start + 0.35
            while ProcessInfo.processInfo.systemUptime - start < 2 {
                if liveMonitor.status(.codex).rows.first?.title == label {
                    return ProcessInfo.processInfo.systemUptime - start
                }
                if ProcessInfo.processInfo.systemUptime >= nextPoll {
                    liveMonitor.refresh()
                    nextPoll += 0.35
                }
                RunLoop.current.run(until:Date().addingTimeInterval(0.01))
            }
            return .infinity
        }
        liveMonitor.refresh()
        check(awaitDisplay("任务甲") < 1,"Initial Codex scan publishes a synthetic row")
        var measured:[Double] = []
        for index in 1...5 {
            let name = "更新-\(index)"
            edit(state,"UPDATE threads SET name='\(name)' WHERE id='\(id)'")
            measured.append(awaitDisplay(name))
        }
        check((measured.max() ?? .infinity) < 1,"Five Codex metadata changes observed in under one second each")
        print("CODEX_MODEL_LATENCY n=5 max=\(Int(((measured.max() ?? 0)*1000).rounded(.up)))ms (synthetic, not client launch)")
        liveMonitor.setEnabled(false,for:.codex)
        check(liveMonitor.status(.codex).rows.isEmpty,"Disabling a loaded source removes already visible rows")
        let first = ConversationScan.perform(home:home,enabled:[.codex],previous:[:],now:now)
        let repeated = ConversationScan.perform(home:home,enabled:[.codex],previous:first.inputs,now:now)
        check(first.snapshots[.codex]?.rows.count == 2 && repeated.snapshots.isEmpty, "Unchanged files do not trigger another SQLite scan")
        edit(history,"INSERT INTO thread_turns VALUES ('\(id)',3,'inProgress',1789999995,NULL)")
        let fresh = ConversationScan.perform(home:home,enabled:[.codex],previous:first.inputs,now:now)
        check(fresh.snapshots[.codex]?.rows.first?.phase(at:now) == .running, "Fresh explicit inProgress metadata is visible")
        check(fresh.snapshots[.codex]?.rows.first?.phase(at:now.addingTimeInterval(25)) == .unknown, "Unconfirmed live state expires even without file changes")
        for (record,phase) in [("failed",RunPhase.failed),("interrupted",.stopped),("invented",.unknown)] {
            edit(history,"UPDATE thread_turns SET status='\(record)',completed_at=1790000000 WHERE rollout_ordinal=3;")
            check(load().rows[0].phase(at:now) == phase, "Codex \(record) handled conservatively")
        }
        var writer: OpaquePointer?
        precondition(sqlite3_open(state.path,&writer) == SQLITE_OK)
        precondition(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; UPDATE threads SET name='已改名' WHERE id='\(id)'",nil,nil,nil) == SQLITE_OK)
        check(load().rows.first?.title == "已改名","Active WAL rename observed without checkpointing")
        precondition(sqlite3_close(writer) == SQLITE_OK)
        edit(state,"UPDATE threads SET archived=1 WHERE id='\(id)'")
        check(load().rows.map(\.id) == [other], "Archived rows removed")
        edit(state,"UPDATE threads SET creator_account_id='different' WHERE id='\(id)'")
        check(load().mode == .protectedData && load().rows.isEmpty,"Ambiguous account boundary fails closed")
        edit(state,"DROP TABLE threads; CREATE TABLE threads(id text);")
        check(load().mode == .unsupported,"Unrecognized schema does not fall back to conversation body")
        try! fm.moveItem(at:state,to:folder.appendingPathComponent("real.sqlite"))
        try! fm.createSymbolicLink(at:state,withDestinationURL:folder.appendingPathComponent("real.sqlite"))
        check(load().mode == .protectedData,"Symbolic link is not followed")

        let mock = home.appendingPathComponent("fixture.json")
        let ms = 1_790_000_000_000 as Int64
        let entry: [String:Any] = ["id":id,"title":"示例任务","updatedAtMs":ms-100]
        func data(_ source: ConversationSource, _ entries:[[String:Any]], _ stamp: Int64? = nil) -> Data {
            try! JSONSerialization.data(withJSONObject:["version":1,"source":source.id,
              "syncedAtMs":stamp ?? ms, "sessions":entries] as [String:Any])
        }
        func parse(_ source: ConversationSource, _ entries:[[String:Any]]) -> ConversationSnapshot {
            ConversationFiles.parseFeed(data(source,entries),source:source,now:now)
        }
        let chat = parse(.chatGPT,[entry])
        check(chat.mode == .feed && chat.rows.first?.phase(at:now) == .unknown &&
              chat.rows.first?.destination?.absoluteString == "https://chatgpt.com/c/\(id)", "ChatGPT metadata never implies a live status")
        check(parse(.dot,[entry]).rows.first?.destination == nil, "No unverified Dot deep link")
        check(parse(.dot,[entry,entry]).mode == .unsupported,"Duplicate feed IDs rejected")
        check(parse(.dot,[entry.merging(["body":"not-allowed"]) { _,v in v }]).mode == .unsupported, "Feed disallows message fields")
        check(parse(.dot,[entry.merging(["url":"https://example.org"]) { _,v in v }]).mode == .unsupported, "No caller-supplied links")
        check(parse(.dot,[entry.merging(["id":"../../file"]) { _,v in v }]).mode == .unsupported,"Malformed link identifier rejected")
        check(parse(.dot,[entry.merging(["status":"running"]) { _,v in v }]).mode == .unsupported, "Status requires explicit observation time")
        let live = parse(.dot,[entry.merging(["status":"waiting","statusAtMs":ms]) { _,v in v }])
        check(live.rows.first?.phase(at:now) == .waiting && live.rows.first?.phase(at:now.addingTimeInterval(31)) == .unknown,
              "Waiting snapshot expires to unknown, never completed")
        check(ConversationFiles.parseFeed(data(.dot,[entry]),source:.chatGPT,now:now).mode == .unsupported,
              "Cross-source snapshot cannot be imported")
        check(ConversationFiles.parseFeed(data(.dot,[entry],ms+60000),source:.dot,now:now).mode == .unsupported,
              "Future snapshot rejected")
        check(ConversationFiles.parseFeed(Data(count:2*1024*1024+1),source:.dot,now:now).mode == .unsupported,
              "Oversize snapshot rejected")
        for source in [ConversationSource.chatGPT,.dot] {
            try! data(source,[entry]).write(to:mock)
            try! ConversationImport.save(mock,source:source,home:home,now:now)
            let url = source.feed(in:home)
            check(ConversationFiles.isOwned(url,privateOnly:true) && load(source).rows.count == 1,
                  "\(source.id) import is private and readable")
            try! data(source,[entry,entry]).write(to:mock)
            do { try ConversationImport.save(mock,source:source,home:home,now:now); fatalError("invalid import accepted") }
            catch { check(load(source).rows.count == 1,"Invalid import preserves the last approved snapshot") }
            try! data(source,[]).write(to:mock)
            try! ConversationImport.save(mock,source:source,home:home,now:now)
            check(load(source).ready && load(source).rows.isEmpty,"Empty \(source.id) snapshot removes old cards")
            try! fm.setAttributes([.posixPermissions:0o644],ofItemAtPath:url.path)
            check(load(source).mode == .protectedData,"Broadly readable \(source.id) files are not loaded")
        }
        let monitor = ConversationMonitor(home:home,defaults:nil)
        monitor.setEnabled(false,for:.codex)
        check(monitor.status(.codex).mode == .disabled && monitor.status(.codex).rows.isEmpty, "Switch off hides the source immediately")
    }
}
