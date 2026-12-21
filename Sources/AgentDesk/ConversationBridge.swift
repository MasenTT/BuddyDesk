import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import Security

// An explicitly paired, same-macOS-user producer can send metadata. This is
// a local interoperability protocol, not an OpenAI sign-in or cloud API.
enum LocalConversationWire {
    static let maxPayload = 512 * 1024
    static let header = "BUDDYDESK/1 "
    static let clockTolerance: TimeInterval = 20
    static let silenceTimeout: TimeInterval = 30

    struct Event {
        let payload:ConversationSnapshot
        let accountScope:String
        let sequence:Int64
    }

    // A new credential grants a separate sequence and account-binding namespace.
    struct Epoch {
        private(set) var accountScope:String?
        private(set) var highest:Int64=0
        init(expected:String?=nil) { accountScope=expected }
        mutating func accept(_ event:Event) -> Bool {
            guard event.sequence>highest,
                  accountScope == nil || accountScope==event.accountScope else { return false }
            highest=event.sequence
            accountScope=event.accountScope
            return true
        }
    }

    static func encode(_ payload:Data, key:SymmetricKey)->Data {
        let tag=HMAC<SHA256>.authenticationCode(for:payload,using:key)
            .map { String(format:"%02x",$0) }.joined()
        var frame=Data((header+tag+"\n").utf8)
        frame.append(payload)
        return frame
    }

    static func hexTag(_ text:Substring) -> [UInt8]? {
        let bytes=Array(text.utf8)
        guard bytes.count==64 else{return nil}
        @inline(__always) func nibble(_ byte:UInt8)->UInt8? {
            switch byte {
            case 48...57:return byte-48
            case 97...102:return byte-87
            default:return nil
            }
        }
        var result:[UInt8]=[]
        for offset in stride(from:0,to:64,by:2) {
            guard let a=nibble(bytes[offset]),let b=nibble(bytes[offset+1]) else{return nil}
            result.append((a<<4)|b)
        }
        return result
    }

    static func authenticatedPayload(_ bytes:Data,key:SymmetricKey)->Data? {
        let headerBytes=header.utf8.count+64
        guard bytes.count>headerBytes+1,bytes.count<=maxPayload+headerBytes+1,
              bytes[headerBytes]==0x0a,let line=String(data:bytes.prefix(headerBytes),encoding:.ascii),
              line.hasPrefix(header),let tag=hexTag(line.dropFirst(header.count))
        else{return nil}
        let payload=Data(bytes.dropFirst(headerBytes+1))
        guard HMAC<SHA256>.isValidAuthenticationCode(tag,authenticating:payload,using:key) else{return nil}
        return payload
    }

    static func decode(_ bytes:Data, source:ConversationSource, key:SymmetricKey, now:Date) -> Event? {
        guard source.isCloud,let payload=authenticatedPayload(bytes,key:key),
              var raw=(try? JSONSerialization.jsonObject(with:payload)) as? [String:Any],
              Set(raw.keys)==Set(["version","source","syncedAtMs","sessions","accountScope","sequence"]),
              let account=raw.removeValue(forKey:"accountScope") as? String, hexTag(account[...]) != nil,
              let sequence=raw.removeValue(forKey:"sequence") as? NSNumber,
              let serial=Int64(sequence.stringValue),CFGetTypeID(sequence) != CFBooleanGetTypeID(),serial>0,
              let sync=History.date(raw["syncedAtMs"]),
              abs(sync.timeIntervalSince(now))<=clockTolerance,
              let clean=try? JSONSerialization.data(withJSONObject:raw)
        else{return nil}
        var parsed=ConversationFiles.parseFeed(clean,source:source,now:now)
        guard parsed.mode == .feed else{return nil}
        parsed.mode = .bridgeLive
        for index in parsed.rows.indices { parsed.rows[index].accountScope=account }
        return Event(payload:parsed,accountScope:account,sequence:serial)
    }
}

struct LocalConversationBridgeConfig: Codable {
    let version:Int
    let source:String
    let endpoint:String
    let keyBase64:String
    var capability:String?=nil

