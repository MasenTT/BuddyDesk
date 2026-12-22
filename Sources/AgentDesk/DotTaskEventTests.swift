import CryptoKit
import Darwin
import Foundation

@MainActor enum DotTaskEventTests {
    static func run(realExpiry:Bool) {
        let fm=FileManager.default
        let home=URL(fileURLWithPath:"/private/tmp/ad-event-"+UUID().uuidString.prefix(8))
        try! fm.createDirectory(at:home,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let suite="local.agentdesk.dot.event.test."+UUID().uuidString
        let defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite); try? fm.removeItem(at:home) }
        let monitor=ConversationMonitor(home:home,defaults:defaults)
        let slot=ConversationSource.dot
        let account=String(repeating:"ab",count:32), other=String(repeating:"cd",count:32)
        let task=UUID().uuidString, active=UUID().uuidString, activeEvent=UUID().uuidString
        func ms(_ date:Date)->Int64 { Int64(date.timeIntervalSince1970*1_000) }
        func event(taskID:String=task,eid:String=UUID().uuidString,_ revision:Int,_ phase:String,
                   scope:String=account,offset:Int64=0,extra:[String:Any]=[:])->Data {
            let now=ms(Date())
            var dto:[String:Any]=["version":2,"source":"Dot","accountScope":scope,"eventId":eid,
                "taskId":taskID,"revision":revision,"state":phase,"occurredAtMs":now+offset,
                "sentAtMs":now,"title":"合成任务"]
            for (k,v) in extra {dto[k]=v}
            return try! JSONSerialization.data(withJSONObject:dto)
        }
        func cfg()->LocalConversationBridgeConfig {
            try! JSONDecoder().decode(LocalConversationBridgeConfig.self,
                from:Data(contentsOf:LocalConversationBridgeConfig.file(slot,home)))
        }
        func send(_ data:Data,_ config:LocalConversationBridgeConfig)->String? {
            let key=SymmetricKey(data:Data(base64Encoded:config.keyBase64)!)
            return LocalConversationBridgeProbe.send(LocalConversationWire.encode(data,key:key),to:config.endpoint)
        }
        func wait(_ seconds:Double=2,_ condition:()->Bool)->Bool {
            let deadline=ProcessInfo.processInfo.systemUptime+seconds
            repeat {
                if condition(){return true}
                _=RunLoop.current.run(mode:.default,before:Date().addingTimeInterval(0.02))
            } while ProcessInfo.processInfo.systemUptime<deadline
            return false
        }
        func row(_ m:ConversationMonitor,_ id:String)->ConversationRow? {
            m.status(slot).rows.first { $0.id==id.lowercased() }
        }
        check(!fm.fileExists(atPath:LocalConversationBridgeConfig.file(slot,home).path),"Dot task receiver defaults to unpaired")
        monitor.startBridge(slot)
        let first = cfg()
        check(send(event(1,"running"),first)=="ok\n","Independent Dot v2 task event is accepted")
        check(wait{row(monitor,task)?.recordedPhase == .running},"Dot running state is visible after its explicit event")
        check(send(event(3,"failed",extra:["body":"non-exportable fixture"]),first)=="rejected\n","Dot task payload containing conversation text is rejected")
        check(send(event(3,"failed",scope:other),first)=="rejected\n","Same local connector cannot replace the paired scope")
        check(send(event(3,"failed",offset:-60000),first)=="rejected\n","No offline replay fabricates a recent stage")
        check(send(event(3,"failed",extra:["sentAtMs":true]),first)=="rejected\n","Invalid event timestamp types are rejected")
        check(send(event(taskID:active,eid:activeEvent,1,"waiting"),first)=="ok\n","Two distinct Dot tasks keep independent revisions")
        check(send(event(eid:activeEvent,2,"failed"),first)=="rejected\n","Event ID cannot be reused with another task or phase")
        check(send(event(2,"completed"),first)=="ok\n","The same task moves from running to completed")
        check(wait{row(monitor,task)?.recordedPhase == .completed},"Terminal Dot phase is visible")
        check(send(event(1,"running"),first)=="rejected\n","An out-of-order revision cannot overwrite a terminal phase")
        check(send(event(3,"running"),first)=="rejected\n","A completed task cannot reopen using the same task identifier")
        check(row(monitor,active) != nil,"Full snapshots are not required to preserve another task")
        let passed = realExpiry
            ? wait(34){row(monitor,active)?.phase(at:Date()) == .unknown}
            : row(monitor,active)?.phase(at:Date().addingTimeInterval(31)) == .unknown
        check(passed,"Quiet nonterminal Dot task stays on the board with stale state")
        monitor.expireLiveSources(at:ProcessInfo.processInfo.systemUptime+31,now:Date().addingTimeInterval(31))
        check(row(monitor,task)?.phase(at:Date().addingTimeInterval(31)) == .completed,
              "Terminal Dot rows survive thirty seconds of silence without heartbeats")
        monitor.closeBridgeSockets()
        let restarted=ConversationMonitor(home:home,defaults:defaults)
        restarted.restoreConfiguredBridges()
        let next=cfg()
        check(next.keyBase64 != first.keyBase64,"Restart rotates the event credentials")
        check(row(restarted,task)?.recordedPhase == .completed,"Completed task remains after opening a new local monitor")
        if let completed=row(restarted,task) {
            let cutoff=completed.updated.addingTimeInterval(TaskReportJournal.retainedSeconds)
            restarted.expireLiveSources(now:cutoff.addingTimeInterval(-0.001))
            check(row(restarted,task) != nil,"Dot terminal remains immediately before its retention cutoff")
            restarted.expireLiveSources(now:cutoff.addingTimeInterval(0.001))
            check(row(restarted,task) == nil && !restarted.unifiedRows.contains{$0.id==task.lowercased()},
                  "Idle refresh expires Dot terminal from both views without network or restart")
        } else {check(false,"Dot retention fixture has a completed row")}
        check(send(event(eid:activeEvent,4,"completed"),next)=="rejected\n","Replay protection persists across app restarts")
        check(send(event(taskID:active,4,"completed",scope:other),next)=="rejected\n","Scope persists across app restarts")
        restarted.stopBridge(slot)
        check(restarted.status(slot).rows.isEmpty && !fm.fileExists(atPath:next.endpoint),
              "Revocation removes visible history and the listening socket")
        check(send(event(4,"completed"),next)==nil,"Revoked credentials cannot submit more status")
        let clean=ConversationMonitor(home:home,defaults:defaults)
        clean.restoreConfiguredBridges()
        check(clean.status(slot).rows.isEmpty && !fm.fileExists(atPath:next.endpoint),
              "Revoked task records and pairing do not resurrect at restart")
        print("DOT_TASK_JOURNAL_OK")
    }
}
