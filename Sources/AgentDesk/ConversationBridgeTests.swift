import CryptoKit
import Darwin
import Foundation

// These tests use two synthetic producers and a private /tmp home. They never
// connect to an OpenAI service, real desktop account, or real conversation.
@MainActor enum ConversationBridgeTests {
    static func run(waitForRealExpiry:Bool) {
        let fm=FileManager.default
        let home=URL(fileURLWithPath:"/private/tmp/bdbg-"+UUID().uuidString.prefix(10),isDirectory:true)
        try! fm.createDirectory(at:home,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer{try? fm.removeItem(at:home)}
        let suite="com.buddydesk.localBridgeTest."+UUID().uuidString
        let defaults=UserDefaults(suiteName:suite)!
        defer{defaults.removePersistentDomain(forName:suite)}
        let board=ConversationMonitor(home:home,defaults:defaults,legacyDotSnapshot:true)
        let chat=ConversationSource.chatGPT,dot=ConversationSource.dot
        let id="11111111-1111-4111-8111-111111111111"
        let scope=String(repeating:"a",count:64),otherScope=String(repeating:"b",count:64)
        func millis(_ date:Date)->Int64 { Int64((date.timeIntervalSince1970*1000).rounded(.down)) }
        func event(_ source:ConversationSource,_ seq:Int,_ phase:RunPhase,
                   _ timestamp:Date=Date(),owner:String?=nil,name:String="合成会话",adds:[String:Any]=[:]) -> Data {
            let time=millis(timestamp)
            var row:[String:Any]=["id":id,"title":name,"updatedAtMs":time-1]
            if phase != .unknown {row["status"]=phase.rawValue;row["statusAtMs"]=time}
            for (key,value) in adds {row[key]=value}
            return try! JSONSerialization.data(withJSONObject:["version":1,"source":source.id,
                "accountScope":owner ?? scope,"syncedAtMs":time,"sequence":seq,"sessions":[row]] as [String:Any])
        }
        func config(_ source:ConversationSource)->LocalConversationBridgeConfig {
            let path=LocalConversationBridgeConfig.file(source,home)
            check(ConversationFiles.isOwned(path,privateOnly:true),"Pairing descriptor is owner-only for \(source.id)")
            return try! JSONDecoder().decode(LocalConversationBridgeConfig.self,from:Data(contentsOf:path))
        }
        func key(_ config:LocalConversationBridgeConfig)->SymmetricKey {SymmetricKey(data:Data(base64Encoded:config.keyBase64)!)}
        func send(_ data:Data,_ target:LocalConversationBridgeConfig,trusted:LocalConversationBridgeConfig?=nil)->String? {
            LocalConversationBridgeProbe.send(LocalConversationWire.encode(data,key:key(trusted ?? target)),to:target.endpoint)
        }
        func wait(_ duration:TimeInterval=1.5,_ condition:()->Bool)->Bool {
            let deadline=ProcessInfo.processInfo.systemUptime+duration
            repeat {
                board.expireLiveSources()
                if condition(){return true}
                RunLoop.current.run(until:Date().addingTimeInterval(0.015))
            } while ProcessInfo.processInfo.systemUptime<deadline
            return false
        }

        check(board.status(chat).mode != .bridgeLive && board.status(dot).mode != .bridgeLive,
              "GPT sources never claim live connection by default")
        board.startBridge(chat);board.startBridge(dot)
        defer{board.closeBridgeSockets()}
        check(board.status(chat).mode == .bridgeWaiting && board.status(dot).mode == .bridgeWaiting,
              "Starting the socket does not pretend a producer is connected")
        let chatConfig=config(chat),dotConfig=config(dot)
        check(chatConfig.keyBase64 != dotConfig.keyBase64 && chatConfig.endpoint != dotConfig.endpoint,
              "ChatGPT and Dot have independent credentials and Unix sockets")
        do {
            let second=try LocalConversationBridge(home:home,source:chat){_,_ in}
            second.stop()
            check(false,"Duplicate listener rejected")
        } catch LocalConversationBridge.Setup.alreadyRunning {
            check(true,"Duplicate listener cannot steal the active socket")
        } catch {check(false,"Specific duplicate lock should reject")}
        check(send(event(chat,1,.running),chatConfig,trusted:dotConfig)=="rejected\n",
              "Wrong-source credential cannot produce a ChatGPT event")
        check(send(event(dot,1,.running),chatConfig)=="rejected\n",
              "Signed event with mismatched product is rejected")
        check(send(event(chat,1,.running,Date().addingTimeInterval(-90)),chatConfig)=="rejected\n",
              "Stale authenticated data is rejected")
        check(send(event(chat,1,.running,Date().addingTimeInterval(90)),chatConfig)=="rejected\n",
              "Future authenticated data is rejected")
        check(send(event(chat,1,.running,adds:["body":"synthetic-not-allowed"]),chatConfig)=="rejected\n",
              "Authenticated producer cannot send a transcript field")
        check(board.unifiedRows.isEmpty,"Rejected data changes neither conversation source")

        var times:[Double]=[]
        func measure(_ config:LocalConversationBridgeConfig,_ data:Data,_ label:String,_ condition:()->Bool) {
            let start=ProcessInfo.processInfo.systemUptime
            check(send(data,config)=="ok\n","Socket accepted synthetic "+label)
            check(wait(0.99,condition),"Published "+label+" within one second")
            let elapsed=ProcessInfo.processInfo.systemUptime-start
            times.append(elapsed)
        }
        measure(chatConfig,event(chat,1,.running),"ChatGPT running") {
            board.status(chat).rows.first?.phase(at:Date()) == .running
        }
        measure(dotConfig,event(dot,1,.waiting),"Dot waiting") {
            board.status(dot).rows.first?.phase(at:Date()) == .waiting
        }
        check(board.unifiedRows.count==2 && Set(board.unifiedRows.map(\.listKey)).count==2
            && Set(board.unifiedRows.map(\.title)).count==1 && Set(board.unifiedRows.map(\.id)).count==1,
            "Unified GPT preserves separate sources even when their titles and raw IDs coincide")
        check(board.unifiedRows.first(where:{$0.source==chat})?.destination?.host=="chatgpt.com" &&
              board.unifiedRows.first(where:{$0.source==dot})?.destination==nil,
              "Unified GPT does not mix ChatGPT and Dot links")
        check(send(event(chat,1,.stopped),chatConfig)=="rejected\n",
              "A repeated signed sequence cannot overwrite live status")
        check(send(event(chat,2,.failed,owner:otherScope),chatConfig)=="rejected\n",
              "Paired account cannot switch silently")
        measure(chatConfig,event(chat,2,.completed),"ChatGPT completion") {
            board.status(chat).rows.first?.phase(at:Date()) == .completed
        }
        measure(dotConfig,event(dot,2,.failed),"Dot failure") {
            board.status(dot).rows.first?.phase(at:Date()) == .failed
        }
        if waitForRealExpiry {
            check(wait(31) {
                board.status(chat).mode == .bridgeDisconnected && board.status(dot).mode == .bridgeDisconnected
            },"Both sources expire after the real 30-second silence window")
        } else {
            board.expireLiveSources(at:ProcessInfo.processInfo.systemUptime+31)
            check(board.status(chat).mode == .bridgeDisconnected && board.status(dot).mode == .bridgeDisconnected,
                  "Both sources deny stale live state after the 30-second deadline")
        }
        check(board.unifiedRows.isEmpty,"Expired source keeps no visible stale rows")
        measure(chatConfig,event(chat,3,.waiting),"ChatGPT reconnection") {
            board.status(chat).rows.first?.phase(at:Date()) == .waiting
        }
        measure(dotConfig,event(dot,3,.completed),"Dot reconnection") {
            board.status(dot).rows.first?.phase(at:Date()) == .completed
        }
        let maxMs=Int(((times.max() ?? 0)*1000).rounded(.up))
        check(maxMs<1000,"All six synthetic push-to-GPT-model paths met 1s")
        print("BRIDGE_LATENCY n=\(times.count) max=\(maxMs)ms (local fixture, not upstream cloud)")

        board.setEnabled(false,for:chat)
        check(board.status(chat).mode == .disabled && board.status(dot).mode == .bridgeLive &&
              board.unifiedRows.allSatisfy{$0.source==dot},"Stopping ChatGPT does not affect Dot")
        check(!fm.fileExists(atPath:LocalConversationBridgeConfig.file(chat,home).path) &&
              send(event(chat,4,.completed),chatConfig)==nil,"Revocation removes the credential and socket")
        board.setEnabled(true,for:chat)
        board.startBridge(chat)
        let fresh=config(chat)
        check(fresh.keyBase64 != chatConfig.keyBase64 && board.status(chat).mode == .bridgeWaiting,
              "Re-pairing creates a new product-scoped credential")
        check(send(event(chat,4,.completed),fresh,trusted:chatConfig)=="rejected\n",
              "Revoked keys cannot authenticate to the new listener")
        check(send(event(chat,1,.completed,owner:otherScope),fresh)=="ok\n",
              "An explicit re-pair can authorize another local account scope")
        check(wait{board.status(chat).mode == .bridgeLive},"Fresh authorized pairing is visible")

        board.closeBridgeSockets()
        let next=ConversationMonitor(home:home,defaults:defaults,legacyDotSnapshot:true)
        defer{next.closeBridgeSockets()}
        next.restoreConfiguredBridges()
        let refreshed=config(chat)
        check(refreshed.keyBase64 != fresh.keyBase64 && next.status(chat).mode == .bridgeWaiting,
              "User opt-in survives restart, but credential and live state do not")
        check(send(event(chat,1,.waiting),refreshed)=="rejected\n","Same paired account is required after restart")
        check(send(event(chat,1,.waiting,owner:otherScope),refreshed)=="ok\n","Paired account can connect with the rotated configuration")

        let split=[
            ConversationRow(id:id,title:"same",updated:Date(),source:.chatGPT,accountScope:scope),
            ConversationRow(id:id,title:"same",updated:Date(),source:.chatGPT,accountScope:otherScope),
        ]
        let unified=UnifiedConversations.rows([.init(mode:.feed,rows:split+split)])
        check(unified.count==2,"GPT deduplicates repeated source/account/ID only, not same names or IDs on other scopes")
    }
}