    static func root(_ home:URL)->URL {
        home.appendingPathComponent("Library/Application Support/BuddyDesk/Bridge")
    }
    static func file(_ source:ConversationSource,_ home:URL)->URL {
        root(home).appendingPathComponent(source.rawValue.lowercased()+".json")
    }
}

private enum BridgeFD {
    static func address(_ path:String)->sockaddr_un? {
        var address=sockaddr_un()
        let name=Array(path.utf8CString)
        guard name.count<=MemoryLayout.size(ofValue:address.sun_path) else{return nil}
        address.sun_family=sa_family_t(AF_UNIX)
        address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of:&address.sun_path) { out in
            name.withUnsafeBytes { out.copyBytes(from:$0) }
        }
        return address
    }
    static func atAddress(_ address:inout sockaddr_un,
                          _ action:(UnsafePointer<sockaddr>,socklen_t)->Int32)->Int32 {
        withUnsafePointer(to:&address){
            $0.withMemoryRebound(to:sockaddr.self,capacity:1){action($0,socklen_t(MemoryLayout<sockaddr_un>.size))}
        }
    }
    static func safeSocket(_ path:URL)->Bool {
        var s=stat()
        return lstat(path.path,&s)==0 && s.st_mode&S_IFMT==S_IFSOCK && s.st_uid==geteuid()
    }
    static func closeOnExec(_ fd:Int32) {
        _=fcntl(fd,F_SETFD,FD_CLOEXEC)
        var on:Int32=1
        _=setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&on,socklen_t(MemoryLayout<Int32>.size))
    }
    static func read(_ fd:Int32) -> Data? {
        let limit=LocalConversationWire.maxPayload+LocalConversationWire.header.utf8.count+65
        let deadline=ProcessInfo.processInfo.systemUptime+2
        var bytes=Data(),chunk=[UInt8](repeating:0,count:16384)
        while bytes.count<=limit {
            let time=deadline-ProcessInfo.processInfo.systemUptime
            guard time>0 else{return nil}
            var p=pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            let ready=poll(&p,1,Int32(max(1,time*1000)))
            if ready < 0,errno==EINTR {continue}
            guard ready>0 else{return nil}
            let size=chunk.withUnsafeMutableBytes { recv(fd,$0.baseAddress,$0.count,MSG_DONTWAIT) }
            if size==0 {return bytes}
            if size<0 {
                if errno==EINTR || errno==EAGAIN {continue};return nil
            }
            bytes.append(contentsOf:chunk.prefix(size))
        }
        return nil
    }
    static func write(_ fd:Int32,_ response:String) {
        let bytes=Array(response.utf8)
        bytes.withUnsafeBytes { _=send(fd,$0.baseAddress,$0.count,MSG_DONTWAIT) }
    }
}

final class LocalConversationBridge: @unchecked Sendable {
    typealias Handler = @Sendable (ConversationSnapshot,String) -> Void
    enum Setup:Error {
        case protectedDirectory, socketPath, alreadyRunning, socket, credential
        var text:String {
            switch self {
            case .protectedDirectory:return "应用的本机连接目录权限不安全，未启动。"
            case .socketPath:return "本机连接路径太长或不受支持。"
            case .alreadyRunning:return "另一份 AgentDesk 正在接收这个来源。"
            case .socket:return "无法建立本机连接端口。"
            case .credential:return "无法生成或保存专用的本机配对配置。"
            }
        }
    }
    let descriptor: URL
    private let endpoint:URL, source:ConversationSource, key:SymmetricKey, onEvent:Handler
    private let queue=DispatchQueue(label:"AgentDesk.ConversationBridge",qos:.utility)
    private let workers=DispatchQueue(label:"AgentDesk.ConversationBridge.Input",qos:.utility,attributes:.concurrent)
    private var listener:DispatchSourceRead?
    private var listeningFD:Int32 = -1
    private var leaseFD:Int32 = -1
    private var account=LocalConversationWire.Epoch()
    private var taskJournal:TaskReportJournal?
    private let taskProvider:TaskReportProvider?
    private(set) var initialTaskSnapshot:ConversationSnapshot?
    private var activeClients=0

