import CoreFoundation
import Darwin
import Foundation

enum TaskReportProvider:String, Sendable {
    case dot="Dot"
    case work="ChatGPT Work"
    var source:ConversationSource {self == .dot ? .dot : .chatGPT}
    var socketStem:String {self == .dot ? "dot" : "chatgpt-work"}
    var capability:String {self == .dot ? "dot-task-events-v2" : "chatgpt-work-events-v2"}
    var preferenceStem:String {self == .dot ? "dotTaskReports.v2" : "chatGPTWorkReports.v2"}
    var fallbackTitle:String {rawValue+" 任务"}
    static func forSource(_ source:ConversationSource)->Self? {
        switch source {case .dot:return .dot;case .chatGPT:return .work;default:return nil}
    }
}

// An explicit task stage asserted by the paired local producer. These IDs are
// pseudonymous AgentDesk identifiers, not private Dot chat IDs or task content.
struct TaskReportEvent: Sendable {
    let id:String, task:String, scope:String, phase:RunPhase, title:String?
    let provider:TaskReportProvider
    let revision:Int64, occurred:Int64
    static let maxEventBytes=2048
    static let silenceSeconds:TimeInterval=30
    static func terminal(_ phase:RunPhase)->Bool { [.completed,.failed,.stopped].contains(phase) }
    static func ms(_ time:Date)->Int64 {Int64((time.timeIntervalSince1970*1000).rounded(.down))}
    static func date(_ ms:Int64)->Date {Date(timeIntervalSince1970:Double(ms)/1000)}
    private static func int(_ raw:Any?) -> Int64? {
        guard let x=raw as? NSNumber,CFGetTypeID(x) != CFBooleanGetTypeID() else{return nil}
        return Int64(x.stringValue)
    }
    static func decode(_ raw:Data,provider:TaskReportProvider,now:Date)->Self? {
        let required:Set<String>=["version","source","accountScope","eventId","taskId","revision","state","occurredAtMs","sentAtMs"]
        guard raw.count <= maxEventBytes,
              let value=(try? JSONSerialization.jsonObject(with:raw)) as? [String:Any],
              Set(value.keys)==required || Set(value.keys)==required.union(["title"]),
              int(value["version"])==2,value["source"] as? String==provider.rawValue,
              let scope=value["accountScope"] as? String,LocalConversationWire.hexTag(scope[...]) != nil,
              let eventID=value["eventId"] as? String,let id=UUID(uuidString:eventID),
              let taskID=value["taskId"] as? String,let task=UUID(uuidString:taskID),
              let revision=int(value["revision"]),revision>0,
              let phaseString=value["state"] as? String,let phase=RunPhase(rawValue:phaseString),phase != .unknown,
              let observed=int(value["occurredAtMs"]),let sent=int(value["sentAtMs"]),
              observed>=ms(now)-20_000,sent<=ms(now)+1_000,observed<=sent,
              value["title"] == nil || (value["title"] as? String).map({$0.utf8.count<=256}) == true
        else {return nil}
        return .init(id:id.uuidString.lowercased(),task:task.uuidString.lowercased(),scope:scope,
                     phase:phase,title:(value["title"] as? String).map{ConversationRow.cleanName($0,source:provider.source)},provider:provider,
                     revision:revision,occurred:observed)
    }
}

// Owned file, atomically replaced before acknowledging an event. Contains
// only the opted-in display alias, lifecycle metadata, and bounded audit IDs.
struct TaskReportJournal {
    private struct TaskRow: Codable {
        let id:String, phase:String, title:String?
        let revision:Int64, when:Int64
        var state:RunPhase? { RunPhase(rawValue:phase) }
    }
    private struct Audit: Codable { let event:String,task:String,state:String,seenAt:Int64 }
    private struct Content: Codable {
        var version=1
        var scope:String?
        var tasks:[TaskRow]=[]
        var audit:[Audit]=[]
    }
    enum Invalid:Error {case ledger}
    private let file:URL
    private let provider:TaskReportProvider
    private var content:Content
    private static let maxFile=2*1024*1024
    private static let maxAudit=4_000
    private static let maxTasks=500
    static let retainedSeconds:TimeInterval=72*3600
    private static func filePath(_ home:URL,_ provider:TaskReportProvider)->URL {
        LocalConversationBridgeConfig.root(home).appendingPathComponent(provider.socketStem+"-tasks-v2.ledger.json")
    }
    private static func floor(_ now:Date)->Int64 {TaskReportEvent.ms(now.addingTimeInterval(-retainedSeconds))}
    private static func prune(_ state:inout Content, _ now:Date) {
        let last=floor(now)
        state.tasks.removeAll{$0.when<last}
        state.audit.removeAll{$0.seenAt<last}
    }

