import Foundation
import CryptoKit

@MainActor enum ChatGPTIntegrationTests {
    static let testID="12345678-1234-4234-8234-123456789abc"
    static func links() {
        let path="/c/"+testID
        check(ChatGPTPrivateLink.id("https://chatgpt.com"+path)==testID,"A manually given standard private ChatGPT link can be pinned")
        check(ChatGPTPrivateLink.id("  https://chatgpt.com"+path.uppercased().replacingOccurrences(of:"/C/",with:"/c/")+"\n")==testID,"Copy/paste trims outside whitespace and canonicalizes only UUID hex")
        let rejected=["https://chatgpt.com/share/"+testID,"https://chatgpt.com/g/g-any",
            "http://chatgpt.com"+path,"https://chat.openai.com"+path,"https://www.chatgpt.com"+path,
            "https://chatgpt.com:443"+path,"https://user@chatgpt.com"+path,
            "https://chatgpt.com@else.invalid"+path,"https://chatgpt.com.else.invalid"+path,
            "https://chatgpt.com"+path+"?redirect=other","https://chatgpt.com"+path+"#anchor",
            "https://chatgpt.com"+path+"/","https://chatgpt.com/%63/"+testID,
            "https://chatgpt.com"+path+"\nhttps://chatgpt.com"+path,"https://chatgpt.com/c/not-a-uuid",
            "file:///tmp/credentials","javascript:alert(1)","https://chatgpt.com//c/"+testID,
            "https://ｃhatgpt.com"+path, "https://chatgpt.com/c/12345678123442348234123456789abc"]
        check(rejected.allSatisfy{ChatGPTPrivateLink.id($0)==nil},"Reject share, redirect, userinfo, non-standard paths, query and untrusted targets")

        let fm=FileManager.default,home=URL(fileURLWithPath:"/private/tmp/ad-links-"+UUID().uuidString.prefix(8))
        try! fm.createDirectory(at:home,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer{try? fm.removeItem(at:home)}
        let store=ChatGPTBookmarkStore(home:home)
        check((try? store.load().get())?.isEmpty==true,"A new profile never discovers or silently adds ChatGPT links")
        let saved=try! store.adding("https://chatgpt.com"+path,alias:"合成别名")
        check(saved.count==1 && saved[0].title=="合成别名" && saved[0].row.phase(at:Date()) == .unknown,
              "Pinned chat stores a local title and no task or read status")
        check(saved[0].row.destination?.absoluteString=="https://chatgpt.com"+path,
              "Native card is routed only to the canonical private ChatGPT URL")
        check((try? store.adding("https://chatgpt.com/c/"+testID.uppercased(),alias:"不可覆盖"))==nil,"Canonical UUID deduplicates repeated additions")
        check(ConversationFiles.isOwned(store.file,privateOnly:true),"Pin store is owned and mode 0600, separate from task journals")
        let second=ConversationMonitor(home:home,defaults:nil)
        second.loadChatGPTBookmarks()
        check(second.chatGPTBookmarks.first?.title=="合成别名" && second.unifiedRows.first?.pinnedPrivateLink==true,
              "Explicit link survives reloading and enters the unified timeline")
        second.startBridge(.chatGPT)
        check(second.chatGPTWorkBadge=="等待任务上报" && second.unifiedRows.first?.pinnedPrivateLink==true,
              "Enabling independent Work reports preserves the explicit manual link")
        second.stopBridge(.chatGPT)
        check(second.unifiedRows.first?.pinnedPrivateLink==true,"Revoking Work does not remove the explicit link")
        check((try? store.removing(testID))?.isEmpty==true && !fm.fileExists(atPath:store.file.path),
              "Removing the last link removes its persisted local file")
        let outside=home.appendingPathComponent("outside")
        try! Data("test".utf8).write(to:outside)
        try! fm.createSymbolicLink(at:store.file,withDestinationURL:outside)
        check((try? store.load().get())==nil && (try? store.adding("https://chatgpt.com"+path,alias:"bad"))==nil,
              "Unexpected symbolic file cannot be read or replaced by the private link store")
        print("CHATGPT_PRIVATE_LINK_POLICY_OK")
    }

    static func work() {
        let home=URL(fileURLWithPath:"/private/tmp/ad-work-"+UUID().uuidString.prefix(8))
        let fm=FileManager.default
        try! fm.createDirectory(at:home,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let suite="local.agentdesk.work-test."+UUID().uuidString
        let defaults=UserDefaults(suiteName:suite)!
        defer {defaults.removePersistentDomain(forName:suite);try? fm.removeItem(at:home)}
        let monitor=ConversationMonitor(home:home,defaults:defaults)
        let work=ConversationSource.chatGPT,dot=ConversationSource.dot
        let workPath=LocalConversationBridgeConfig.root(home).appendingPathComponent("chatgpt-work.json")
        let dotPath=LocalConversationBridgeConfig.file(dot,home)
        check(!fm.fileExists(atPath:workPath.path) && !fm.fileExists(atPath:dotPath.path),"Both task publishers default to unpaired")
        monitor.startBridge(work)
        monitor.startBridge(dot)
        check(fm.fileExists(atPath:workPath.path),"ChatGPT Work creates an independent Work task endpoint and credential")
        func config(_ path:URL)->LocalConversationBridgeConfig {
            try! JSONDecoder().decode(LocalConversationBridgeConfig.self,from:Data(contentsOf:path))
        }
        let w=config(workPath),d=config(dotPath)
        check(w.endpoint != d.endpoint && w.keyBase64 != d.keyBase64 && w.source=="ChatGPT Work" && d.source=="Dot",
              "Work and Dot scopes, endpoints and signing keys are different")
        let scope=String(repeating:"a",count:64),other=String(repeating:"b",count:64),id=UUID().uuidString,id2=UUID().uuidString
        func event(_ source:String,_ revision:Int,_ state:String,scope key:String?=nil,task:String?=nil,eid:String=UUID().uuidString,extra:[String:Any]=[:])->Data {
            let now=Int64(Date().timeIntervalSince1970*1000)
            var data:[String:Any]=["version":2,"source":source,"accountScope":key ?? scope,"eventId":eid,
                "taskId":task ?? id,"revision":revision,"state":state,"occurredAtMs":now,"sentAtMs":now,"title":"本地合成 Work 样例"]
            extra.forEach{data[$0.key]=$0.value}
            return try! JSONSerialization.data(withJSONObject:data)
        }
        func send(_ data:Data,_ target:LocalConversationBridgeConfig,_ signer:LocalConversationBridgeConfig?=nil)->String? {
            let key=SymmetricKey(data:Data(base64Encoded:(signer ?? target).keyBase64)!)
            return LocalConversationBridgeProbe.send(LocalConversationWire.encode(data,key:key),to:target.endpoint)
        }
        func wait(_ predicate:()->Bool)->Bool {
            let start=ProcessInfo.processInfo.systemUptime
            repeat {
                if predicate(){return true}
                _=RunLoop.main.run(mode:.default,before:Date().addingTimeInterval(0.02))
            } while ProcessInfo.processInfo.systemUptime-start<2
            return false
        }
        let first=UUID().uuidString
        check(send(event("ChatGPT Work",1,"running"),w,d)=="rejected\n","Dot credential cannot authenticate to ChatGPT Work")
        check(send(event("Dot",1,"running"),w)=="rejected\n" &&
              send(event("ChatGPT Work",1,"running"),d)=="rejected\n","Source claims cannot cross their dedicated receivers")
        check(send(event("ChatGPT Work",1,"running",extra:["transcript":"fixture"]),w)=="rejected\n","Work cannot send conversation contents")
        check(send(event("ChatGPT Work",1,"running",eid:first),w)=="ok\n","The synthetic Work transport accepts its own explicit event")
        check(wait{monitor.status(work).rows.first?.recordedPhase == .running},"Work task status is based on the accepted explicit event")
        check(monitor.status(work).rows.first?.destination == nil,"Opaque Work task identifiers do not become private chat destinations")
        check(send(event("ChatGPT Work",2,"completed",scope:other),w)=="rejected\n","A new account scope cannot affect the paired Work journal")
        check(send(event("ChatGPT Work",1,"waiting",task:id2),w)=="ok\n","Two Work tasks have independent revisions")
        check(send(event("ChatGPT Work",2,"completed",eid:first),w)=="rejected\n","Work rejects replayed event ID across phases")
        check(send(event("ChatGPT Work",2,"completed"),w)=="ok\n","Work accepts a valid phase transition")
        check(send(event("ChatGPT Work",1,"running"),w)=="rejected\n","An out-of-order Work revision cannot erase a terminal event")
        check(wait{monitor.status(work).rows.count==2},"Updating a Work task preserves the other task")
        let future=Date().addingTimeInterval(31)
        check(monitor.status(work).rows.contains{$0.id==id2.lowercased() && $0.phase(at:future) == .unknown},"Old active Work evidence is not presented as running")
        check(monitor.status(work).rows.contains{$0.id==id.lowercased() && $0.phase(at:future) == .completed},"Work completion is retained without a heartbeat")
        monitor.closeBridgeSockets()
        let restarted=ConversationMonitor(home:home,defaults:defaults)
        restarted.restoreConfiguredBridges()
        let refreshed=config(workPath)
        check(w.keyBase64 != refreshed.keyBase64 && restarted.status(work).rows.count==2,"Work history survives restart but the keys rotate")
        check(send(event("ChatGPT Work",3,"failed",eid:first),refreshed)=="rejected\n","Work anti-replay survives application restart")
        restarted.stopBridge(work)
        check(!fm.fileExists(atPath:workPath.path) && restarted.status(work).rows.isEmpty && fm.fileExists(atPath:dotPath.path),
              "Revoking Work deletes its journal and keeps Dot paired")
        restarted.closeBridgeSockets()
        print("CHATGPT_WORK_SYNTHETIC_TRANSPORT_OK")
    }
}