    init(home:URL,source:ConversationSource,expectedAccount:String?=nil,taskProvider:TaskReportProvider?=nil,
         onEvent:@escaping Handler) throws {
        guard source.isCloud,taskProvider == nil || taskProvider?.source==source else{throw Setup.socket}
        self.source=source
        self.taskProvider=taskProvider
        self.onEvent=onEvent
        account=LocalConversationWire.Epoch(expected:expectedAccount)
        let folder=LocalConversationBridgeConfig.root(home)
        let parent=folder.deletingLastPathComponent()
        let name=taskProvider?.socketStem ?? source.rawValue.lowercased()
        endpoint=folder.appendingPathComponent(name+".sock")
        descriptor=folder.appendingPathComponent(name+".json")
        guard var addr=BridgeFD.address(endpoint.path) else{throw Setup.socketPath}
        let fm=FileManager.default
        for dir in [parent,folder] {
            if ConversationFiles.stamp(dir)==nil {
                do { try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]) }
                catch { throw Setup.protectedDirectory }
            }
            guard ConversationFiles.isOwned(dir,directory:true,privateOnly:dir==folder) else { throw Setup.protectedDirectory }
        }
        var random=[UInt8](repeating:0,count:32)
        guard random.withUnsafeMutableBytes({SecRandomCopyBytes(kSecRandomDefault,$0.count,$0.baseAddress!)})==errSecSuccess
        else {throw Setup.credential}
        key=SymmetricKey(data:random)
        let lock=folder.appendingPathComponent(name+".lock")
        let lockFD=Darwin.open(lock.path,O_CREAT|O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK,mode_t(0o600))
        guard lockFD>=0 else{throw Setup.alreadyRunning}
        var lockStatus=stat()
        guard fstat(lockFD,&lockStatus)==0,lockStatus.st_mode&S_IFMT==S_IFREG,
              lockStatus.st_uid==geteuid(),lockStatus.st_nlink==1,lockStatus.st_mode&0o077==0,
              flock(lockFD,LOCK_EX|LOCK_NB)==0 else {
            Darwin.close(lockFD);throw Setup.alreadyRunning
        }
        defer { if leaseFD<0 {Darwin.close(lockFD)} }
        if let taskProvider {
            guard let journal=try? TaskReportJournal(home:home,provider:taskProvider,scope:expectedAccount) else{throw Setup.credential}
            taskJournal=journal
            initialTaskSnapshot=journal.snapshot()
        }
        // A prior crash may leave our own socket. Never remove another file type.
        if ConversationFiles.stamp(endpoint) != nil {
            guard BridgeFD.safeSocket(endpoint),unlink(endpoint.path)==0 else{throw Setup.socket}
        }
        if ConversationFiles.stamp(descriptor) != nil,
           !ConversationFiles.isOwned(descriptor,privateOnly:true) {throw Setup.credential}
        let server=socket(AF_UNIX,SOCK_STREAM,0)
        guard server>=0 else{throw Setup.socket}
        var madeSocket=false
        defer {
            if listeningFD<0 {
                Darwin.close(server)
                if madeSocket { _=unlink(endpoint.path) }
            }
        }
        BridgeFD.closeOnExec(server)
        guard fcntl(server,F_SETFL,O_NONBLOCK) != -1 else{throw Setup.socket}
        let bound=BridgeFD.atAddress(&addr){bind(server,$0,$1)}
        guard bound==0 else{throw Setup.socket}
        madeSocket=true
        guard chmod(endpoint.path,mode_t(0o600))==0,listen(server,8)==0 else{throw Setup.socket}

        let pairing=LocalConversationBridgeConfig(version:1,source:taskProvider?.rawValue ?? source.rawValue,endpoint:endpoint.path,
                                                   keyBase64:Data(random).base64EncodedString(),
                                                   capability:taskProvider?.capability)
        let configData=try JSONEncoder().encode(pairing)
        let temp=folder.appendingPathComponent(".config-"+UUID().uuidString)
        guard fm.createFile(atPath:temp.path,contents:configData,attributes:[.posixPermissions:0o600])
        else {throw Setup.credential}
        defer {try? fm.removeItem(at:temp)}
        guard ConversationFiles.isOwned(temp,privateOnly:true),rename(temp.path,descriptor.path)==0
        else {throw Setup.credential}
        leaseFD=lockFD; listeningFD=server
        let notifier=DispatchSource.makeReadSource(fileDescriptor:server,queue:queue)
        notifier.setEventHandler { [weak self] in self?.acceptClients() }
        notifier.setCancelHandler { Darwin.close(server) }
        listener=notifier
        notifier.resume()
    }

    private func acceptClients() {
        guard listeningFD>=0 else{return}
        for _ in 0..<16 {
            let fd=accept(listeningFD,nil,nil)
            guard fd>=0 else{return}
            BridgeFD.closeOnExec(fd)
            var uid:uid_t=0,gid:gid_t=0
            guard getpeereid(fd,&uid,&gid)==0,uid==geteuid(),activeClients<4
            else {BridgeFD.write(fd,"rejected\n");Darwin.close(fd);continue}
            activeClients += 1
            workers.async { [weak self] in
                guard let self else{Darwin.close(fd);return}
                let frame=BridgeFD.read(fd)
                let task=self.taskProvider.flatMap{provider in
                    frame.flatMap{LocalConversationWire.authenticatedPayload($0,key:self.key)}
                        .flatMap{TaskReportEvent.decode($0,provider:provider,now:Date())}
                }
                let snapshot = self.taskProvider != nil ? nil : frame.flatMap {
                    LocalConversationWire.decode($0,source:self.source,key:self.key,now:Date())
                }
                self.queue.async {
                    defer{Darwin.close(fd);self.activeClients-=1}
                    // The descriptor and all credentials were revoked if the
                    // user disabled the source during this request.
                    guard self.listeningFD>=0 else{BridgeFD.write(fd,"rejected\n");return}
                    if let task, self.taskJournal?.accept(task)==true,let journal=self.taskJournal {
                        self.onEvent(journal.snapshot(),task.scope);BridgeFD.write(fd,"ok\n")
                    } else if let snapshot,self.account.accept(snapshot) {
                        self.onEvent(snapshot.payload,snapshot.accountScope);BridgeFD.write(fd,"ok\n")
                    } else {BridgeFD.write(fd,"rejected\n")}
                }
            }
        }
    }

    // Main owner calls stop prior to removing its reference. This is not an
    // HTTP listener, does not bind a TCP port, and no key is printed or logged.
    func stop() {
        queue.sync {
            guard let listener else{return}
            listeningFD = -1
            listener.cancel()
            self.listener=nil
            if ConversationFiles.isOwned(descriptor,privateOnly:true) { _=unlink(descriptor.path) }
            if BridgeFD.safeSocket(endpoint) { _=unlink(endpoint.path) }
            if leaseFD>=0 { Darwin.close(leaseFD); leaseFD = -1 }
        }
    }

    deinit {
        // The owner calls stop. This fallback cannot call queue.sync from a
        // dispatch source handler holding the last temporary self reference.
        if listeningFD>=0 {
            listener?.cancel()
            if ConversationFiles.isOwned(descriptor,privateOnly:true) { _=unlink(descriptor.path) }
            if BridgeFD.safeSocket(endpoint) { _=unlink(endpoint.path) }
            if leaseFD>=0 {Darwin.close(leaseFD)}
        }
    }
}

// Package-private transport used with isolated test homes. The optional test
// credential parameter is not exercised by production UI or route handlers.
enum LocalConversationBridgeProbe {
    static func send(_ frame:Data,to path:String) -> String? {
        guard var address=BridgeFD.address(path) else{return nil}
        let fd=socket(AF_UNIX,SOCK_STREAM,0)
        guard fd>=0 else{return nil}
        defer {Darwin.close(fd)}
        BridgeFD.closeOnExec(fd)
        var timeout=timeval(tv_sec:2,tv_usec:0)
        _=setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        _=setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        guard BridgeFD.atAddress(&address,{connect(fd,$0,$1)})==0 else{return nil}
        let sent=frame.withUnsafeBytes { bytes->Bool in
            var offset=0
            while offset<bytes.count {
                let n=Darwin.send(fd,bytes.baseAddress?.advanced(by:offset),bytes.count-offset,0)
                if n<=0 {return false};offset+=n
            }
            return true
        }
        guard sent else{return nil}
        _=shutdown(fd,SHUT_WR)
        return BridgeFD.read(fd).flatMap {String(data:$0,encoding:.ascii)}
    }
}