    init(home:URL,provider:TaskReportProvider,scope:String?,now:Date=Date()) throws {
        let file=Self.filePath(home,provider)
        self.file=file
        self.provider=provider
        if ConversationFiles.stamp(file)==nil {self.content=Content(scope:scope);return}
        let fd=open(file.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)
        guard fd>=0 else{throw Invalid.ledger}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{try? handle.close()}
        var info=stat()
        guard fstat(fd,&info)==0,info.st_uid==geteuid(),info.st_nlink==1,
              info.st_mode&S_IFMT==S_IFREG,info.st_mode&0o077==0,
              info.st_size>0,info.st_size<=Self.maxFile,
              let raw=try handle.read(upToCount:Self.maxFile+1),raw.count==info.st_size,
              var decoded=try? JSONDecoder().decode(Content.self,from:raw),
              decoded.version==1,
              decoded.scope.map({LocalConversationWire.hexTag($0[...]) != nil}) == true,
              (scope == nil || scope==decoded.scope),
              decoded.tasks.count<=Self.maxTasks,decoded.audit.count<=Self.maxAudit,
              Set(decoded.tasks.map(\.id)).count==decoded.tasks.count,
              Set(decoded.audit.map(\.event)).count==decoded.audit.count,
              decoded.tasks.allSatisfy({UUID(uuidString:$0.id) != nil && $0.revision>0 && $0.state != nil && $0.state != .unknown && $0.when<=TaskReportEvent.ms(now)+1000 && ($0.title?.utf8.count ?? 0)<=256}),
              decoded.audit.allSatisfy({UUID(uuidString:$0.event) != nil && UUID(uuidString:$0.task) != nil && RunPhase(rawValue:$0.state) != nil && $0.seenAt<=TaskReportEvent.ms(now)+1000})
        else {throw Invalid.ledger}
        let sizes=(decoded.tasks.count,decoded.audit.count)
        Self.prune(&decoded,now)
        if decoded.tasks.count != sizes.0 || decoded.audit.count != sizes.1 {try Self.save(decoded,to:file)}
        self.content=decoded
    }

    private static func save(_ content:Content,to file:URL) throws {
        let folder=file.deletingLastPathComponent()
        guard ConversationFiles.isOwned(folder,directory:true,privateOnly:true),
              ConversationFiles.stamp(file)==nil || ConversationFiles.isOwned(file,privateOnly:true)
        else{throw Invalid.ledger}
        let bytes=try JSONEncoder().encode(content)
        guard bytes.count<=maxFile else{throw Invalid.ledger}
        let temporary=folder.appendingPathComponent(".task-event-"+UUID().uuidString)
        let fd=open(temporary.path,O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW|O_CLOEXEC,mode_t(0o600))
        guard fd>=0 else{throw Invalid.ledger}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{try? handle.close(); _=unlink(temporary.path)}
        try handle.write(contentsOf:bytes)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path,file.path)==0 else{throw Invalid.ledger}
    }

    @discardableResult
    static func remove(in home:URL,provider:TaskReportProvider) -> Bool {
        let file=filePath(home,provider)
        guard ConversationFiles.stamp(file) != nil else {return true}
        guard ConversationFiles.isOwned(file.deletingLastPathComponent(),directory:true,privateOnly:true),
              ConversationFiles.isOwned(file,privateOnly:true) else{return false}
        return unlink(file.path)==0
    }

    mutating func accept(_ event:TaskReportEvent,now:Date=Date())->Bool {
        var next=content
        Self.prune(&next,now)
        guard event.provider==provider,next.scope == nil || next.scope == event.scope,
              !next.audit.contains(where:{$0.event==event.id}),next.audit.count<Self.maxAudit
        else{return false}
        let existing=next.tasks.firstIndex(where:{$0.id==event.task})
        if let existing {
            let prior=next.tasks[existing]
            guard let status=prior.state,!TaskReportEvent.terminal(status),
                  event.revision>prior.revision,event.occurred>=prior.when else{return false}
        } else if next.tasks.count>=Self.maxTasks {return false}
        let priorAlias=existing.map{next.tasks[$0].title} ?? nil
        let current=TaskRow(id:event.task,phase:event.phase.rawValue,title:event.title ?? priorAlias,
                            revision:event.revision,when:event.occurred)
        if let existing {next.tasks[existing]=current} else{next.tasks.append(current)}
        next.scope=event.scope
        next.audit.append(Audit(event:event.id,task:event.task,state:event.phase.rawValue,seenAt:TaskReportEvent.ms(now)))
        do {try Self.save(next,to:file);content=next;return true}
        catch{return false}
    }

    func snapshot(now:Date=Date())->ConversationSnapshot {
        let rows=content.tasks.compactMap { row -> ConversationRow? in
            guard row.when>=Self.floor(now),let phase=row.state else{return nil}
            let date=TaskReportEvent.date(row.when)
            return ConversationRow(id:row.id,title:row.title.map{ConversationRow.cleanName($0,source:provider.source)} ?? provider.fallbackTitle,updated:date,
                                   source:provider.source,recordedPhase:phase,phaseDate:date,phaseIsHistorical:TaskReportEvent.terminal(phase),
                                   accountScope:content.scope,explicitTaskReport:true)
        }.sorted(by:ConversationFiles.newest)
        let recent=content.audit.last.map{TaskReportEvent.date($0.seenAt)}
        return .init(mode:.taskJournal,rows:rows,syncDate:recent)
    }
}
