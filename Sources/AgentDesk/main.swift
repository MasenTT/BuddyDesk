import AppKit
import Carbon
import Darwin
import Foundation
import SwiftUI
import SQLite3
import CoreServices
import CoreFoundation
import ImageIO

enum ReadMark: String, CaseIterable, Identifiable, Codable, Sendable {
    case unread, seen, unverified
    var id:String {rawValue}
    var title:String {
        switch self {
        case .unread:return "未读"
        case .seen:return "已读"
        case .unverified:return "未确认"
        }
    }
}
struct NativeReadObservation: Sendable {
    let mark:ReadMark
    let nativeRevision:Int64?
    let logRevision:Int64?
    let observedAt:Date
}

struct SavedReadEvidence:Codable,Equatable,Sendable {
    let mark:ReadMark
    let nativeRevision:Int64
    let logRevision:Int64?
    init?(_ observation:NativeReadObservation) {
        guard (observation.mark == .seen || observation.mark == .unread),
              let revision=observation.nativeRevision,revision>0 else{return nil}
        mark=observation.mark
        nativeRevision=revision
        logRevision=observation.logRevision
    }
    var observation:NativeReadObservation {
        // Disk evidence only corroborates a newly verified source read, never a transient UI hold.
        NativeReadObservation(mark:mark,nativeRevision:nativeRevision,logRevision:logRevision,observedAt:.distantPast)
    }
}
struct SavedReadProfile:Codable,Equatable,Sendable {
    static let storageKey="buddyDeskConfirmedRead.v1"
    let device:Int32
    let inode:UInt64
    let entries:[String:SavedReadEvidence]
    func matches(_ stamp:Schedules.Stamp?)->Bool {
        guard let stamp else{return false}
        return device==stamp.dev && inode==stamp.ino
    }
    init(stamp:Schedules.Stamp, observations:[String:NativeReadObservation]) {
        device=stamp.dev
        inode=stamp.ino
        entries=observations.compactMapValues(SavedReadEvidence.init)
    }
}


// Credits are explicit WorkBuddy charge amounts, never inferred from token usage.
enum NativeSessionCredits {
    private static let maxJSONBytes=1_048_576
    private static let locale=Locale(identifier:"en_US_POSIX")

    static func record(_ data:Data)->Decimal? {
        guard data.count<=maxJSONBytes,
              let map=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              !map.isEmpty, data.reduce(0,{$0+($1==58 ? 1 : 0)})==map.count else {return nil}
        // For the strict hex-key / numeric-value shape, each raw colon is one member.
        // JSONSerialization collapses duplicate exact keys; the check above rejects those.
        var sum=Decimal.zero
        for (key,value) in map.sorted(by:{$0.key<$1.key}) {
            guard key.utf8.count==32,
                  key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let number=value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0,
                  let amount=Decimal(string:number.stringValue,locale:locale),
                  !amount.isNaN, amount >= 0 else {return nil}
            var left=sum, right=amount, next=Decimal.zero
            guard NSDecimalAdd(&next,&left,&right,.plain) == .noError else {return nil}
            sum=next
        }
        return sum
    }

    static func load(_ url:URL,ids:Set<String>)->[String:Decimal] {
        guard !ids.isEmpty else {return [:]}
        let p=url.path, walPath=p+"-wal", journalPath=p+"-journal"
        let maxSnapshotBytes:Int64=128*1024*1024
        guard let stamp=Schedules.stamp(p), stamp.bytes>0, stamp.bytes<=maxSnapshotBytes,
              Schedules.absent(journalPath) else {return [:]}
        let wal=Schedules.stamp(walPath)
        guard wal.map({$0.bytes>=0 && $0.bytes<=maxSnapshotBytes-stamp.bytes}) ?? Schedules.absent(walPath) else {return [:]}

        // Never open a WorkBuddy database with this reader, even with read-only flags:
        // SQLite may create shared-memory files. Clone verified regular files into a
        // private directory on APFS; use a bounded local copy if cloning is unavailable.
        let fm=FileManager.default
        let temporary=fm.temporaryDirectory.appendingPathComponent("BuddyDesk-CreditSnapshot-"+UUID().uuidString,isDirectory:true)
        guard (try? fm.createDirectory(at:temporary,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])) != nil else {return [:]}
        defer {try? fm.removeItem(at:temporary)}
        let copy=temporary.appendingPathComponent("workbuddy.db")
        func verifiedCopy(_ src:URL,_ dst:URL,expected:Schedules.Stamp)->Bool {
            if clonefile(src.path,dst.path,0) != 0 {
                // Copy at most the source fingerprint's expected byte count using bounded chunks.
                guard fm.createFile(atPath:dst.path,contents:nil,attributes:[.posixPermissions:0o600]),
                      let reader=try? FileHandle(forReadingFrom:src) else {return false}
                defer {try? reader.close()}
                guard let writer=try? FileHandle(forWritingTo:dst) else {return false}
                defer {try? writer.close()}
                var remaining=expected.bytes
                do {
                    while remaining>0 {
                        guard let data=try reader.read(upToCount:Int(min(remaining,1_048_576))),!data.isEmpty else {return false}
                        try writer.write(contentsOf:data)
                        remaining-=Int64(data.count)
                    }
                } catch {return false}
            }
            return Schedules.stamp(dst.path)?.bytes==expected.bytes
        }
        guard verifiedCopy(url,copy,expected:stamp) else {return [:]}
        if let wal,wal.bytes>0 {
            guard verifiedCopy(URL(fileURLWithPath:walPath),URL(fileURLWithPath:copy.path+"-wal"),expected:wal) else {return [:]}
        }
        guard Schedules.stamp(p)==stamp, Schedules.stamp(walPath)==wal,
              (wal != nil || Schedules.absent(walPath)), Schedules.absent(journalPath) else {return [:]}
        let suffix=(wal?.bytes ?? 0)>0 ? "?mode=ro" : "?mode=ro&immutable=1"
        return read(copy.absoluteString+suffix,ids:ids) ?? [:]
    }

    private static func read(_ uri:String,ids:Set<String>)->[String:Decimal]? {
        var db:OpaquePointer?
        defer {if let db {sqlite3_close(db)}}
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_URI,nil)==SQLITE_OK,
              sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)==SQLITE_OK else {return nil}
        var q:OpaquePointer?
        // Avoid retrieving token counts and do not parse rows belonging to other sessions.
        let sql="SELECT session_id, credit_json FROM session_usage"
        guard sqlite3_prepare_v2(db,sql,-1,&q,nil)==SQLITE_OK,let q else {return nil}
        defer {sqlite3_finalize(q)}
        var out:[String:Decimal]=[:]
        var encountered=Set<String>()
        while true {
            switch sqlite3_step(q) {
            case SQLITE_DONE: return out
            case SQLITE_ROW:
                guard let rawID=sqlite3_column_text(q,0) else {continue}
                let id=String(cString:rawID)
                guard ids.contains(id) else {continue}
                guard encountered.insert(id).inserted else {out.removeValue(forKey:id);continue}
                guard sqlite3_column_type(q,1)==SQLITE_TEXT,let bytes=sqlite3_column_text(q,1) else {continue}
                let size=Int(sqlite3_column_bytes(q,1))
                guard size>0,size<=maxJSONBytes else {continue}
                if let amount=record(Data(bytes:bytes,count:size)) {out[id]=amount}
            default: return nil
            }
        }
    }
}

enum NativeReadRows {
    struct Row: Sendable {
        let unread:Bool
        let nativeRevision:Int64?
    }
    static func load(_ url:URL, ids:Set<String>)->[String:Row]? {
        guard !ids.isEmpty else{return [:]}
        let p=url.path, walPath=p+"-wal", journalPath=p+"-journal"
        guard let info=Schedules.stamp(p) else{return nil}
        let wal=Schedules.stamp(walPath)
        if wal != nil && Schedules.stamp(p+"-shm") != nil,
           let rows=read(url.absoluteString+"?mode=ro",ids:ids),
           let after=Schedules.stamp(p),after.dev==info.dev,after.ino==info.ino {return rows}
        guard (wal?.bytes == 0 || (wal == nil && Schedules.absent(walPath))), Schedules.absent(journalPath),
              let rows=read(url.absoluteString+"?mode=ro&immutable=1",ids:ids),Schedules.stamp(p)==info,
              Schedules.stamp(walPath)==wal, (wal != nil || Schedules.absent(walPath)),Schedules.absent(journalPath) else{return nil}
        return rows
    }
    private static func read(_ uri:String,ids:Set<String>)->[String:Row]? {
        var db:OpaquePointer?
        defer {if let db {sqlite3_close(db)}}
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_URI,nil)==SQLITE_OK,
              sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)==SQLITE_OK else{return nil}
        var q:OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT id, unread, last_activity_at FROM sessions WHERE deleted_at IS NULL AND typeof(unread)='integer' AND unread IN (0,1)",-1,&q,nil)==SQLITE_OK,let q else{return nil}
        defer {sqlite3_finalize(q)}
        var rows:[String:Row]=[:]
        while true {
            let outcome=sqlite3_step(q)
            if outcome==SQLITE_DONE {return rows}
            guard outcome==SQLITE_ROW else{return nil}
            if let raw=sqlite3_column_text(q,0) {
                let id=String(cString:raw)
                if !ids.contains(id) {continue}
                let rev=sqlite3_column_type(q,2)==SQLITE_INTEGER ? sqlite3_column_int64(q,2) : nil
                rows[id]=Row(unread:sqlite3_column_int(q,1)==1,nativeRevision:rev)
            }
        }
    }
    static func observe(_ row:Row?, available:Bool, previous:NativeReadObservation?, logRevision:Int64?, now:Date=Date())->NativeReadObservation? {
        guard available else {
            guard let previous,previous.logRevision==logRevision,
                  (0...5).contains(now.timeIntervalSince(previous.observedAt)) else{return nil}
            return previous
        }
        guard let row else{return nil}
        if row.unread {return NativeReadObservation(mark:.unread,nativeRevision:row.nativeRevision,logRevision:logRevision,observedAt:now)}
        // WorkBuddy's default zero also exists on old sessions. Only label read
        // when the same revision was previously marked unread or already verified.
        guard let previous,previous.nativeRevision==row.nativeRevision,previous.logRevision==logRevision else{return nil}
        return NativeReadObservation(mark:.seen,nativeRevision:row.nativeRevision,logRevision:logRevision,observedAt:now)
    }
}
struct ReadPill:View {
    let mark:ReadMark
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        Label(mark.title,systemImage:mark == .unread ? "circle.fill" : "checkmark")
            .font(.system(size:10,weight:.semibold))
            .foregroundStyle(mark == .unread ? Theme.hex(scheme == .dark ? 0x82E8BC : 0x087254) : .secondary)
            .lineLimit(1)
            .help(mark == .unread ? "WorkBuddy 标为未读" : "WorkBuddy 已清除该版内容的未读标记")
    }
}



struct NativeDeletions: Sendable {
    let stamp:Schedules.Stamp
    let ids:Set<String>
    func matches(_ other:Schedules.Stamp?) -> Bool {
        stamp.dev==other?.dev && stamp.ino==other?.ino
    }
    static func load(_ url:URL)->Self? {
        let path=url.path, walPath=path+"-wal", journalPath=path+"-journal"
        guard let initial=Schedules.stamp(path) else{return nil}
        let wal=Schedules.stamp(walPath)
        if wal != nil, Schedules.stamp(path+"-shm") != nil,
           let ids=read(url.absoluteString+"?mode=ro"),
           let after=Schedules.stamp(path), after.dev==initial.dev, after.ino==initial.ino {
            return Self(stamp:initial,ids:ids)
        }
        guard (wal?.bytes==0 || (wal==nil && Schedules.absent(walPath))), Schedules.absent(journalPath),
              let ids=read(url.absoluteString+"?mode=ro&immutable=1"), Schedules.stamp(path)==initial,
              Schedules.stamp(walPath)==wal, (wal != nil || Schedules.absent(walPath)), Schedules.absent(journalPath) else{return nil}
        return Self(stamp:initial,ids:ids)
    }
    private static func read(_ uri:String)->Set<String>? {
        var db:OpaquePointer?
        var q:OpaquePointer?
        defer {if let q {sqlite3_finalize(q)};if let db {sqlite3_close(db)}}
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_URI,nil)==SQLITE_OK,
              sqlite3_prepare_v2(db,"SELECT id FROM sessions WHERE deleted_at IS NOT NULL",-1,&q,nil)==SQLITE_OK else{return nil}
        var ids=Set<String>()
        while true {
            let result=sqlite3_step(q)
            if result==SQLITE_DONE {return ids}
            guard result==SQLITE_ROW else{return nil}
            if let id=sqlite3_column_text(q,0) {ids.insert(String(cString:id))}
        }
    }
}

struct NativeTitles: Sendable {
    let device:Int32
    let inode:UInt64
    let titles:[String:String]
    func matches(_ stamp:Schedules.Stamp)->Bool { device==stamp.dev && inode==stamp.ino }
    static let query="""
    SELECT id, custom_title FROM sessions
    WHERE deleted_at IS NULL AND typeof(custom_title)='text' AND length(trim(custom_title))>0
    """
    static func load(_ url:URL, ids:Set<String>, cached:Self?)->Self? {
        guard let initial=Schedules.stamp(url.path) else{return nil}
        guard !ids.isEmpty else{return nil}
        let walPath=url.path+"-wal", shmPath=url.path+"-shm", journalPath=url.path+"-journal"
        let wal=Schedules.stamp(walPath)
        let quiet=(wal?.bytes==0 || (wal==nil && Schedules.absent(walPath))) && Schedules.absent(journalPath)
        let hasExistingWALFiles=wal != nil && Schedules.stamp(shmPath) != nil
        // Use SQLite's consistent read transaction for live WAL data. Do not open
        // a live WAL without its existing coordinator, which might create sidecars.
        if hasExistingWALFiles, let live=read(url.absoluteString+"?mode=ro",ids:ids),
           let after=Schedules.stamp(url.path), initial.dev==after.dev, initial.ino==after.ino {
            return Self(device:initial.dev,inode:initial.ino,titles:live)
        }
        // Closed/quiet profiles don't need sidecars. Verify the main file and WAL
        // stayed unchanged while reading an immutable view.
        if quiet, let offline=read(url.absoluteString+"?mode=ro&immutable=1",ids:ids),
           Schedules.stamp(url.path)==initial, Schedules.stamp(walPath)==wal,
           (wal != nil || Schedules.absent(walPath)), Schedules.absent(journalPath) {
            return Self(device:initial.dev,inode:initial.ino,titles:offline)
        }
        // Keep the last confirmed titles during transient reader contention.
        if let cached, cached.matches(initial) {return cached}
        return nil
    }
    private static func read(_ uri:String, ids:Set<String>)->[String:String]? {
        var db:OpaquePointer?
        defer {if let db {sqlite3_close(db)}}
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_URI,nil)==SQLITE_OK,
              sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)==SQLITE_OK else{return nil}
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,query,-1,&statement,nil)==SQLITE_OK, let statement else{return nil}
        defer {sqlite3_finalize(statement)}
        var out:[String:String]=[:]
        while true {
            let result=sqlite3_step(statement)
            if result==SQLITE_DONE {return out}
            guard result==SQLITE_ROW else{return nil}
            guard let rawID=sqlite3_column_text(statement,0) else{continue}
            let id=String(cString:rawID)
            guard ids.contains(id), let rawTitle=sqlite3_column_text(statement,1) else{continue}
            let clean=String(cString:rawTitle).split(whereSeparator:\.isWhitespace).joined(separator:" ")
            if !clean.isEmpty {out[id]=String(clean.prefix(160))}
        }
    }
}





enum GroupArtCatalog {
    struct Entry:Decodable,Identifiable {
        let id:String
        let category:String
        let displayName:String
        var aliases:[String]?=nil
        func matches(_ query:String)->Bool {
            query.isEmpty || ([displayName,id]+(aliases ?? [])).contains{$0.localizedCaseInsensitiveContains(query)}
        }
    }
    static let order=["人物","动物","水果","食物"]
    static let entries:[Entry] = {
        let original=Entry(id:GroupArtAllocator.fallback,category:"人物",displayName:"办公小人")
        guard let root=Bundle.main.resourceURL?.appendingPathComponent("PixelCharacters/catalog.json"),
              let bytes=try? Data(contentsOf:root),let list=try? JSONDecoder().decode([Entry].self,from:bytes) else{return [original]}
        var seen=Set([original.id])
        return [original]+list.filter { validID($0.id) && order.contains($0.category) && seen.insert($0.id).inserted }
    }()
    static let pools=Dictionary(grouping:entries.filter{$0.id != GroupArtAllocator.fallback && order.contains($0.category)},by:\.category)
        .mapValues { $0.map(\.id).sorted() }
    static let selectableIDs=Set(entries.map(\.id))
    static func validID(_ value:String)->Bool {
        !value.isEmpty && value.utf8.count<=64 && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0==45
        }
    }
}

// Read group identity and display name together. Explicit groups precede active spaces.
enum NativeGroups {
    struct Membership:Sendable {
        var groups:[String:String]=[:]
        var knownIDs:Set<String>=[]
        var labels:[String:String]=[:]
    }
    static func load(_ url:URL)->Membership? {
        let path=url.path,walPath=path+"-wal",journal=path+"-journal"
        guard let main=Schedules.stamp(path) else{return nil}
        let wal=Schedules.stamp(walPath)
        if wal != nil,Schedules.stamp(path+"-shm") != nil,
           let members=read(url.absoluteString+"?mode=ro"),
           let after=Schedules.stamp(path),after.dev==main.dev,after.ino==main.ino {
            return members
        }
        guard (wal?.bytes==0 || (wal==nil && Schedules.absent(walPath))),Schedules.absent(journal),
              let members=read(url.absoluteString+"?mode=ro&immutable=1"),
              Schedules.stamp(path)==main,Schedules.stamp(walPath)==wal,
              (wal != nil || Schedules.absent(walPath)),Schedules.absent(journal) else{return nil}
        return members
    }
    private static func read(_ uri:String)->Membership? {
        var db:OpaquePointer?
        defer { if let db{sqlite3_close(db)} }
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_URI,nil)==SQLITE_OK,
              sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)==SQLITE_OK else{return nil}
        let joined="""
        FROM sessions s
        LEFT JOIN spaces p ON p.id=s.space_id AND p.status='active' AND p.deleted_at<=0
        WHERE s.deleted_at IS NULL
        """
        // Older WorkBuddy schemas can have the same identities without their names,
        // or support only one kind of membership. Missing labels must not change IDs.
        let schemaChoices = [
            ("s.group_id, p.id", [("s.group_title", "p.name"), ("NULL", "p.name"), ("s.group_title", "NULL"), ("NULL", "NULL")], joined),
            ("NULL, p.id", [("NULL", "p.name"), ("NULL", "NULL")], joined),
            ("s.group_id, NULL", [("s.group_title", "NULL"), ("NULL", "NULL")], "FROM sessions s WHERE s.deleted_at IS NULL")
        ]
        var stmt:OpaquePointer?
        schema: for (identity,names,source) in schemaChoices {
            for (groupName,spaceName) in names {
                let sql="SELECT s.id, \(identity), \(groupName), \(spaceName) \(source)"
                if sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK,stmt != nil {break schema}
                if let stmt{sqlite3_finalize(stmt)}
                stmt=nil
            }
        }
        guard let stmt else{return nil}
        defer {sqlite3_finalize(stmt)}
        func value(_ column:Int32)->String? {
            guard let raw=sqlite3_column_text(stmt,column) else{return nil}
            let s=String(cString:raw).trimmingCharacters(in:.whitespacesAndNewlines)
            return s.isEmpty || s.utf8.count>220 ? nil : s
        }
        func label(_ column:Int32)->String? {
            guard let raw=sqlite3_column_text(stmt,column) else{return nil}
            let name=String(cString:raw).split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ")
            return name.isEmpty ? nil : name
        }
        var out=Membership()
        while true {
            let step=sqlite3_step(stmt)
            if step==SQLITE_DONE {return out}
            guard step==SQLITE_ROW else{return nil}
            guard let id=value(0) else{continue}
            out.knownIDs.insert(id)
            if let group=value(1) {
                out.groups[id]="group:"+group
                out.labels[id]=label(3)
            } else if let space=value(2) {
                out.groups[id]="space:"+space
                out.labels[id]=label(4)
            }
        }
    }
}


struct GroupArtAllocator:Codable,Equatable {
    struct Assignment:Codable,Equatable {
        let group:String
        let art:String
    }
    // Per-profile session ownership is kept separate; the native group identity is shared.
    var byProfile:[String:[String:Assignment]]=[:]
    var artworkByGroup:[String:String]=[:]
    var personalArt:[String:[String:String]]?=nil
    static let storageKey="buddyDeskGroupArt.v2"
    static let fallback="office-person"

    mutating func reconcile(_ feeds:[String:NativeGroups.Membership],pools:[String:[String]]) {
        let all=Array(Set(GroupArtCatalog.order.flatMap{pools[$0] ?? []})).sorted()
        guard !all.isEmpty,!feeds.isEmpty else{return}
        let valid=Set(all).union([Self.fallback])
        let incoming=Set(feeds.values.flatMap {feed in
            feed.groups.compactMap {id,group in feed.knownIDs.contains(id) ? group : nil}
        })
        var use:[String:Int]=[:]
        // A count is the number of actual groups bound to the artwork, not the number of chats.
        for art in artworkByGroup.values where valid.contains(art) {use[art,default:0]+=1}
        for group in incoming.sorted() where !valid.contains(artworkByGroup[group] ?? "") {
            if let chosen=all.min(by:{(use[$0,default:0],$0)<(use[$1,default:0],$1)}) {
                artworkByGroup[group]=chosen
                use[chosen,default:0]+=1
            }
        }
        for (profile,feed) in feeds {
            var assigned:[String:Assignment]=[:]
            for (id,group) in feed.groups where feed.knownIDs.contains(id) {
                if let art=artworkByGroup[group] {assigned[id]=Assignment(group:group,art:art)}
            }
            if assigned.isEmpty {byProfile.removeValue(forKey:profile)}
            else {byProfile[profile]=assigned}
            if let overrides=personalArt?[profile] {
                let verified=overrides.filter{feed.knownIDs.contains($0.key) && feed.groups[$0.key]==nil}
                personalArt?[profile]=verified.isEmpty ? nil : verified
            }
        }
    }
    mutating func pick(_ id:String,group:String?,profile:String,session:String,allowed:Set<String>)->Bool {
        guard allowed.contains(id) else{return false}
        if let group {
            artworkByGroup[group]=id
            for p in Array(byProfile.keys) {
                guard var assignments=byProfile[p] else{continue}
                for (sid,value) in assignments where value.group==group {assignments[sid]=Assignment(group:group,art:id)}
                byProfile[p]=assignments
            }
        } else {
            var values=personalArt ?? [:]
            values[profile,default:[:]][session]=id
            personalArt=values
        }
        return true
    }
    func art(profile:String,session:String)->String {
        byProfile[profile]?[session]?.art ?? personalArt?[profile]?[session] ?? Self.fallback
    }
}

struct ArtChoice:Identifiable,Equatable {
    var id:String {"\(profile.id):\(session)"}
    let profile:Profile
    let session:String
    let group:String?
    let current:String
}

struct InstancePhaseTotals:Equatable {
    static let order:[RunPhase]=[.running,.completed,.waiting]
    private var counts:[RunPhase:Int]=[:]
    init(_ phases:[RunPhase]) {
        for phase in phases where Self.order.contains(phase) {counts[phase,default:0]+=1}
    }
    subscript(phase:RunPhase)->Int {counts[phase,default:0]}
    var hint:String { Self.order.map{"\($0.title) \(self[$0])"}.joined(separator:"，") }
}



struct TurnIdentity:Sendable,Equatable {
    let prompt:Date
    let requests:Set<String>
    let messageID:String?
}
struct WorkingObservation:Sendable {
    let turn:TurnIdentity
    let confirmedAt:Date
    var phase:RunPhase = .running
}
enum WorkingRows {
    struct Row:Sendable {
        let updated:Date
        let phase:RunPhase
        var lastActivity:Date? = nil
    }
    struct Read:Sendable {
        let device:Int32, inode:UInt64
        let rows:[String:Row]
        func matches(_ stamp:Schedules.Stamp)->Bool {device==stamp.dev && inode==stamp.ino}
    }
    static func load(_ url:URL, ids:Set<String>)->Read? {
        let path=url.path, walPath=path+"-wal", journalPath=path+"-journal"
        guard let main=Schedules.stamp(path) else{return nil}
        let wal=Schedules.stamp(walPath)
        if wal != nil, Schedules.stamp(path+"-shm") != nil,
           let rows=read(url.absoluteString+"?mode=ro",ids:ids),
           let after=Schedules.stamp(path),after.dev==main.dev,after.ino==main.ino {
            return Read(device:main.dev,inode:main.ino,rows:rows)
        }
        guard (wal?.bytes==0 || (wal==nil && Schedules.absent(walPath))), Schedules.absent(journalPath),
              let rows=read(url.absoluteString+"?mode=ro&immutable=1",ids:ids),
              Schedules.stamp(path)==main,Schedules.stamp(walPath)==wal,
              (wal != nil || Schedules.absent(walPath)),Schedules.absent(journalPath) else {return nil}
        return Read(device:main.dev,inode:main.ino,rows:rows)
    }
    private static func read(_ uri:String,ids:Set<String>)->[String:Row]? {
        var db:OpaquePointer?
        defer {if let db {sqlite3_close(db)}}
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,nil)==SQLITE_OK,
              sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)==SQLITE_OK else{return nil}
        var q:OpaquePointer?
        let withHistory=sqlite3_prepare_v2(db,"SELECT id, updated_at, status, last_activity_at FROM sessions WHERE status IN ('working','pending','completed') AND deleted_at IS NULL",-1,&q,nil)==SQLITE_OK
        if !withHistory {
            sqlite3_finalize(q)
            q=nil
            guard sqlite3_prepare_v2(db,"SELECT id, updated_at, status FROM sessions WHERE status IN ('working','pending') AND deleted_at IS NULL",-1,&q,nil)==SQLITE_OK else{return nil}
        }
        guard let q else{return nil}
        defer {sqlite3_finalize(q)}
        var output:[String:Row]=[:]
        while true {
            let step=sqlite3_step(q)
            if step==SQLITE_DONE {return output}
            guard step==SQLITE_ROW else{return nil}
            if let raw=sqlite3_column_text(q,0), let date=History.date(NSNumber(value:sqlite3_column_int64(q,1))) {
                let id=String(cString:raw)
                if ids.contains(id), let status=sqlite3_column_text(q,2) {
                    switch String(cString:status) {
                    case "pending": output[id]=Row(updated:date,phase:.waiting)
                    case "working": output[id]=Row(updated:date,phase:.running)
                    case "completed":
                        if withHistory,sqlite3_column_type(q,3)==SQLITE_INTEGER,
                           let activity=History.date(NSNumber(value:sqlite3_column_int64(q,3))) {
                            output[id]=Row(updated:date,phase:.completed,lastActivity:activity)
                        }
                    default: break
                    }
                }
            }
        }
    }
    static func historical(_ resolved:RunPhase, turn:TurnIdentity?, activity:Date?, row:Row?, now:Date)->RunPhase? {
        // Only an explicit terminal value from WorkBuddy, with activity correlated
        // to the latest prompt, may fill a gap left by exact logs and live states.
        // updated_at alone can change when a session is renamed or moved.
        guard resolved == .unknown, let turn, let activity, let row, row.phase == .completed,
              let last=row.lastActivity, activity>turn.prompt, last>=activity,
              row.updated>=last, row.updated<=now.addingTimeInterval(2) else {return nil}
        return row.phase
    }
    static func resolve(_ exact:RunPhase,turn:TurnIdentity?,activity:Date?,row:Date?,pending:Date?=nil,available:Bool,
                        previous:WorkingObservation?,now:Date)->(RunPhase,WorkingObservation?) {
        guard exact == .unknown,let turn,turn.prompt<=now.addingTimeInterval(2) else{return (exact,nil)}
        if available {
            // Confirmation is only valid for the actual latest request in this instance.
            if let pending, pending>=turn.prompt, pending<=now.addingTimeInterval(2) {
                return (.waiting,WorkingObservation(turn:turn,confirmedAt:now,phase:.waiting))
            }
            if let row, row<=now.addingTimeInterval(2) {
                let delta=row.timeIntervalSince(turn.prompt)
                let currentWork=activity.map{$0>=turn.prompt && $0<=now.addingTimeInterval(2)} ?? false
                // WorkBuddy may mark the session working before persisting the user turn.
                // Allow the earlier timestamp only with evidence from this exact request.
                if delta >= -2 || (delta >= -30 && currentWork) ||
                    (previous?.turn==turn && previous?.phase == .running && previous.map{abs(now.timeIntervalSince($0.confirmedAt))<=4} == true && delta >= -30) {
                    return (.running,WorkingObservation(turn:turn,confirmedAt:now))
                }
            }
            return (.unknown,nil)
        }
        if let previous,previous.turn==turn,(0...4).contains(now.timeIntervalSince(previous.confirmedAt)) {
            return (previous.phase,previous)
        }
        return (.unknown,nil)
    }
}


final class LogWatch {
    private var stream:FSEventStreamRef?
    private let callback:(Set<String>)->Void
    private let sourcePaths:[String:String]
    init?(root:URL,locations:[Profile:URL]=[:],callback:@escaping(Set<String>)->Void) {
        self.callback=callback
        sourcePaths=Dictionary(uniqueKeysWithValues:(locations.isEmpty ? Profile.supported : Array(locations.keys)).map { p in
            (p.id,(locations[p] ?? root.appendingPathComponent(p.directory)).resolvingSymlinksInPath().standardizedFileURL.path)
        })
        let paths=Array(Set(sourcePaths.values))
        var context=FSEventStreamContext(version:0,info:Unmanaged.passUnretained(self).toOpaque(),
                                        retain:nil,release:nil,copyDescription:nil)
        let flags=FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes |
                  kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let watcher=FSEventStreamCreate(nil,{ _,ctx,n,raw,flags,_ in
            guard let ctx else{return}
            let instance=Unmanaged<LogWatch>.fromOpaque(ctx).takeUnretainedValue()
            let paths=unsafeBitCast(raw,to:NSArray.self) as? [String] ?? []
            var changed=Set<String>()
            for i in 0..<min(n,paths.count) {
                let url=URL(fileURLWithPath:paths[i])
                let name=url.lastPathComponent
                let path=url.standardizedFileURL.path
                let rescan=flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0
                if rescan {changed.formUnion(instance.sourcePaths.keys);continue}
                for (id,root) in instance.sourcePaths where path==root || path.hasPrefix(root+"/") {
                    let projects=root+"/projects"
                    if path==root || path==projects ||
                        (path.hasPrefix(projects+"/") && url.pathExtension.lowercased()=="jsonl") ||
                        (url.deletingLastPathComponent().standardizedFileURL.path==root &&
                            ["workbuddy.db","workbuddy.db-wal","workbuddy.db-journal"].contains(name)) {
                        changed.insert(id)
                    }
                }
            }
            if !changed.isEmpty {instance.callback(changed)}
        },&context,paths as CFArray,FSEventStreamEventId(kFSEventStreamEventIdSinceNow),0.08,flags) else {return nil}
        stream=watcher
        FSEventStreamSetDispatchQueue(watcher,.main)
        if !FSEventStreamStart(watcher) {
            FSEventStreamInvalidate(watcher)
            FSEventStreamRelease(watcher)
            stream=nil
            return nil
        }
    }
    deinit {
        if let stream {
            FSEventStreamStop(stream);FSEventStreamInvalidate(stream);FSEventStreamRelease(stream)
        }
    }
}



struct ScheduleInfo: Sendable, Equatable {
    let id: String
    let name: String
    let recurring: Bool
    let started: Date?
}

enum Schedules {
    // Use a live read-only transaction only when both WAL sidecars already
    // exist. Otherwise verify an unchanged, quiet immutable snapshot.
    struct Stamp: Equatable, Sendable {
        let dev: Int32, ino: UInt64, bytes: Int64, sec: Int, ns: Int, changed: Int, changedNS: Int
    }
    static func stamp(_ path: String) -> Stamp? {
        var s = stat()
        guard lstat(path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Stamp(dev:s.st_dev, ino:s.st_ino, bytes:s.st_size, sec:s.st_mtimespec.tv_sec,
                     ns:s.st_mtimespec.tv_nsec, changed:s.st_ctimespec.tv_sec, changedNS:s.st_ctimespec.tv_nsec)
    }
    static func absent(_ path: String) -> Bool {
        var s = stat()
        return lstat(path, &s) != 0 && errno == ENOENT
    }
    static func load(_ url: URL, sessionIDs: Set<String>) -> [String:ScheduleInfo]? {
        let path=url.path, walPath=path+"-wal", journalPath=path+"-journal"
        let wal=stamp(walPath)
        guard let dbStamp=stamp(path) else{return nil}
        if wal != nil, stamp(path+"-shm") != nil,
           let live=read(url.absoluteString+"?mode=ro",sessionIDs:sessionIDs),
           let after=stamp(path), after.dev==dbStamp.dev, after.ino==dbStamp.ino {return live}
        guard (wal?.bytes==0 || (wal==nil && absent(walPath))), absent(journalPath),
              let quiet=read(url.absoluteString+"?mode=ro&immutable=1",sessionIDs:sessionIDs),
              stamp(path)==dbStamp, stamp(walPath)==wal,
              (wal != nil || absent(walPath)), absent(journalPath) else{return nil}
        return quiet
    }
    private static func read(_ uri:String,sessionIDs:Set<String>)->[String:ScheduleInfo]? {
        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_URI,nil)==SQLITE_OK else{return nil}
        let sql = """
        SELECT a.id, a.name, a.schedule_type, a.rrule,
        CASE WHEN json_valid(r.metadata_json) THEN json_extract(r.metadata_json,'$.sessionId') END,
        CASE WHEN json_valid(r.metadata_json) THEN json_extract(r.metadata_json,'$.conversationId') END,
        r.created_at
        FROM automation_runs r JOIN automations a ON a.id=r.automation_id
        """
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&q,nil) == SQLITE_OK, let q else { return nil }
        defer { sqlite3_finalize(q) }
        func field(_ idx: Int32) -> String? {
            guard sqlite3_column_type(q,idx) == SQLITE_TEXT, let p=sqlite3_column_text(q,idx) else { return nil }
            return String(cString:p)
        }
        var out: [String:ScheduleInfo] = [:]
        var ambiguous=Set<String>()
        while true {
            let step=sqlite3_step(q)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            guard let id=field(0), !id.isEmpty else { continue }
            let name=History.title(field(1)) ?? "定时任务"
            let info=ScheduleInfo(id:id, name:name, recurring:field(2)=="recurring" && !(field(3) ?? "").isEmpty,
                                  started:History.date(NSNumber(value:sqlite3_column_int64(q,6))))
            let matches=Set([field(4),field(5)].compactMap{$0}.filter{sessionIDs.contains($0)})
            if matches.count > 1 { ambiguous.formUnion(matches); continue }
            guard let sid=matches.first else { continue }
            if let old=out[sid],old.id != id { ambiguous.insert(sid); continue }
            if let old=out[sid], (old.started ?? .distantPast) > (info.started ?? .distantPast) { continue }
            out[sid]=info
        }
        for key in ambiguous { out.removeValue(forKey:key) }
        return out
    }
}
struct BoardEntry: Identifiable {
    let runs:[Session]
    var grouped:Bool { runs.count > 1 }
    var id:String { grouped ? "stack:"+runs[0].schedule!.id : "single:"+runs[0].id }
    var title:String { grouped ? (runs[0].schedule?.name ?? runs[0].title) : runs[0].title }
    var failures:Int { runs.filter{$0.status == .failed}.count }
    var unread:Int { runs.filter{$0.readMark == .unread}.count }
    static func inBucket(_ items:[Session]) -> [BoardEntry] {
        let groups=Dictionary(grouping:items.filter{$0.schedule?.recurring == true}){$0.schedule!.id}
        var placed=Set<String>()
        return items.compactMap { item in
            guard let s=item.schedule,s.recurring, let group=groups[s.id],group.count>1 else { return BoardEntry(runs:[item]) }
            return placed.insert(s.id).inserted ? BoardEntry(runs:group) : nil
        }
    }
}
struct BurstSelection: Identifiable {
    var id=UUID()
    var entry:BoardEntry
    let origin:CGRect
    let profile:Profile
    let bucket:Bucket
    var hour:Int?=nil
    func retaining(_ sessions:[Session])->Self? {
        let current=Dictionary(uniqueKeysWithValues:sessions.map{($0.id,$0)})
        let runs=entry.runs.compactMap{current[$0.id]}
        guard !runs.isEmpty else{return nil}
        var updated=self
        updated.entry=BoardEntry(runs:runs)
        return updated
    }
}
struct StackCard: View {
    @Environment(\.colorScheme) private var scheme
    let entry:BoardEntry
    var provenance:String?=nil
    let accent=Theme.hex(0x7785EF)
    var body:some View {
        ZStack(alignment:.topLeading) {
            RoundedRectangle(cornerRadius:9).fill(accent.opacity(0.28)).padding(.leading,8).offset(x:0,y:8)
            RoundedRectangle(cornerRadius:9).fill(accent.opacity(0.45)).padding(.leading,4).offset(x:0,y:4)
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:6) {
                    Image(systemName:"square.stack").foregroundStyle(accent)
                    Text("定时任务").foregroundStyle(.secondary).fixedSize()
                    if let provenance {TimelineSourceStamp(label:provenance)}
                    Spacer(minLength:0)
                    Text("\(entry.runs.count) 次运行").monospacedDigit().foregroundStyle(accent)
                    Image(systemName:"arrow.up.left.and.arrow.down.right").foregroundStyle(accent)
                }.font(.system(size:11,weight:.semibold))
                Text(entry.title).font(.system(size:13,weight:.semibold)).lineLimit(2)
                Spacer(minLength:0)
                HStack {
                    BoardTimestampText(date:entry.runs[0].boardTime,prefix:"最近 ")
                    Spacer()
                    if entry.unread > 0 { Text("\(entry.unread) 未读").foregroundStyle(accent) }
                    if entry.failures > 0 { Text("\(entry.failures) 次失败").foregroundStyle(RunPhase.failed.color) }
                }.font(.system(size:11)).foregroundStyle(.secondary)
            }.padding(11).frame(maxWidth:.infinity,maxHeight:.infinity)
                .background(Theme.hex(scheme == .dark ? 0x24283B : 0xF5F5FF),in:RoundedRectangle(cornerRadius:9))
                .overlay { RoundedRectangle(cornerRadius:9).strokeBorder(accent.opacity(0.75)) }
        }.padding(.bottom,8).padding(.trailing,7).frame(height:105)
    }
}
struct BurstView: View {
    let selection:BurstSelection
    let phase:(Session)->RunPhase
    let close:()->Void
    let open:(Session)->Void
    var chooseArt:((Session)->Void)?=nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @FocusState private var closeFocused:Bool
    @State private var revealed=false
    @State private var landed=false
    private let gap:CGFloat=10, tileHeight:CGFloat=105, inset:CGFloat=22, header:CGFloat=73

    struct Layout {
        let width: CGFloat, cell: CGFloat, bodyHeight: CGFloat, height: CGFloat, x: CGFloat, y: CGFloat
        let columns: Int, visible: Int
    }
    private func layout(_ size:CGSize)->Layout {
        let width=max(240,min(size.width-48,1120))
        let columns=max(1,Int((width-2*inset+gap)/215))
        let cell=(width-2*inset-CGFloat(columns-1)*gap)/CGFloat(columns)
        let count=selection.entry.runs.count
        let rows=(count+columns-1)/columns
        let h=max(tileHeight,min(CGFloat(rows)*(tileHeight+gap)-gap,size.height-190))
        let height=header+h+inset
        let visible=min(count,columns*max(1,Int((h+gap)/(tileHeight+gap))))
        return Layout(width:width,cell:cell,bodyHeight:h,height:height,x:(size.width-width)/2,y:(size.height-height)/2,
                      columns:columns,visible:visible)
    }
    var body:some View { GeometryReader { geo in surface(layout(geo.size)) } }
    private func surface(_ l:Layout)->some View {
        ZStack(alignment:.topLeading) {
            Color.black.opacity(revealed ? 0.40 : 0.0)
                .contentShape(Rectangle()).onTapGesture(perform:close).accessibilityHidden(true)
            panel(l)
            if !landed && !reduceMotion { flight(l) }
        }.task {
            if reduceMotion { revealed=true; landed=true; closeFocused=true; return }
            withAnimation(.easeOut(duration:0.20)){revealed=true}
            closeFocused=true
            do { try await Task.sleep(nanoseconds:UInt64(650+min(max(0,l.visible-1),8)*32)*1_000_000) }
            catch { return }
            landed=true
        }
    }
    private var heading:some View {
        HStack {
            VStack(alignment:.leading,spacing:6) {
                Text(selection.entry.title).font(.title2.weight(.semibold)).lineLimit(1)
                Text("\(selection.profile.label) · \(selection.bucket.range) · \(selection.entry.runs.count) 次运行")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength:10)
            Button(action:close) { Label("收起",systemImage:"xmark") }
                .keyboardShortcut(.cancelAction).focusable().focused($closeFocused)
                .accessibilityIdentifier("burst-close")
        }.padding(.horizontal,inset).frame(height:header)
    }
    private func panel(_ l:Layout)->some View {
        VStack(alignment:.leading,spacing:0) {
            heading
            ScrollView {
                LazyVGrid(columns:Array(repeating:GridItem(.fixed(l.cell),spacing:gap),count:l.columns),spacing:gap) {
                    ForEach(selection.entry.runs) { run in
                        ActionSessionCard(card:run,phase:phase(run),wide:true,
                            provenance:"WorkBuddy · "+selection.profile.label,jumpHelp:"在 \(selection.profile.label) 的 WorkBuddy 打开",
                            open:{open(run)},chooseArt:chooseArt.map{ action in { action(run) } })
                    }
                }
            }.padding(.horizontal,inset).frame(height:l.bodyHeight)
             .opacity(landed ? 1 : 0).allowsHitTesting(landed).accessibilityHidden(!landed)
        }.padding(.bottom,inset).frame(width:l.width,height:l.height)
            .background(Theme.hex(scheme == .dark ? 0x202631 : 0xF7F8FC),in:RoundedRectangle(cornerRadius:18))
            .overlay { RoundedRectangle(cornerRadius:18).strokeBorder(Color.primary.opacity(0.15)).allowsHitTesting(false) }
            .shadow(color:.black.opacity(0.32),radius:34,y:12)
            .opacity(revealed ? 1 : 0).offset(x:l.x,y:l.y)
            .accessibilityElement(children:.contain).accessibilityIdentifier("schedule-burst")
    }
    private func flight(_ l:Layout)->some View {
        let runs=Array(selection.entry.runs.prefix(l.visible).enumerated())
        return ForEach(runs,id:\.element.id) { index,run in
            FlyingCard(card:run,phase:phase(run),origin:selection.origin,destination:target(index,l),
                       width:l.cell,index:index)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
    private func target(_ index:Int,_ l:Layout)->CGPoint {
        CGPoint(x:l.x+inset+l.cell/2+CGFloat(index%l.columns)*(l.cell+gap),
                y:l.y+header+tileHeight/2+CGFloat(index/l.columns)*(tileHeight+gap))
    }


}
private struct FlyingCard:View {
    let card:Session, phase:RunPhase, origin:CGRect, destination:CGPoint, width:CGFloat, index:Int
    @State private var flying=false
    var body:some View {
        SessionCard(card:card,phase:phase,wide:true)
            .frame(width:width,height:105)
            .scaleEffect(flying ? 1 : min(0.9,origin.width/max(1,width)*0.66))
            .rotationEffect(.degrees(flying ? 0 : Double(index%5-2)*7))
            .shadow(color:.black.opacity(0.26),radius:10,y:4)
            .opacity(flying ? 1 : 0)
            .position(flying ? destination : CGPoint(x:origin.midX,y:origin.midY))
            .task {
                do { try await Task.sleep(nanoseconds:UInt64(12+min(index,8)*32)*1_000_000) }
                catch { return }
                withAnimation(.interpolatingSpring(stiffness:207,damping:17)){flying=true}
            }
    }
}




struct Profile: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let label: String
    let directory: String
    var isBuiltIn:Bool {Self.supported.contains(self)}
    static func == (lhs:Self,rhs:Self)->Bool {lhs.id==rhs.id}
    func hash(into hasher:inout Hasher) {hasher.combine(id)}
    static let supported = [
        Profile(id: "A", label: "实例 A", directory: ".workbuddy"),
        Profile(id: "B", label: "实例 B", directory: ".workbuddy-b"),
        Profile(id: "C", label: "实例 C", directory: ".workbuddy-c")
    ]
}
struct Session: Identifiable, Sendable {
    let id: String
    let workspace: String
    let title: String
    let time: Date
    var revision: Int64? = nil
    var status: RunPhase = .unknown
    var hasDisplayTitle: Bool = false
    var schedule: ScheduleInfo? = nil
    var prompt: Date? = nil
    var turn:TurnIdentity? = nil
    var correlatedActivity:Date? = nil
    var readMark:ReadMark = .unverified
    var artID:String = GroupArtAllocator.fallback
    var historicalStatus:Bool = false
    var groupLabel:String? = nil
    var credits:Decimal? = nil
    var locationLabel: String { groupLabel ?? workspace }
    var locationDescription: String {
        guard let groupLabel else { return "工作目录：\(workspace)" }
        return "分组：\(groupLabel)\n工作目录：\(workspace)"
    }
    var boardTime: Date { schedule?.started ?? time }
}
struct Snapshot: Sendable {
    var sessions: [Session]
    let accessible: Bool
    let truncatedFiles: Int
    let scannedFiles: Int
    var scheduleCache: [String:ScheduleInfo]? = nil
    var logCache: [URL:CachedLog] = [:]
    var nativeTitles: NativeTitles? = nil
    var workingFile:Schedules.Stamp? = nil
    var running:[String:WorkingObservation] = [:]
    var runningNeedsRetry=false
    var readObservations:[String:NativeReadObservation]=[:]
    var readNeedsRetry=false
    var savedReadUpdate:SavedReadProfile?=nil
    var groupMembership:NativeGroups.Membership?=nil
    var deletions:NativeDeletions?=nil
    var deletionsNeedRetry=false
}
struct CachedLog:Sendable {
    let stamp:Schedules.Stamp
    let session:Session?
    let truncated:Bool
}
enum Bucket: Int, CaseIterable {
    case lastHour, oneToThree, threeToFive, fiveToTwelve, twelveToTwentyFour, oneToThreeDays, older
    var label: String {
        switch self {
        case .lastHour: return "最近 1 小时"
        case .oneToThree: return "最近 3 小时"
        case .threeToFive: return "最近 5 小时"
        case .fiveToTwelve: return "最近 12 小时"
        case .twelveToTwentyFour: return "最近 24 小时"
        case .oneToThreeDays: return "最近 3 天"
        case .older: return "更早的会话"
        }
    }
    var range: String { ["0–1 小时","1–3 小时","3–5 小时","5–12 小时","12–24 小时","24–72 小时","≥72 小时"][rawValue] }
    static func of(_ time: Date, now: Date) -> Bucket {
        let hours = max(0, now.timeIntervalSince(time) / 3600)
        return Bucket(rawValue: [1.0, 3, 5, 12, 24, 72].filter { hours >= $0 }.count) ?? .older
    }
}
enum History {
    static let limit = 2 * 1024 * 1024
    static let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    static func date(_ millis: Any?) -> Date? {
        guard let n = millis as? NSNumber else { return nil }
        let x = n.doubleValue
        guard x >= 946_684_800_000 && x < 4_102_444_800_000 else { return nil }
        return Date(timeIntervalSince1970: x / 1000)
    }
    static func title(_ content: Any?) -> String? {
        let text: String?
        if let s = content as? String { text = s }
        else if let items = content as? [[String: Any]] {
            text = items.first(where: { ["text","input_text","output_text"].contains($0["type"] as? String ?? "") && ($0["text"] as? String)?.isEmpty == false })?["text"] as? String
        } else { text = nil }
        guard let text, !text.isEmpty else { return nil }
        var visible=text.trimmingCharacters(in:.whitespacesAndNewlines)
        while visible.hasPrefix("<system-reminder") {
            guard let end=visible.range(of:"</system-reminder>") else { return nil }
            visible=String(visible[end.upperBound...]).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        if visible.hasPrefix("<user_query>") {
            visible=String(visible.dropFirst("<user_query>".count))
            if let end=visible.range(of:"</user_query>") { visible=String(visible[..<end.lowerBound]) }
        }
        let line = visible.prefix(400).split(whereSeparator: { $0.isNewline }).first ?? ""
        let clean = line.filter { !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }
        return clean.isEmpty ? nil : String(clean.prefix(80))
    }
    static func scanLines(_ data: Data, expectedFileID: String) -> (Date?, String?, String?, Int64?, TurnFacts) {
        var latest: Date?
        var reply: Int64?
        var facts=TurnFacts()
        var titleText: String?
        var project: String?
        let end = data.lastIndex(of: 10) ?? data.startIndex
        for line in data[..<end].split(separator: 10) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            facts.consume(record,fileID:expectedFileID)
            guard record["type"] as? String == "message",
                  record["sessionId"] as? String == expectedFileID,
                  let stamp = date(record["timestamp"]) else { continue }
            let role = record["role"] as? String
            if role == "assistant", title(record["content"]) != nil,
               let timestamp = record["timestamp"] as? NSNumber {
                reply = max(reply ?? 0, timestamp.int64Value)
            }
            guard role == "user" else { continue }
            if let previous = latest {
                if stamp > previous { latest = stamp }
            } else { latest = stamp }
            if titleText == nil { titleText = title(record["content"]) }
            if project == nil, let cwd = record["cwd"] as? String, cwd.hasPrefix("/") {
                project = String(URL(fileURLWithPath: cwd).lastPathComponent.prefix(45))
            }
        }
        return (latest,titleText,project,reply,facts)
    }
    static func allowedDirectory(_ url: URL) -> Bool {
        guard let vals = try? url.resourceValues(forKeys: resourceKeys) else { return false }
        return vals.isDirectory == true && vals.isSymbolicLink != true
    }
    static func snapshot(for profile: Profile, at home: URL, source:URL?=nil, cachedSchedules: [String:ScheduleInfo]? = nil, cachedLogs: [URL:CachedLog] = [:], cachedTitles:NativeTitles? = nil, priorWorking:Snapshot? = nil, priorRead:SavedReadProfile? = nil) -> Snapshot {
        let base = source ?? home.appendingPathComponent(profile.directory, isDirectory: true)
        let root = base.appendingPathComponent("projects", isDirectory: true)
        let fm = FileManager.default
        guard allowedDirectory(base), allowedDirectory(root),
              let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(resourceKeys), options: [.skipsHiddenFiles])
        else { return Snapshot(sessions: [], accessible: false, truncatedFiles: 0, scannedFiles: 0) }
        var result: [String: Session] = [:]
        var nextCache:[URL:CachedLog]=[:]
        var truncated = 0, scanned = 0
        func insert(_ item:Session?) {
            guard let item else {return}
            if let old=result[item.id], old.time >= item.time {return}
            result[item.id]=item
        }
        for dir in dirs where allowedDirectory(dir) {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(resourceKeys), options: [.skipsHiddenFiles]) else { continue }
            for f in files where f.pathExtension.lowercased() == "jsonl" {
                guard let rv = try? f.resourceValues(forKeys: resourceKeys), rv.isRegularFile == true,
                      rv.isSymbolicLink != true, let stamp=Schedules.stamp(f.path)
                else { continue }
                if let cached=cachedLogs[f], cached.stamp==stamp {
                    scanned += 1
                    if cached.truncated {truncated += 1}
                    nextCache[f]=cached; insert(cached.session)
                    continue
                }
                guard let handle=try? FileHandle(forReadingFrom:f) else {continue}
                defer { try? handle.close() }
                guard let head = try? handle.read(upToCount: limit) else { continue }
                let name = f.deletingPathExtension().lastPathComponent
                var (time,title,label,revision,facts) = scanLines(head, expectedFileID: name)
                if let size = rv.fileSize, size > limit {
                    truncated += 1
                    if (try? handle.seek(toOffset: UInt64(max(limit, size-limit)))) != nil,
                       let tail = try? handle.read(upToCount: limit),
                       let newline = tail.firstIndex(of: 10) {
                        let (tailTime,tailTitle,tailLabel,tailRevision,tailFacts) = scanLines(Data(tail.suffix(from: newline+1)), expectedFileID: name)
                        if let tailTime, time.map({ tailTime > $0 }) ?? true { time = tailTime }
                        if title == nil { title = tailTitle }
                        if label == nil { label = tailLabel }
                        if let tailRevision { revision = max(revision ?? 0, tailRevision) }
                        facts.merge(tailFacts)
                    }
                }
                scanned += 1
                let session=time.map { time -> Session in
                    let changed=revision.map {Date(timeIntervalSince1970:Double($0)/1000)} ?? time
                    let displayTitle=facts.title ?? title
                    return Session(id:name,workspace:label ?? "工作区未识别",
                        title:displayTitle ?? "无文本标题的任务",time:max(time,changed),revision:revision,
                        status:facts.status,hasDisplayTitle:displayTitle != nil,prompt:facts.prompt,turn:facts.identity,correlatedActivity:facts.activity)
                }
                if Schedules.stamp(f.path)==stamp {
                    nextCache[f]=CachedLog(stamp:stamp,session:session,truncated:(rv.fileSize ?? 0)>limit)
                }
                insert(session)
            }
        }
        let database=base.appendingPathComponent("workbuddy.db")
        let liveDeletions=NativeDeletions.load(database)
        let currentDB=Schedules.stamp(database.path)
        let lastDeletions=priorWorking?.deletions
        let deletions=liveDeletions ?? (lastDeletions?.matches(currentDB)==true ? lastDeletions : nil)
        // WorkBuddy can retain logs for deleted sessions. Keep the parse cache,
        // but exclude those sessions from every presentation and count.
        for id in deletions?.ids ?? [] {result.removeValue(forKey:id)}
        let sessionIDs=Set(result.keys)
        let titles=NativeTitles.load(database,ids:sessionIDs,cached:cachedTitles)
        let refreshed=Schedules.load(database,sessionIDs:sessionIDs)
        let identified=refreshed ?? (Schedules.stamp(database.path) != nil ? cachedSchedules : nil) ?? [:]
        let now=Date()
        let working=WorkingRows.load(database,ids:sessionIDs)
        let stamp=Schedules.stamp(database.path)
        let prior=priorWorking?.workingFile
        let sameDB=stamp != nil && stamp?.dev==prior?.dev && stamp?.ino==prior?.ino
        var running:[String:WorkingObservation]=[:]
        let beforeRead=Schedules.stamp(database.path)
        let rawRead=NativeReadRows.load(database,ids:sessionIDs)
        let afterRead=Schedules.stamp(database.path)
        let readSameSource=beforeRead != nil && beforeRead?.dev==afterRead?.dev && beforeRead?.ino==afterRead?.ino
        let nativeRead=readSameSource ? rawRead : nil
        let durableRead=(nativeRead != nil && priorRead?.matches(afterRead)==true) ? (priorRead?.entries ?? [:]) : [:]
        var reading:[String:NativeReadObservation]=[:]
        let membership=NativeGroups.load(database)
        let credits=NativeSessionCredits.load(database,ids:sessionIDs)
        let named=result.values.map { item -> Session in
            let info=identified[item.id]
            let custom=titles?.titles[item.id]
            let nativePhase=working?.rows[item.id]
            let (phase,observation)=WorkingRows.resolve(item.status,turn:item.turn,activity:item.correlatedActivity,
                row:nativePhase?.phase == .running ? nativePhase?.updated : nil,
                pending:nativePhase?.phase == .waiting ? nativePhase?.updated : nil,
                available:working != nil,previous:sameDB ? priorWorking?.running[item.id] : nil,now:now)
            if let observation {running[item.id]=observation}
            let historic=stamp.flatMap { source in
                working?.matches(source)==true ? WorkingRows.historical(phase,turn:item.turn,activity:item.correlatedActivity,row:nativePhase,now:now) : nil
            }
            let inMemory=sameDB && readSameSource && stamp?.dev==afterRead?.dev && stamp?.ino==afterRead?.ino ? priorWorking?.readObservations[item.id] : nil
            let read=NativeReadRows.observe(nativeRead?[item.id],available:nativeRead != nil,
                     previous:inMemory ?? durableRead[item.id]?.observation,logRevision:item.revision)
            if let read {reading[item.id]=read}
            return Session(id:item.id,workspace:item.workspace,title:custom ?? info?.name ?? item.title,time:item.time,revision:item.revision,
                           status:historic ?? phase,hasDisplayTitle:custom != nil || info != nil || item.hasDisplayTitle,schedule:info,prompt:item.prompt,turn:item.turn,readMark:read?.mark ?? .unverified,
                           historicalStatus:historic != nil,groupLabel:membership?.labels[item.id],credits:credits[item.id])
        }
        return Snapshot(sessions: named.sorted {
            $0.boardTime == $1.boardTime ? $0.id < $1.id : $0.boardTime > $1.boardTime
        }, accessible: true, truncatedFiles: truncated, scannedFiles: scanned, scheduleCache:identified, logCache:nextCache,nativeTitles:titles,workingFile:stamp,running:running,runningNeedsRetry:working == nil && !running.isEmpty,
            readObservations:reading,readNeedsRetry:nativeRead == nil && !reading.isEmpty,
            savedReadUpdate:nativeRead == nil ? nil : afterRead.map{SavedReadProfile(stamp:$0,observations:reading)},
            groupMembership:membership,deletions:deletions,
            deletionsNeedRetry:liveDeletions==nil && currentDB != nil && !nextCache.isEmpty)
    }
}

enum RunPhase: String, CaseIterable, Identifiable {
    case running, completed, waiting, failed, planning, stopped, unknown
    var id: String { rawValue }
    var title: String {
        switch self {
        case .running: return "运行中"
        case .completed: return "已完成"
        case .waiting: return "待处理"
        case .failed: return "执行失败"
        case .planning: return "规划中"
        case .stopped: return "已停止"
        case .unknown: return "状态未知"
        }
    }
    var meaning:String {
        switch self {
        case .running: return "有明确的运行记录，正在执行。"
        case .completed: return "本次执行已正常结束。"
        case .waiting: return "已明确暂停，等待输入、确认或其他处理。"
        case .failed: return "本次执行因错误而结束。"
        case .planning: return "当前在梳理步骤，尚未进入执行。"
        case .stopped: return "本次执行被取消或中断。"
        case .unknown: return "没有足够记录判断；不等于已停止或待处理。"
        }
    }
    struct ColorEmphasis: Equatable {
        let fill:Int, ink:Int, border:Int
    }
    func emphasis(_ scheme:ColorScheme)->ColorEmphasis? {
        switch (self,scheme == .dark) {
        case (.completed,false): return ColorEmphasis(fill:0xDCEFE3,ink:0x07543A,border:0x4B906E)
        case (.waiting,false): return ColorEmphasis(fill:0xF7E4C1,ink:0x743E00,border:0xAD752B)
        case (.completed,true): return ColorEmphasis(fill:0x224736,ink:0xA5ECC0,border:0x65B88E)
        case (.waiting,true): return ColorEmphasis(fill:0x513818,ink:0xFFD399,border:0xCF9B57)
        default: return nil
        }
    }
    func tint(_ scheme:ColorScheme)->Color {
        let light=[0x144CAA,0x076B49,0x825000,0xA91F32,0x6239A7,0x515D70,0x4D596A]
        let dark=[0x9DC1FF,0x7FE4B7,0xFFCA77,0xFFA5B0,0xCFB0FF,0xC1CDDC,0xB9C7D6]
        return Theme.hex((scheme == .dark ? dark : light)[Self.allCases.firstIndex(of:self) ?? 6])
    }
    var color: Color {
        let palette = [0x3B82F6, 0x22A06B, 0xD97706, 0xDC4446, 0x8B5CF6, 0x94A3B8, 0x64748B]
        return Theme.hex(palette[Self.allCases.firstIndex(of: self) ?? 6])
    }
    var icon: String {
        switch self {
        case .running: return "play.circle"
        case .completed: return "checkmark.circle"
        case .waiting: return "pause.circle"
        case .failed: return "exclamationmark.circle"
        case .planning: return "list.bullet.circle"
        case .stopped: return "stop.circle"
        case .unknown: return "questionmark.circle"
        }
    }
}

struct PhaseHelpAnchors:PreferenceKey {
    static var defaultValue:[RunPhase:Anchor<CGRect>]=[:]
    static func reduce(value:inout [RunPhase:Anchor<CGRect>],nextValue:()->[RunPhase:Anchor<CGRect>]) {
        value.merge(nextValue()){_,new in new}
    }
}

struct PhaseScrollExtent:PreferenceKey {
    static var defaultValue:CGRect?=nil
    static func reduce(value:inout CGRect?,nextValue:()->CGRect?) {value=nextValue() ?? value}
}

struct StatusScrollEdges:Equatable {
    let leading:Bool
    let trailing:Bool
    init(content:CGRect?,viewport:CGFloat) {
        leading=(content?.minX ?? 0) < -2
        trailing=(content?.maxX ?? 0) > viewport+2
    }
}

struct StatusLegend:View {
    let counts:[RunPhase:Int]
    let selected:RunPhase?
    let active:Bool
    @Binding var hovered:RunPhase?
    let choose:(RunPhase?)->Void
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:6) {
                overall
                ForEach(RunPhase.allCases) { phase in chip(phase) }
            }.padding(.vertical,2).padding(.horizontal,2)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key:PhaseScrollExtent.self,
                            value:geometry.frame(in:.named("visible-status-strip")))
                    }
                }
        }.coordinateSpace(name:"visible-status-strip")
        .overlayPreferenceValue(PhaseScrollExtent.self) { content in
            GeometryReader { geometry in
                let edges=StatusScrollEdges(content:content,viewport:geometry.size.width)
                let surface=Theme.hex(scheme == .dark ? 0x12161C : 0xF7F8FA)
                HStack(spacing:0) {
                    if edges.leading {
                        LinearGradient(colors:[surface,surface.opacity(0)],startPoint:.leading,endPoint:.trailing)
                            .frame(width:20)
                    }
                    Spacer(minLength:0)
                    if edges.trailing {
                        LinearGradient(colors:[surface.opacity(0),surface],startPoint:.leading,endPoint:.trailing)
                            .frame(width:20)
                    }
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.opacity(active ? 1 : 0.82)
    }
    private var overall:some View {
        Button {choose(nil)} label:{
            HStack(spacing:5) {
                Image(systemName:"line.3.horizontal.decrease")
                Text("全部")
            }.font(.system(size:11,weight:.semibold))
                .padding(.horizontal,8).frame(height:25)
                .background(Color.primary.opacity(selected==nil ? 0.14 : 0.05),in:Capsule())
        }.buttonStyle(.plain).fixedSize()
          .accessibilityIdentifier("phase-all")
          .accessibilityAddTraits(selected==nil ? .isSelected : [])
    }
    private func chip(_ phase:RunPhase)->some View {
        let s=selected==phase
        let emphasis=phase.emphasis(scheme)
        let color=emphasis.map {Theme.hex($0.ink)} ?? phase.tint(scheme)
        let background=emphasis.map {Theme.hex($0.fill)} ?? color.opacity(s ? 0.18 : 0.075)
        let edge=s ? color.opacity(0.95) : emphasis.map {Theme.hex($0.border)} ?? color.opacity(0.49)
        let count=counts[phase,default:0]
        return Button {choose(s ? nil : phase)} label:{
            HStack(spacing:5) {
                Image(systemName:phase.icon)
                Text(phase.title)
                Text("\(count)").monospacedDigit().opacity(0.8)
            }.font(.system(size:11,weight:.semibold))
                .foregroundStyle(color)
                .padding(.horizontal,8).frame(height:25)
                .background(background,in:Capsule())
                .overlay { Capsule().stroke(edge,
                                            style:StrokeStyle(lineWidth:s ? 1.5 : 1,dash:phase == .unknown ? [4,3] : [])) }
        }.buttonStyle(.plain).fixedSize()
         .onHover { inside in
             if inside {hovered=phase}
             else if hovered==phase {hovered=nil}
         }
         .anchorPreference(key:PhaseHelpAnchors.self,value:.bounds){[phase:$0]}
         .accessibilityLabel("\(phase.title)，\(count) 条")
         .accessibilityHint(phase.meaning)
         .accessibilityIdentifier("phase-"+phase.rawValue)
         .accessibilityAddTraits(s ? .isSelected : [])
    }
}


enum Theme {
    static func hex(_ n: Int) -> Color {
        Color(red: Double((n >> 16) & 255) / 255, green: Double((n >> 8) & 255) / 255, blue: Double(n & 255) / 255)
    }
    static let unread = hex(0xCC4355)
    static let archived = hex(0x78716C)
    static let spacing: CGFloat = 10
    static let margin: CGFloat = 20
    static let cardMin: CGFloat = 210
    static let cardMax: CGFloat = 280
}
enum Shade: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { self == .system ? "跟随系统" : self == .light ? "浅色" : "深色" }
}

@_silgen_name("proc_pidpath") func buddyPIDPath(_ pid:Int32,_ buf:UnsafeMutableRawPointer?,_ size:UInt32)->Int32
enum SessionJump {
    static let nativeBundle = "com.tencent.workbuddy.mac"
    struct Target { let app: NSRunningApplication; let pid: pid_t }
    static func nativeURL(_ id: String) -> URL? {
        guard let v=UUID(uuidString:id) else { return nil }
        return URL(string:"workbuddy://chat/\(v.uuidString.lowercased())")
    }
    static func lockPID(_ value: String) -> pid_t? {
        guard let part=value.split(separator:"-").last, let pid=Int32(part),pid>1 else { return nil }
        return pid
    }
    static func profileHome(_ p: Profile, _ home: URL) -> URL {
        home.appendingPathComponent(p.directory,isDirectory:true)
    }
    @MainActor static func target(_ p:Profile,_ home:URL,source:URL?=nil,custom:Bool=false)->Target? {
        let root=source ?? profileHome(p,home)
        let choices=custom ? [false,true] : [p.id=="C"]
        let targets=choices.compactMap { usesLauncher in
            verified(root:root,usesLauncher:usesLauncher,expectedName:custom ? nil : (p.id=="C" ? "WorkBuddy-C.app" : "WorkBuddy.app"))
        }
        guard Set(targets.map(\.pid)).count==1 else{return nil}
        return targets.first
    }
    @MainActor private static func verified(root:URL,usesLauncher:Bool,expectedName:String?)->Target? {
        let lock=usesLauncher ? root.appendingPathComponent("launcher.pid") :
            root.appendingPathComponent("app/SingletonLock")
        let fm=FileManager.default
        let raw:String?
        if usesLauncher {
            guard let attrs=try? fm.attributesOfItem(atPath:lock.path),attrs[.type] as? FileAttributeType == .typeRegular,
                  ((attrs[.size] as? NSNumber)?.intValue ?? 99) < 48
            else {return nil}
            raw=(try? String(contentsOf:lock,encoding:.utf8))?.trimmingCharacters(in:.whitespacesAndNewlines)
        } else {
            if let link=try? fm.destinationOfSymbolicLink(atPath:lock.path) {raw=lockPID(link).map(String.init)} else {raw=nil}
        }
        guard let raw,let pid=Int32(raw),pid>1,
              let app=NSRunningApplication(processIdentifier:pid),!app.isTerminated,
              app.bundleIdentifier==nativeBundle,let bundle=app.bundleURL,
              expectedName.map({bundle.lastPathComponent==$0}) ?? true
        else {return nil}
        var path=[CChar](repeating:0,count:4096)
        let got=path.withUnsafeMutableBytes {buddyPIDPath(pid,$0.baseAddress,UInt32($0.count))}
        let expected=(Bundle(url:bundle)?.executableURL ?? bundle.appendingPathComponent("Contents/MacOS/Electron")).resolvingSymlinksInPath().path
        guard got>0,URL(fileURLWithPath:String(cString:path)).resolvingSymlinksInPath().path==expected else{return nil}
        var kernel=kinfo_proc(); var size=MemoryLayout<kinfo_proc>.stride
        var selector:[Int32]=[CTL_KERN,KERN_PROC,KERN_PROC_PID,pid]
        guard sysctl(&selector,4,&kernel,&size,nil,0)==0,size>0 else{return nil}
        var info=stat()
        guard lstat(lock.path,&info)==0 else{return nil}
        let stamp=Int64(info.st_mtimespec.tv_sec)
        let born=Int64(kernel.kp_proc.p_starttime.tv_sec)
        guard born>0,abs(stamp-born)<180 else{return nil}
        return Target(app:app,pid:pid)
    }
    static func deliver(_ url: URL,to pid:pid_t) -> String? {
        do {
            let code=NSAppleEventDescriptor(eventClass:AEEventClass(0x4755524c),eventID:AEEventID(0x4755524c),
                targetDescriptor:NSAppleEventDescriptor(processIdentifier:pid),
                returnID:AEReturnID(kAutoGenerateReturnID),transactionID:AETransactionID(kAnyTransactionID))
            code.setParam(NSAppleEventDescriptor(string:url.absoluteString),forKeyword:AEKeyword(keyDirectObject))
            let result=try code.sendEvent(options:[.waitForReply,.neverInteract],timeout:4)
            if let n=result.paramDescriptor(forKeyword:AEKeyword(keyErrorNumber))?.int32Value,n != 0 {
                return "WorkBuddy 未接收跳转请求（\(n)）。"
            }
            return nil
        } catch {
            let n=(error as NSError).code
            if n == -1743 { return "macOS 未授权 AgentDesk 控制 WorkBuddy。请检查「系统设置 → 隐私与安全性 → 自动化」。" }
            return "目标实例未确认收到跳转（\(n)）。不会改用其他实例打开。"
        }
    }
}
struct TurnFacts {
    var prompt:Date?
    var requestIDs:Set<String>=[]
    var userID:String?
    var title:String?
    var titleAt:Date?
    var terminals:[Terminal]=[]
    var parents:[String:String]=[:]
    var activityByRequest:[String:Date]=[:]
    var identity:TurnIdentity? { prompt.map { TurnIdentity(prompt:$0,requests:requestIDs,messageID:userID) } }
    var activity:Date? { requestIDs.compactMap{activityByRequest[$0]}.max() }
    struct Terminal {
        let at:Date
        let ids:Set<String>
        let parent:String?
        let state:RunPhase
    }
    static func requestIDs(_ event:[String:Any])->Set<String> {
        let p=event["providerData"] as? [String:Any] ?? [:]
        return Set([event["requestId"],event["rootRequestId"],p["conversationRequestId"],p["rootRequestId"]].compactMap {
            guard let v=$0 as? String,!v.isEmpty,v.count<220 else { return nil }
            return v
        })
    }
    static func terminal(_ x:[String:Any])->RunPhase? {
        let reason=(x["stopReason"] as? String)?.lowercased()
        if ["cancelled","canceled","stopped","cancel","interrupted","killed","user_cancelled"].contains(reason ?? "") { return .stopped }
        if x["error"] is [String:Any] || ["error","max_turn_requests","failed"].contains(reason ?? "") { return .failed }
        if reason=="end_turn" { return .completed }
        return nil
    }
    private static func startsUserTurn(_ event:[String:Any]) -> Bool {
        let provider=event["providerData"] as? [String:Any] ?? [:]
        // Background notifications can have a user role without opening a user turn.
        return provider["startsNewUserRequest"] as? Bool != false &&
               provider["isMeta"] as? Bool != true &&
               provider["__codebuddyInteractionType"] as? String != "notification"
    }
    mutating func consume(_ x:[String:Any],fileID:String) {
        guard let kind=x["type"] as? String,let at=History.date(x["timestamp"]) else{return}
        if let sid=x["sessionId"] as? String,sid != fileID {return}
        let id=x["id"] as? String
        let parent=x["parentId"] as? String ?? x["logicalParentId"] as? String
        if let id,let parent { parents[id]=parent }
        if kind=="ai-title",x["sessionId"] as? String == fileID,let t=History.title(x["aiTitle"]),titleAt.map({ at >= $0 }) ?? true {
            title=t; titleAt=at
        }
        if kind=="message",x["role"] as? String=="user",x["sessionId"] as? String==fileID,
           Self.startsUserTurn(x),prompt.map({ at >= $0 }) ?? true {
            prompt=at;requestIDs=Self.requestIDs(x);userID=id
        }
        if (kind=="message" && x["role"] as? String=="assistant") ||
            ["reasoning","function_call","function_call_result"].contains(kind) {
            for rid in Self.requestIDs(x) {
                activityByRequest[rid]=max(activityByRequest[rid] ?? .distantPast,at)
            }
        }
        if kind=="acp-terminal-state",let state=Self.terminal(x) {
            terminals.append(Terminal(at:at,ids:Self.requestIDs(x),parent:parent,state:state))
        }
    }
    mutating func merge(_ other:TurnFacts) {
        if let p=other.prompt,prompt.map({p >= $0}) ?? true {
            prompt=p;requestIDs=other.requestIDs;userID=other.userID
        }
        if let t=other.titleAt,titleAt.map({t >= $0}) ?? true { title=other.title;titleAt=t }
        activityByRequest.merge(other.activityByRequest,uniquingKeysWith:max)
        terminals.append(contentsOf:other.terminals)
        parents.merge(other.parents) { old,_ in old }
    }
    func owns(_ t:Terminal)->Bool {
        if !requestIDs.isEmpty && !t.ids.isEmpty { return !requestIDs.isDisjoint(with:t.ids) }
        guard let id=userID else{return false}
        var current=t.parent
        var visited=Set<String>()
        while let p=current,visited.count < 200,visited.insert(p).inserted {
            if p==id {return true}
            current=parents[p]
        }
        return false
    }
    var status:RunPhase {
        guard let prompt else{return .unknown}
        return terminals.filter { $0.at >= prompt && owns($0) }.max { $0.at < $1.at }?.state ?? .unknown
    }
}

enum WorkBuddySource {
    static let key="workBuddySourceFolders.v1"
    static func root(_ profile:Profile,home:URL,locations:[String:String])->URL {
        let chosen=locations[profile.id].flatMap{$0.hasPrefix("/") ? URL(fileURLWithPath:$0,isDirectory:true) : nil}
        return (chosen ?? home.appendingPathComponent(profile.directory,isDirectory:true)).standardizedFileURL.resolvingSymlinksInPath()
    }
    enum Status:Equatable {
        case ready,missing,wrongFolder,denied,incompatible,busy
        var title:String {
            switch self {
            case .ready:return "数据可读"
            case .missing:return "未找到目录"
            case .wrongFolder:return "不是 WorkBuddy 数据目录"
            case .denied:return "没有读取权限"
            case .incompatible:return "数据库格式暂不支持"
            case .busy:return "暂时无法读取"
            }
        }
        var symbol:String {
            switch self {
            case .ready:return "checkmark.circle"
            case .missing:return "folder.badge.questionmark"
            case .wrongFolder,.incompatible:return "exclamationmark.triangle"
            case .denied:return "lock"
            case .busy:return "clock"
            }
        }
        var nextStep:String? {
            switch self {
            case .ready:return nil
            case .missing:return "先打开一次 WorkBuddy，或选择实际的数据目录。"
            case .wrongFolder:return "请选择同时包含 workbuddy.db 和 projects 的目录。"
            case .denied:return "请检查当前 Mac 用户的文件夹读取权限，再点「重新检测」。"
            case .incompatible:return "请确认选的是 WorkBuddy 正在使用的目录，而不是导出的备份。"
            case .busy:return "稍等片刻，再点「重新检测」。"
            }
        }
    }
    private static func checkPath(_ path:String,directory:Bool,missing:Status)->Status {
        var st=stat()
        if lstat(path,&st) != 0 {
            if errno==EACCES || errno==EPERM {return .denied}
            if errno==ENOENT || errno==ENOTDIR {return missing}
            return .busy
        }
        if (st.st_mode & S_IFMT) != (directory ? S_IFDIR : S_IFREG) {return .wrongFolder}
        return access(path,directory ? R_OK|X_OK : R_OK)==0 ? .ready : .denied
    }
    static func status(_ url:URL)->Status {
        let db=url.appendingPathComponent("workbuddy.db")
        let path=db.path, walPath=path+"-wal", journal=path+"-journal"
        for (item,directory,missing) in [(url.path,true,Status.missing),(url.appendingPathComponent("projects").path,true,.wrongFolder),(path,false,.wrongFolder)] {
            let verdict=checkPath(item,directory:directory,missing:missing)
            if verdict != .ready {return verdict}
        }
        guard let before=Schedules.stamp(path) else{return .busy}
        let wal=Schedules.stamp(walPath)
        let live=wal != nil && Schedules.stamp(path+"-shm") != nil
        if !live && !((wal?.bytes==0 || (wal==nil && Schedules.absent(walPath))) && Schedules.absent(journal)) {return .busy}
        let uri=db.absoluteString+(live ? "?mode=ro" : "?mode=ro&immutable=1")
        var handle:OpaquePointer?,query:OpaquePointer?
        defer {if let query {sqlite3_finalize(query)};if let handle {sqlite3_close(handle)}}
        let opened=sqlite3_open_v2(uri,&handle,SQLITE_OPEN_READONLY|SQLITE_OPEN_URI,nil)
        var result=opened
        if opened==SQLITE_OK {
            result=sqlite3_prepare_v2(handle,"SELECT id, deleted_at FROM sessions LIMIT 0",-1,&query,nil)
            if result==SQLITE_OK,let query {
                let finish=sqlite3_step(query)
                result=finish==SQLITE_DONE ? SQLITE_OK : finish
            }
        }
        guard let after=Schedules.stamp(path),after.dev==before.dev,after.ino==before.ino else{return .busy}
        if !live && (before != after || wal != Schedules.stamp(walPath) || !Schedules.absent(journal)) {return .busy}
        switch result & 255 {
        case SQLITE_OK:return .ready
        case SQLITE_NOTADB,SQLITE_CORRUPT,SQLITE_ERROR:return .incompatible
        case SQLITE_PERM,SQLITE_AUTH:return .denied
        default:return .busy
        }
    }
    static func problem(_ root:URL)->String? {
        let issue=status(root)
        guard let action=issue.nextStep else{return nil}
        return issue.title+"。"+action
    }
    static func overlap(_ a:URL,_ b:URL)->Bool {
        let ap=a.path,bp=b.path
        if ap==bp || ap.hasPrefix(bp+"/") || bp.hasPrefix(ap+"/") {return true}
        if let sa=Schedules.stamp(a.appendingPathComponent("workbuddy.db").path),
           let sb=Schedules.stamp(b.appendingPathComponent("workbuddy.db").path) {
            return sa.dev==sb.dev && sa.ino==sb.ino
        }
        return false
    }
}

struct DirectoryPreferenceShelf:Codable {
    struct Entry:Codable {
        var read:SavedReadProfile?
        var personal:[String:String]?
    }
    static let key="workBuddyDirectoryPreferences.v1"
    private var entries:[String:Entry]=[:]
    mutating func put(_ entry:Entry,at source:URL) {
        entries[source.path]=(entry.read != nil || entry.personal?.isEmpty==false) ? entry : nil
    }
    func get(_ source:URL)->Entry {
        entries[source.path] ?? Entry(read:nil,personal:nil)
    }
}

@MainActor final class DeskModel: ObservableObject {
    static let showScheduledKey="showScheduledSessions"
    static let countScheduledUnreadKey="countScheduledInUnread.v1"
    static let spriteMotionKey="agentDeskSpriteMotion.v1"
    static let defaultBuckets: Set<Bucket> = [.lastHour, .oneToThree, .threeToFive, .fiveToTwelve]
    @Published var profile: Profile
    @Published var snapshots: [Profile: Snapshot] = [:]
    @Published var openBuckets: [Profile: Set<Bucket>] = [:]
    @Published var phases: [Profile: RunPhase] = [:]
    @Published var busy = false
    @Published var lastRefresh: Date?
    @Published private(set) var shade: Shade
    @Published private(set) var showScheduled:Bool
    @Published private(set) var spriteMotion:Bool
    @Published private(set) var countScheduledUnread:Bool
    @Published private(set) var locationOverrides:[String:String]
    @Published private(set) var profiles=Profile.supported
    @Published private(set) var hideUnconfigured=true
    static let customInstancesKey="workBuddyCustomInstances.v1"
    static let instanceLabelsKey="workBuddyInstanceLabels.v1"
    static let hideUnconfiguredKey="workBuddyHideUnconfigured.v1"
    var visibleProfiles:[Profile] {
        guard hideUnconfigured else{return profiles}
        return profiles.filter { p in
            if locationOverrides[p.id] != nil || snapshots[p]?.accessible==true {return true}
            let root=sourceRoot(p)
            return Schedules.stamp(root.appendingPathComponent("workbuddy.db").path) != nil
                && FileManager.default.fileExists(atPath:root.appendingPathComponent("projects").path)
        }
    }
    private var sourceRevision=0
    @Published var actionNotice: String?
    @Published var jumpBusy=false
    @Published var showSourceSettings=false
    let home: URL
    let defaults: UserDefaults?
    private var watch:LogWatch?
    private var metadataTimer:Timer?
    private struct MetadataStamp:Equatable {
        let db:Schedules.Stamp?
        let wal:Schedules.Stamp?
    }
    private var metadataStamps:[Profile:MetadataStamp]=[:]
    private var lastDeletionRetry:[Profile:TimeInterval]=[:]
    private func checkMetadataChanges() {
        var changed=Set<Profile>()
        let now=ProcessInfo.processInfo.systemUptime
        for profile in profiles {
            let base=sourceRoot(profile).appendingPathComponent("workbuddy.db").path
            let stamp=MetadataStamp(db:Schedules.stamp(base),wal:Schedules.stamp(base+"-wal"))
            if let prior=metadataStamps.updateValue(stamp,forKey:profile), prior != stamp {changed.insert(profile)}
            if snapshots[profile]?.runningNeedsRetry==true || snapshots[profile]?.readNeedsRetry==true {changed.insert(profile)}
            if snapshots[profile]?.deletionsNeedRetry==true, now-(lastDeletionRetry[profile] ?? -.infinity)>=0.75 {
                lastDeletionRetry[profile]=now
                changed.insert(profile)
            }
        }
        enqueue(changed)
    }
    private var debounce:Task<Void,Never>?
    private var pending=Set<Profile>()
    private var liveClients:[Profile:SessionJump.Target]=[:]
    private var groupArt=GroupArtAllocator()
    private var savedRead:[String:SavedReadProfile]=[:]
    private var directoryShelf=DirectoryPreferenceShelf()
    init(home: URL, defaults: UserDefaults? = .standard) {
        self.home = home; self.defaults = defaults
        locationOverrides=defaults?.dictionary(forKey:WorkBuddySource.key) as? [String:String] ?? [:]
        if let encoded=defaults?.data(forKey:DirectoryPreferenceShelf.key),
           let shelf=try? JSONDecoder().decode(DirectoryPreferenceShelf.self,from:encoded) {directoryShelf=shelf}
        if let saved=defaults?.data(forKey:GroupArtAllocator.storageKey),let mapping=try? JSONDecoder().decode(GroupArtAllocator.self,from:saved) {groupArt=mapping}
        if let saved=defaults?.data(forKey:SavedReadProfile.storageKey),let reads=try? JSONDecoder().decode([String:SavedReadProfile].self,from:saved) {savedRead=reads}
        let storedLocations=defaults?.dictionary(forKey:WorkBuddySource.key) as? [String:String] ?? [:]
        let storedLabels=defaults?.dictionary(forKey:Self.instanceLabelsKey) as? [String:String] ?? [:]
        var loaded=Profile.supported.map{Profile(id:$0.id,label:storedLabels[$0.id] ?? $0.label,directory:$0.directory)}
        if let data=defaults?.data(forKey:Self.customInstancesKey),
           let custom=try? JSONDecoder().decode([Profile].self,from:data) {
            for p in custom where p.id.hasPrefix("custom-") && storedLocations[p.id]?.hasPrefix("/")==true
                && !loaded.contains(p) {
                let path=WorkBuddySource.root(p,home:home,locations:storedLocations)
                if !loaded.contains(where:{WorkBuddySource.overlap(path,WorkBuddySource.root($0,home:home,locations:storedLocations))}) {
                    loaded.append(p)
                }
            }
        }
        profiles=loaded
        profile = loaded.first { $0.id == defaults?.string(forKey:"selectedProfile") } ?? loaded[0]
        shade = Shade(rawValue: defaults?.string(forKey:"boardTheme") ?? "") ?? .system
        showScheduled = defaults?.object(forKey:Self.showScheduledKey) as? Bool ?? true
        spriteMotion = defaults?.object(forKey:Self.spriteMotionKey) as? Bool ?? true
        countScheduledUnread = defaults?.object(forKey:Self.countScheduledUnreadKey) as? Bool ?? true
        hideUnconfigured=defaults?.object(forKey:Self.hideUnconfiguredKey) as? Bool ?? true
        ensureVisibleSelection()
    }
    private func ensureVisibleSelection() {
        if !visibleProfiles.contains(profile),let next=visibleProfiles.first {choose(next)}
    }
    func setHideUnconfigured(_ value:Bool) {
        hideUnconfigured=value
        defaults?.set(value,forKey:Self.hideUnconfiguredKey)
        ensureVisibleSelection()
    }
    private func storeProfiles() {
        let custom=profiles.filter{ !$0.isBuiltIn }
        if let bytes=try? JSONEncoder().encode(custom) {defaults?.set(bytes,forKey:Self.customInstancesKey)}
        let labels=Dictionary(uniqueKeysWithValues:profiles.filter(\.isBuiltIn).map{($0.id,$0.label)})
        defaults?.set(labels,forKey:Self.instanceLabelsKey)
    }
    func renameInstance(_ p:Profile,to label:String) {
        let value=String(label.trimmingCharacters(in:.whitespacesAndNewlines).prefix(48))
        guard !value.isEmpty,let index=profiles.firstIndex(of:p) else{return}
        let next=Profile(id:p.id,label:value,directory:p.directory)
        profiles[index]=next
        if profile==p {profile=next}
        storeProfiles()
    }
    func addInstance(_ folder:URL)->String? {
        let token="custom-"+UUID().uuidString.lowercased()
        let p=Profile(id:token,label:String(folder.lastPathComponent.prefix(48)),directory:".workbuddy-"+token)
        if let error=setDirectory(folder,for:p) {return error}
        profiles.append(p)
        storeProfiles()
        if metadataTimer != nil {installWatch()}
        choose(p)
        enqueue([p])
        return nil
    }
    func removeInstance(_ p:Profile) {
        guard !p.isBuiltIn,profiles.contains(p) else{return}
        let url=sourceRoot(p)
        directoryShelf.put(.init(read:savedRead[p.id],personal:groupArt.personalArt?[p.id]),at:url)
        if let bytes=try? JSONEncoder().encode(directoryShelf) {defaults?.set(bytes,forKey:DirectoryPreferenceShelf.key)}
        sourceRevision+=1
        profiles.removeAll{$0==p}
        locationOverrides.removeValue(forKey:p.id)
        defaults?.set(locationOverrides,forKey:WorkBuddySource.key)
        storeProfiles()
        pending.remove(p)
        snapshots.removeValue(forKey:p)
        liveClients.removeValue(forKey:p)
        openBuckets.removeValue(forKey:p)
        metadataStamps.removeValue(forKey:p)
        lastDeletionRetry.removeValue(forKey:p)
        savedRead.removeValue(forKey:p.id)
        groupArt.byProfile.removeValue(forKey:p.id)
        groupArt.personalArt?.removeValue(forKey:p.id)
        storeArt()
        if let bytes=try? JSONEncoder().encode(savedRead) {defaults?.set(bytes,forKey:SavedReadProfile.storageKey)}
        if profile==p {choose(visibleProfiles.first ?? profiles[0])}
        if metadataTimer != nil {installWatch()}
    }
    func sourceRoot(_ p:Profile)->URL {WorkBuddySource.root(p,home:home,locations:locationOverrides)}
    func directoryReport(_ p:Profile)->WorkBuddySource.Status {WorkBuddySource.status(sourceRoot(p))}
    private func runtime(_ p:Profile)->SessionJump.Target? {
        SessionJump.target(p,home,source:sourceRoot(p),custom:locationOverrides[p.id] != nil)
    }
    func setDirectory(_ folder:URL?,for p:Profile)->String? {
        guard folder != nil || p.isBuiltIn else{return "请使用移除实例。"}
        var candidate=locationOverrides
        if let folder {
            guard folder.isFileURL else {return "请选择本地文件夹。"}
            let canonical=folder.standardizedFileURL.resolvingSymlinksInPath()
            if let problem=WorkBuddySource.problem(canonical) {return problem}
            let automatic=WorkBuddySource.root(p,home:home,locations:[:])
            candidate[p.id]=p.isBuiltIn && canonical==automatic ? nil : canonical.path
        } else {candidate.removeValue(forKey:p.id)}
        let next=WorkBuddySource.root(p,home:home,locations:candidate)
        for other in profiles where other != p {
            if WorkBuddySource.overlap(next,WorkBuddySource.root(other,home:home,locations:candidate)) {
                return "这个目录与\(other.label) 的数据目录重复或重叠，请换一个。"
            }
        }
        guard candidate != locationOverrides else{return nil}
        let old=sourceRoot(p)
        directoryShelf.put(.init(read:savedRead[p.id],personal:groupArt.personalArt?[p.id]),at:old)
        let restored=directoryShelf.get(next)
        if let encoded=try? JSONEncoder().encode(directoryShelf) {defaults?.set(encoded,forKey:DirectoryPreferenceShelf.key)}
        sourceRevision+=1
        locationOverrides=candidate
        defaults?.set(candidate,forKey:WorkBuddySource.key)
        snapshots.removeValue(forKey:p)
        liveClients.removeValue(forKey:p)
        groupArt.byProfile.removeValue(forKey:p.id)
        var personal=groupArt.personalArt ?? [:]
        personal[p.id]=restored.personal
        groupArt.personalArt=personal
        storeArt()
        savedRead[p.id]=restored.read
        if let encoded=try? JSONEncoder().encode(savedRead) {defaults?.set(encoded,forKey:SavedReadProfile.storageKey)}
        metadataStamps.removeValue(forKey:p)
        lastDeletionRetry.removeValue(forKey:p)
        if metadataTimer != nil {installWatch()}
        ensureVisibleSelection()
        enqueue([p])
        return nil
    }
    func restoreDefaultExpansion(in p:Profile) {openBuckets[p]=Self.defaultBuckets}
    func choose(_ p: Profile) {
        profile = p
        defaults?.set(p.id,forKey:"selectedProfile")
    }
    func setShade(_ s: Shade) { shade = s; defaults?.set(s.rawValue,forKey:"boardTheme") }
    func setShowScheduled(_ value:Bool) {
        showScheduled=value
        defaults?.set(value,forKey:Self.showScheduledKey)
    }
    func setSpriteMotion(_ value:Bool) {
        spriteMotion=value
        defaults?.set(value,forKey:Self.spriteMotionKey)
    }
    func setCountScheduledUnread(_ value:Bool) {
        countScheduledUnread=value
        defaults?.set(value,forKey:Self.countScheduledUnreadKey)
    }
    func unreadTotal(_ sessions:[Session])->Int {
        sessions.reduce(0){sum,s in
            sum+(s.readMark == .unread && (countScheduledUnread || s.schedule==nil) ? 1 : 0)
        }
    }
    func currentUnreadTotal()->Int? {
        guard let snapshot=snapshots[profile],snapshot.accessible else{return nil}
        return unreadTotal(snapshot.sessions)
    }
    func allKnownUnread()->Int? {
        let readable=visibleProfiles.compactMap{snapshots[$0]}.filter(\.accessible)
        return readable.isEmpty ? nil : readable.reduce(0){$0+unreadTotal($1.sessions)}
    }
    func visibleSessions(_ sessions:[Session])->[Session] {
        showScheduled ? sessions : sessions.filter{$0.schedule==nil}
    }
    func totals(in p:Profile)->InstancePhaseTotals? {
        guard let snap=snapshots[p],snap.accessible else{return nil}
        return InstancePhaseTotals(visibleSessions(snap.sessions).map{phase($0,in:p)})
    }
    func artChoice(_ card:Session,in p:Profile)->ArtChoice? {
        guard let membership=snapshots[p]?.groupMembership,membership.knownIDs.contains(card.id),
              let current=snapshots[p]?.sessions.first(where:{$0.id==card.id}) else{return nil}
        return ArtChoice(profile:p,session:card.id,group:membership.groups[card.id],current:current.artID)
    }
    func applyArt(_ id:String,choice:ArtChoice)->Bool {
        let p=choice.profile
        let database=sourceRoot(p).appendingPathComponent("workbuddy.db")
        guard let live=NativeGroups.load(database),live.knownIDs.contains(choice.session),
              live.groups[choice.session]==choice.group,
              groupArt.pick(id,group:choice.group,profile:p.id,session:choice.session,allowed:GroupArtCatalog.selectableIDs) else{
            enqueue([p])
            return false
        }
        storeArt()
        snapshots=Dictionary(uniqueKeysWithValues:snapshots.map{(key,value) in (key,decorating(value,in:key))})
        return true
    }
    private func storeArt() {
        if let encoded=try? JSONEncoder().encode(groupArt) {defaults?.set(encoded,forKey:GroupArtAllocator.storageKey)}
    }
    private func decorating(_ snapshot:Snapshot,in p:Profile)->Snapshot {
        var snapshot=snapshot
        for i in snapshot.sessions.indices {
            snapshot.sessions[i].artID=groupArt.art(profile:p.id,session:snapshot.sessions[i].id)
        }
        return snapshot
    }
    func phase(_ card:Session)->RunPhase {phase(card,in:profile)}
    func phase(_ card: Session,in p:Profile) -> RunPhase {
        guard card.status == .running else{return card.status}
        guard let live=liveClients[p],!live.app.isTerminated else{return .unknown}
        if let started=live.app.launchDate,let prompt=card.prompt,started.timeIntervalSince(prompt)>2 {return .unknown}
        return .running
    }
    func startWatching() {
        guard defaults != nil, metadataTimer == nil else {return}
        checkMetadataChanges()
        let timer=Timer(timeInterval:0.25,repeats:true) { [weak self] timer in
            guard self != nil else {timer.invalidate();return}
            Task { @MainActor [weak self] in self?.checkMetadataChanges() }
        }
        RunLoop.main.add(timer,forMode:.common)
        metadataTimer=timer
        installWatch()
    }
    private func installWatch() {
        let locations=Dictionary(uniqueKeysWithValues:profiles.map{($0,sourceRoot($0))})
        watch=LogWatch(root:home,locations:locations) { [weak self] ids in
            Task { @MainActor in
                guard let self else {return}
                self.enqueue(Set(self.profiles.filter{ids.contains($0.id)}))
            }
        }
    }
    private func enqueue(_ profiles:Set<Profile>) {
        pending.formUnion(profiles.intersection(self.profiles))
        guard debounce == nil, !busy, !pending.isEmpty else {return}
        debounce=Task { [weak self] in
            try? await Task.sleep(nanoseconds:100_000_000)
            guard let self else {return}
            self.debounce=nil
            self.runPending()
        }
    }
    func jump(_ card: Session, in p: Profile) {
        guard !jumpBusy, profiles.contains(p), let url=SessionJump.nativeURL(card.id) else {return}
        guard snapshots[p]?.sessions.contains(where:{$0.id==card.id})==true else {return}
        jumpBusy=true; actionNotice=nil
        let source=sourceRoot(p)
        let database=source.appendingPathComponent("workbuddy.db")
        Task {
            defer {jumpBusy=false}
            let verified=await Task.detached(priority:.userInitiated) {NativeDeletions.load(database)}.value
            guard profiles.contains(p), sourceRoot(p)==source,
                  snapshots[p]?.sessions.contains(where:{$0.id==card.id})==true else {return}
            guard let verified else {
                enqueue([p])
                actionNotice="暂时无法核对这条会话，请稍后再试。"
                return
            }
            if verified.ids.contains(card.id) {
                enqueue([p])
                return
            }
            guard let target=runtime(p) else {
                actionNotice="找不到 \(p.label) 的可靠运行身份，请先打开该 WorkBuddy 实例。";return
            }
            let pid=target.pid
            let problem=await Task.detached(priority:.userInitiated) { SessionJump.deliver(url,to:pid) }.value
            if let problem { actionNotice=problem; return }
            guard runtime(p)?.pid==pid else {
                actionNotice="目标实例已变化，不能确认跳转。"; return
            }
        }
    }
    func fastFallback() {
        if defaults != nil && watch == nil { enqueue([profile]) }
    }
    func refresh() {
        guard defaults != nil else {return}
        pending.formUnion(profiles)
        runPending()
    }
    private func runPending() {
        guard !busy, !pending.isEmpty else {return}
        let requested=pending
        pending.removeAll()
        busy = true
        let home = self.home
        let version=sourceRevision
        let roots=Dictionary(uniqueKeysWithValues:requested.map{($0,sourceRoot($0))})
        let previous=snapshots
        let readBefore=savedRead
        Task {
            var data = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: requested.map { ($0, History.snapshot(for: $0, at: home,source:roots[$0],
                    cachedSchedules:previous[$0]?.scheduleCache, cachedLogs:previous[$0]?.logCache ?? [:],
                    cachedTitles:previous[$0]?.nativeTitles,priorWorking:previous[$0],priorRead:readBefore[$0.id])) })
            }.value
            guard version==sourceRevision else {
                busy=false
                enqueue(requested)
                return
            }
            var clients:[Profile:SessionJump.Target]=[:]
            for p in profiles {clients[p]=runtime(p)}
            liveClients=clients
            let feeds=Dictionary(uniqueKeysWithValues:data.compactMap { profile,snapshot in snapshot.groupMembership.map{(profile.id,$0)} })
            let oldArt=groupArt
            groupArt.reconcile(feeds,pools:GroupArtCatalog.pools)
            if groupArt != oldArt {storeArt()}
            for p in Array(data.keys) {
                if let snapshot=data[p] {data[p]=decorating(snapshot,in:p)}
            }
            var readChanged=false
            for (p,snapshot) in data {
                guard let verified=snapshot.savedReadUpdate,verified != savedRead[p.id] else{continue}
                savedRead[p.id]=verified
                readChanged=true
            }
            if readChanged,let encoded=try? JSONEncoder().encode(savedRead) {defaults?.set(encoded,forKey:SavedReadProfile.storageKey)}
            snapshots.merge(data){_,new in new}; busy=false; lastRefresh=Date()
            ensureVisibleSelection()
            enqueue([])
            if ProcessInfo.processInfo.environment["BUDDYDESK_LIVE_CHECK"]=="1" {
                let w=NSApplication.shared.windows.first { $0.title=="AgentDesk" && $0.isVisible }
                let counts=profiles.map { p in "\(p.id):\(snapshots[p]?.sessions.count ?? 0)" }.joined(separator:",")
                let open=profiles.filter { runtime($0) != nil }.map(\.id).joined(separator:",")
                let grouped=profiles.map { p in
                    let sessions=snapshots[p]?.sessions ?? []
                    let buckets=Dictionary(grouping:sessions){Bucket.of($0.boardTime,now:Date())}
                    return "\(p.id):\(sessions.filter{$0.schedule != nil}.count)/\(buckets.values.flatMap{BoardEntry.inBucket($0)}.filter{$0.grouped}.count)"
                }.joined(separator:",")
                let phases=profiles.map { p in "\(p.id):\(snapshots[p]?.sessions.filter{$0.status == .running}.count ?? 0)/\(snapshots[p]?.sessions.filter{$0.status == .completed}.count ?? 0)" }.joined(separator:",")
                let renames=profiles.map { p in "\(p.id):\(snapshots[p]?.nativeTitles?.titles.count ?? 0)" }.joined(separator:",")
                print("NATIVE_TITLES \(renames)")
                print("BUDDYDESK_LIVE running/completed=\(phases)")
                print("BUDDYDESK_LIVE version=\(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "unknown") visible=\(w != nil) sessions=\(counts) matchedScheduled/stacks=\(grouped) routedProfiles=\(open)")
                fflush(stdout)
            }
        }
    }
}
@MainActor enum AgentDeskIcon {
    private static let artwork=Bundle.main.url(forResource:"AgentDesk",withExtension:"icns").flatMap(NSImage.init(contentsOf:))
    static func menuGlyph()->NSImage {
        // Small-size sibling of the color icon: a spine, three nodes, three events.
        // A template lets macOS choose the correct foreground for the menu bar.
        let glyph=NSImage(size:NSSize(width:17,height:17),flipped:true) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            func line(_ x:CGFloat,_ y:CGFloat,_ toX:CGFloat,_ toY:CGFloat,_ width:CGFloat) {
                let path=NSBezierPath()
                path.lineWidth=width
                path.lineCapStyle = .round
                path.move(to:NSPoint(x:x,y:y));path.line(to:NSPoint(x:toX,y:toY))
                path.stroke()
            }
            line(4.2,4.2,4.2,12.8,1.15)
            for (y,end) in [(4.2,14.3),(8.5,12.8),(12.8,14.3)] as [(CGFloat,CGFloat)] {
                line(8,y,end,y,1.65)
                NSBezierPath(ovalIn:CGRect(x:3.16,y:y-1.04,width:2.08,height:2.08)).fill()
            }
            return true
        }
        glyph.isTemplate=true
        return glyph
    }
    static func image(size:CGFloat)->NSImage? {
        guard let artwork else{return nil}
        let image=NSImage(size:NSSize(width:size,height:size),flipped:false) { bounds in
            artwork.draw(in:bounds,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,
                         hints:[.interpolation:NSImageInterpolation.high])
            return true
        }
        image.isTemplate=false
        return image
    }
}

struct QuickSettingsCard: View {
    @ObservedObject var vm:DeskModel
    var showSources:(()->Void)?=nil
    @Environment(\.colorScheme) private var systemScheme
    private var theme:ColorScheme {vm.shade == .system ? systemScheme : vm.shade == .dark ? .dark : .light}
    var body:some View {
        VStack(alignment:.leading,spacing:11) {
            VStack(alignment:.leading,spacing:3) {
                Text("快速设置").font(.headline)
                Text("选中即生效，无需保存").font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment:.leading,spacing:5) {
                Text("主题").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Picker("主题",selection:Binding(get:{vm.shade},set:vm.setShade)) {
                    ForEach(Shade.allCases) { option in Text(option.title).tag(option) }
                }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("quick-settings-theme")
            }
            VStack(alignment:.leading,spacing:6) {
                Text("看板显示").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                VStack(alignment:.leading,spacing:4) {
                    Toggle("显示定时任务会话",isOn:Binding(get:{vm.showScheduled},set:vm.setShowScheduled))
                        .toggleStyle(.switch).accessibilityIdentifier("quick-settings-schedules")
                    Text("对所有 WorkBuddy 实例生效，包括单卡与叠卡。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(9).background(Color.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:8))
                Text("只影响看板显示，不会停止任务，也不改变未读统计。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("会话角色动效",isOn:Binding(get:{vm.spriteMotion},set:vm.setSpriteMotion))
                    .toggleStyle(.switch).accessibilityIdentifier("quick-settings-sprite-motion")
                Text("关闭后仍显示静态像素角色，也遵循 macOS「减少动态效果」。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment:.leading,spacing:5) {
                HStack {
                    Text("未读统计").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Text("WorkBuddy · 未读 "+(vm.allKnownUnread().map(String.init) ?? "—"))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-unread-total")
                }
                VStack(alignment:.leading,spacing:4) {
                    Toggle("未读统计包含定时任务",
                           isOn:Binding(get:{vm.countScheduledUnread},set:vm.setCountScheduledUnread))
                        .toggleStyle(.switch).accessibilityIdentifier("count-scheduled-in-unread")
                    Text("对所有实例生效，只改变未读合计，不改变卡片上的已读或未读标记。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(9).background(Color.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:8))
            }
            if let showSources {
                Divider()
                Button(action:showSources) {
                    Label("WorkBuddy 数据目录…",systemImage:"folder")
                }.accessibilityIdentifier("workbuddy-source-settings")
            }
        }.padding(15).frame(width:310,alignment:.leading)
            .background(Theme.hex(theme == .dark ? 0x222B39 : 0xFCFDFF))
            .environment(\.colorScheme,theme)
            .accessibilityElement(children:.contain).accessibilityIdentifier("quick-settings-panel")
    }
}

struct WorkBuddySourceSettings:View {
    @ObservedObject var vm:DeskModel
    @Environment(\.dismiss) private var dismiss
    @State private var reports:[Profile:WorkBuddySource.Status]=[:]
    @State private var notices:[Profile:String]=[:]
    @State private var addNotice:String?
    @State private var renaming:Profile?
    @State private var renameShown=false
    @State private var label=""
    var body:some View {
        VStack(alignment:.leading,spacing:13) {
            VStack(alignment:.leading,spacing:4) {
                Text("WorkBuddy 数据目录").font(.title3.bold())
                Text("自动识别 A、B、C 的默认目录。也可以添加使用其他目录的 WorkBuddy 实例。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Toggle("隐藏未配置的空实例",isOn:Binding(get:{vm.hideUnconfigured},set:{vm.setHideUnconfigured($0)}))
            ScrollView {
                VStack(spacing:0) {
                    ForEach(vm.profiles) { p in
                        if p != vm.profiles.first {Divider().padding(.horizontal,12)}
                        sourceRow(p)
                    }
                }
            }.frame(height:vm.profiles.count>3 ? 320 : 279)
             .background(.background,in:RoundedRectangle(cornerRadius:9))
             .overlay {RoundedRectangle(cornerRadius:9).strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false)}
            if let addNotice {Text(addNotice).font(.caption).foregroundStyle(.secondary)}
            HStack {
                Button("添加实例…"){select(nil)}
                Label("仅在本机读取，不修改 WorkBuddy 文件",systemImage:"lock").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("重新检测"){notices.removeAll();detect();vm.refresh()}
                Button("关闭"){dismiss()}.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(minWidth:550,idealWidth:575).onAppear(perform:detect).onExitCommand{dismiss()}
         .alert("重命名实例",isPresented:$renameShown) {
             TextField("实例名称",text:$label)
             Button("取消",role:.cancel){}
             Button("保存"){if let p=renaming {vm.renameInstance(p,to:label)}}
         }
    }
    private func sourceRow(_ p:Profile)->some View {
        let status=reports[p]
        let path=vm.sourceRoot(p).path
        let home=vm.home.resolvingSymlinksInPath().path
        let display=path.hasPrefix(home+"/") ? "~"+String(path.dropFirst(home.count)) : path
        return HStack(alignment:.top,spacing:14) {
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:8) {
                    Text(p.label).fontWeight(.semibold)
                    Text(vm.locationOverrides[p.id]==nil ? "自动" : "手动").font(.caption2).foregroundStyle(.secondary)
                    if let status {
                        Label(status.title,systemImage:status.symbol).font(.caption)
                            .foregroundStyle(status == .ready ? Color.secondary : Color.primary)
                    }
                }
                Text(display).font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                if let next=notices[p] ?? status?.nextStep {
                    Text(next).font(.caption).foregroundStyle(.primary)
                        .fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("workbuddy-source-feedback-"+p.id)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            VStack(alignment:.trailing,spacing:6) {
                Button("选择目录…"){select(p)}.accessibilityIdentifier("workbuddy-choose-"+p.id)
                Button("重命名…"){renaming=p;label=p.label;renameShown=true}
                if !p.isBuiltIn {
                    Button("移除实例"){vm.removeInstance(p);detect()}
                        .help("只移除 AgentDesk 中的绑定，不删除 WorkBuddy 数据。")
                } else if vm.locationOverrides[p.id] != nil {
                    Button("恢复自动"){finish(vm.setDirectory(nil,for:p),p)}
                        .accessibilityIdentifier("workbuddy-reset-"+p.id)
                }
            }
        }.padding(12).accessibilityIdentifier("workbuddy-location-"+p.id)
    }
    private func select(_ p:Profile?) {
        let panel=NSOpenPanel()
        panel.title=p.map{"选择 \($0.label) 的 WorkBuddy 数据目录"} ?? "添加 WorkBuddy 实例"
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.allowsMultipleSelection=false
        panel.canCreateDirectories=false
        panel.showsHiddenFiles=true
        panel.prompt="选用目录"
        panel.directoryURL=p.map(vm.sourceRoot).flatMap{FileManager.default.fileExists(atPath:$0.path) ? $0 : nil} ?? vm.home
        panel.begin {result in
            if result == .OK,let url=panel.url {
                if let p {finish(vm.setDirectory(url,for:p),p)}
                else {addNotice=vm.addInstance(url);detect()}
            }
        }
    }
    private func detect() {reports=Dictionary(uniqueKeysWithValues:vm.profiles.map{($0,vm.directoryReport($0))})}
    private func finish(_ error:String?,_ p:Profile) {notices[p]=error;detect()}
}

@MainActor private final class SettingsKeyboardState:ObservableObject {
    @Published private(set) var keyboard=false
    private var monitor:Any?
    static func updated(_ prior:Bool,type:NSEvent.EventType,key:UInt16)->Bool {
        switch type {
        case .leftMouseDown,.rightMouseDown,.otherMouseDown:return false
        case .keyDown where key==48:return true
        default:return prior
        }
    }
    func start() {
        guard monitor==nil else{return}
        monitor=NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.leftMouseDown,.rightMouseDown,.otherMouseDown]) { [weak self] event in
            guard let self else{return event}
            let next=Self.updated(self.keyboard,type:event.type,key:event.type == .keyDown ? event.keyCode : 0)
            if self.keyboard != next { self.keyboard=next }
            return event
        }
    }
    func stop() {
        if let monitor {NSEvent.removeMonitor(monitor);self.monitor=nil}
    }
}

struct QuietGearFocus:ViewModifier {
    @ViewBuilder func body(content:Content)->some View {
        if #available(macOS 14.0,*) {content.focusEffectDisabled()}
        else {content}
    }
}

struct DeskView: View {
    @ObservedObject var vm: DeskModel
    @StateObject private var monitor: ConversationMonitor
    init(vm: DeskModel, monitor: ConversationMonitor? = nil) {
        self.vm = vm
        _monitor = StateObject(wrappedValue:monitor ?? ConversationMonitor(home:vm.home,defaults:vm.defaults))
    }
    @Environment(\.colorScheme) private var systemScheme
    @State private var anchor = Date()
    @State private var burst:BurstSelection?
    @State private var showQuickSettings=false
    @State private var hoveredPhase:RunPhase?
    @StateObject private var settingsKeyboard=SettingsKeyboardState()
    @FocusState private var gearFocused:Bool
    @FocusState private var connectionsFocused:Bool
    @State private var timelineScope:TimelineScope = .all
    @State private var timelinePhase:RunPhase?
    @State private var timelineOpen = DeskModel.defaultBuckets
    @State private var showConnections = false
    @State private var choosingArt:ArtChoice?
    @FocusState private var stackFocus:String?
    let timer = Timer.publish(every: 15, on:.main, in:.common).autoconnect()
    let fallbackTimer = Timer.publish(every: 0.35, on:.main, in:.common).autoconnect()
    private var theme: ColorScheme { vm.shade == .system ? systemScheme : vm.shade == .dark ? .dark : .light }
    var body: some View {
        let scoped=timelineItems.filter(timelineScope.matches)
        let hours=TimelineHour.assemble(scoped,now:anchor)
        let filtered=hours.map { hour in
            TimelineHour(id:hour.id,items:hour.items.filter { timelinePhase==nil || $0.phase==timelinePhase })
        }.filter{!$0.items.isEmpty}
        let n=filtered.reduce(0) { $0+$1.items.count }
        let sourceItems=monitor.unifiedRows
        let activeBurst=burst.flatMap{$0.retaining(vm.visibleSessions(vm.snapshots[$0.profile]?.sessions ?? []))}
        return VStack(spacing:0) {
            heading
            Divider()
            toolbar(scoped,shown:n)
            Divider()
            if let notice=vm.actionNotice ?? monitor.message {
                HStack {
                    Image(systemName:"link").foregroundStyle(.secondary)
                    Text(notice).font(.system(size:12))
                    Spacer()
                    Button {vm.actionNotice=nil;monitor.message=nil} label:{Image(systemName:"xmark")}
                        .buttonStyle(.plain).help("关闭提示")
                }.padding(.horizontal,Theme.margin).padding(.vertical,7)
                Divider()
            }
            board(all:hours,visible:filtered)
            Divider()
            HStack(spacing:8) {
                Image(systemName:"internaldrive")
                Text("统一时间看板 · 每小时一行，向右查看同小时的更多会话")
                    .lineLimit(1).help("以当前时间为起点，每个非空小时一行。点击卡片按来源和实例定位。")
                Spacer()
                if let d=vm.lastRefresh {Text("更新 "+BoardTimestamp.short(d))}
            }.font(.system(size:11)).foregroundStyle(.secondary)
                .padding(.horizontal,Theme.margin).frame(height:26)
        }
        .allowsHitTesting(activeBurst == nil).accessibilityHidden(activeBurst != nil)
        .overlay {
            if let burst=activeBurst {
                BurstView(selection:burst,phase:{vm.phase($0,in:burst.profile)},close:{closeBurst()},open:{ run in
                    closeBurst(); vm.jump(run,in:burst.profile)
                },chooseArt:{chooseIcon($0,in:burst.profile)}).id(burst.id).zIndex(1)
            }
        }
        .overlayPreferenceValue(PhaseHelpAnchors.self) { positions in
            if activeBurst==nil, !vm.showSourceSettings, choosingArt==nil, !showQuickSettings, !showConnections,
               let phase=hoveredPhase,let position=positions[phase] {
                GeometryReader { geometry in
                    let anchor=geometry[position]
                    let width=min(245,max(140,geometry.size.width-24))
                    let x=min(max(anchor.midX-width/2,12),geometry.size.width-width-12)
                    VStack(alignment:.leading,spacing:5) {
                        Label(phase.title,systemImage:phase.icon)
                            .font(.system(size:12,weight:.semibold)).foregroundStyle(phase.tint(theme))
                        Text(phase.meaning).font(.system(size:12))
                            .foregroundStyle(.primary).fixedSize(horizontal:false,vertical:true)
                    }.padding(10).frame(width:width,alignment:.leading)
                     .background(Theme.hex(theme == .dark ? 0x253244 : 0xFCFDFF),in:RoundedRectangle(cornerRadius:9))
                     .overlay {RoundedRectangle(cornerRadius:9).strokeBorder(Color.primary.opacity(0.17))}
                     .shadow(color:.black.opacity(theme == .dark ? 0.30 : 0.15),radius:8,y:3)
                     .offset(x:x,y:anchor.maxY+5)
                     .accessibilityIdentifier("phase-hover-explanation")
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .sheet(isPresented:$vm.showSourceSettings) {WorkBuddySourceSettings(vm:vm)}
        .sheet(isPresented:$monitor.showChatGPTBookmarks) {ChatGPTBookmarkSheet(monitor:monitor)}
        .onChange(of:monitor.showChatGPTBookmarks) { if $0 {showConnections=false} }
        .onChange(of:vm.showSourceSettings) { if $0 {showQuickSettings=false} }
        .sheet(item:$choosingArt) { choice in
            GroupArtPicker(choice:choice) { id in
                if !vm.applyArt(id,choice:choice) {vm.actionNotice="会话已移动、删除或暂时无法核对分组，请刷新后重新选择。"}
                choosingArt=nil
            }
        }
        .coordinateSpace(name:"BuddyDeskBoard")
        .onChange(of:timelineScope) { _ in
            burst=nil;hoveredPhase=nil;vm.actionNotice=nil;monitor.message=nil
        }
        .onChange(of:vm.visibleProfiles.map(\.id)) { ids in
            if case .workBuddyInstance(let selected)=timelineScope,!ids.contains(selected) {timelineScope = .all}
        }
        .onChange(of:activeBurst == nil) { closed in
            if closed {burst=nil}
        }
        .frame(minWidth: 640,minHeight: 420)
        .background(Theme.hex(theme == .dark ? 0x12161C : 0xF7F8FA))
        .environment(\.colorScheme,theme)
        .environment(\.taskSpriteMotionEnabled,vm.spriteMotion)
        .onAppear { settingsKeyboard.start(); vm.startWatching(); vm.refresh(); monitor.restoreConfiguredBridges(); monitor.loadChatGPTBookmarks(); monitor.refresh(); monitor.refreshLocalClientPresence() }
        .onChange(of:sourceItems) { _ in anchor=Date() }
        .onDisappear {settingsKeyboard.stop()}
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
            monitor.closeBridgeSockets()
        }
        .onReceive(timer) { anchor=$0; vm.refresh() }
        .onReceive(fallbackTimer) { date in
            vm.fastFallback();monitor.refresh()
            if sourceItems.contains(where: {
                $0.recordedPhase != .unknown && !$0.phaseIsHistorical && $0.phase(at:anchor) != $0.phase(at:date)
            }) {anchor=date}
        }
    }
    private func chooseIcon(_ card:Session,in p:Profile) {
        if let choice=vm.artChoice(card,in:p) {choosingArt=choice}
        else {vm.actionNotice="暂时无法核对该会话的分组，还不能更换图标。"}
    }
    private func closeBurst() {
        guard let opened=burst else { return }
        burst=nil
        stackFocus="\(opened.hour ?? opened.bucket.rawValue):\(opened.profile.id):\(opened.entry.id)"
    }
    private var timelineItems:[TimelineItem] {
        let native=vm.visibleProfiles.flatMap { profile in
            vm.visibleSessions(vm.snapshots[profile]?.sessions ?? []).map { session in
                TimelineItem.workBuddy(profile,session,vm.phase(session,in:profile))
            }
        }
        return native+monitor.unifiedRows.map { TimelineItem.other($0,$0.phase(at:anchor)) }
    }

    private var connectionsNote:String {
        [ConversationSource.chatGPT,.dot].map { source in
            source == .chatGPT ? "ChatGPT Work "+monitor.chatGPTWorkBadge : source.rawValue+" "+monitor.status(source).badge(for:source)
        }.joined(separator:" · ")
    }

    private var heading:some View {
        HStack(spacing:12) {
            HStack(spacing:6) {
                if let icon=AgentDeskIcon.image(size:18) {
                    Image(nsImage:icon).resizable().frame(width:18,height:18).accessibilityHidden(true)
                }
                Text("AgentDesk").font(.system(size:12,weight:.semibold))
            }.fixedSize()
            Divider().frame(height:17)
            Picker("来源范围",selection:$timelineScope) {
                Text("全部来源").tag(TimelineScope.all)
                Text("全部 WorkBuddy").tag(TimelineScope.product(.workBuddy))
                if !vm.visibleProfiles.isEmpty {
                    Section("WorkBuddy 实例") {
                        ForEach(vm.visibleProfiles) { profile in
                            Text("WorkBuddy · "+profile.label).tag(TimelineScope.workBuddyInstance(profile.id))
                        }
                    }
                }
                ForEach(ConversationSource.gptSources) { source in
                    Text(source.rawValue).tag(TimelineScope.product(source))
                }
            }.labelsHidden().frame(maxWidth:185).fixedSize()
                .accessibilityIdentifier("timeline-scope")
                .help("按来源或已识别的 WorkBuddy 实例过滤；不会切换应用或账号")
            Spacer(minLength:0)
            Button { showConnections.toggle() } label:{
                HStack(spacing:5) {
                    Image(systemName:"point.3.connected.trianglepath.dotted").foregroundStyle(.secondary)
                    Text(connectionsNote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    Image(systemName:"chevron.down").font(.system(size:8,weight:.semibold)).foregroundStyle(.secondary)
                }.padding(.horizontal,6).frame(height:25).contentShape(Rectangle())
            }.buttonStyle(.plain).focused($connectionsFocused)
                .modifier(TimelineKeyboardOutline(keyboard:settingsKeyboard.keyboard,focused:connectionsFocused))
                .accessibilityIdentifier("timeline-connections")
                .accessibilityLabel("数据来源，"+connectionsNote)
                .help("查看 Codex、ChatGPT、Dot 连接状态和本机推送设置")
                .popover(isPresented:$showConnections,arrowEdge:.bottom) {
                    TimelineConnections(read:monitor,workBuddyCount:vm.visibleProfiles.count)
                }
            Button { showQuickSettings.toggle() } label:{
                Image(systemName:"gearshape").font(.system(size:14,weight:.medium))
                    .frame(width:29,height:25).contentShape(Rectangle())
            }.buttonStyle(.plain).focused($gearFocused)
                .modifier(TimelineKeyboardOutline(keyboard:settingsKeyboard.keyboard,focused:gearFocused))
                .help("快速设置").accessibilityLabel("快速设置").accessibilityIdentifier("window-quick-settings")
                .popover(isPresented:$showQuickSettings,arrowEdge:.bottom) {
                    QuickSettingsCard(vm:vm,showSources:{
                        showQuickSettings=false; vm.showSourceSettings=true
                    })
                }
        }.font(.system(size:12)).padding(.horizontal,Theme.margin).frame(height:35)
    }

    private func toolbar(_ items:[TimelineItem],shown:Int)->some View {
        let counts=items.reduce(into:[RunPhase:Int]()) {$0[$1.phase,default:0]+=1}
        return HStack(spacing:10) {
            StatusLegend(counts:counts,selected:timelinePhase,active:!items.isEmpty,hovered:$hoveredPhase) {
                timelinePhase=$0
            }
            Text(items.count==shown ? "共 \(shown)" : "匹配 \(shown) / \(items.count)")
                .monospacedDigit().foregroundStyle(.secondary).fixedSize()
                .accessibilityIdentifier("timeline-session-count")
            Divider().frame(height:17)
            HStack(spacing:6) {
                Button("默认展开") { timelineOpen=DeskModel.defaultBuckets }
                    .help("展开最近 1、3、5、12 小时，折叠其余时段")
                    .accessibilityIdentifier("board-expand-default")
                Button("全部展开") { timelineOpen=Set(Bucket.allCases) }.accessibilityIdentifier("board-expand-all")
                Button("全部折叠") { timelineOpen=[] }.accessibilityIdentifier("board-collapse-all")
            }.fixedSize()
        }.font(.system(size:12)).padding(.horizontal,Theme.margin).padding(.vertical,6)
    }

    private func board(all:[TimelineHour],visible:[TimelineHour])->some View {
        let counts=all.reduce(into:[Bucket:Int]()) { $0[$1.range,default:0]+=$1.items.count }
        let filtered=Dictionary(grouping:visible,by:\.range)
        return ScrollView {
            LazyVStack(alignment:.leading,spacing:10) {
                if all.isEmpty {
                    VStack(alignment:.leading,spacing:7) {
                        Label("当前范围没有会话",systemImage:"tray").font(.headline)
                        if vm.visibleProfiles.isEmpty {
                            Button("设置 WorkBuddy 数据目录…"){vm.showSourceSettings=true}
                        }
                        Text("可切回全部来源，或查看右上角的数据连接状态。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal,Theme.margin).padding(.vertical,18)
                }
                ForEach(Bucket.allCases.filter{counts[$0] != nil},id:\.rawValue) { bucket in
                    let hours=filtered[bucket] ?? []
                    let shown=hours.reduce(0){$0+$1.items.count}
                    let total=counts[bucket] ?? 0
                    let expanded=timelineOpen.contains(bucket)
                    VStack(alignment:.leading,spacing:6) {
                        Button {
                            if expanded {timelineOpen.remove(bucket)}else{timelineOpen.insert(bucket)}
                        } label:{
                            HStack(spacing:8) {
                                Image(systemName:expanded ? "chevron.down" : "chevron.right").frame(width:10)
                                Text(bucket.label).font(.system(size:14,weight:.semibold))
                                Text(bucket.range).foregroundStyle(.secondary)
                                Text(shown==total ? "\(total) 条" : "\(shown) / \(total) 条")
                                    .monospacedDigit().foregroundStyle(.secondary)
                                Spacer()
                            }.font(.system(size:11)).frame(minHeight:29).contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(.horizontal,Theme.margin)
                        if expanded {
                            if hours.isEmpty {
                                Text("该时段没有匹配状态的会话").font(.caption).foregroundStyle(.secondary)
                                    .padding(.horizontal,Theme.margin).padding(.bottom,5)
                            }
                            ForEach(hours) { hour in hourRow(hour) }
                        }
                        Divider().padding(.horizontal,Theme.margin)
                    }.accessibilityIdentifier("timeline-range-\(bucket.rawValue)")
                }
            }.padding(.vertical,9)
        }.accessibilityIdentifier("unified-timeline")
    }

    private func hourRow(_ hour:TimelineHour)->some View {
        let candidates=hour.cards
        return VStack(alignment:.leading,spacing:6) {
            HStack(spacing:7) {
                Image(systemName:"clock").accessibilityHidden(true)
                Text(hour.title)
                Text("· \(hour.items.count) 条").monospacedDigit().foregroundStyle(.tertiary)
                Spacer()
            }.font(.system(size:11,weight:.medium)).foregroundStyle(.secondary)
                .padding(.horizontal,Theme.margin)
            ScrollView(.horizontal,showsIndicators:true) {
                LazyHStack(alignment:.top,spacing:Theme.spacing) {
                    ForEach(candidates) { item in
                        timelineCard(item,hour:hour).frame(width:Theme.cardMax,height:105)
                    }
                }.padding(.horizontal,Theme.margin).padding(.bottom,7)
            }.frame(height:115)
        }.accessibilityIdentifier("timeline-hour-\(hour.id)")
    }

    @ViewBuilder private func timelineCard(_ item:TimelineCard,hour:TimelineHour)->some View {
        switch item {
        case let .native(profile,card,state):
            ActionSessionCard(card:card,phase:state,jumpDisabled:vm.jumpBusy,
                provenance:"WorkBuddy · "+profile.label,jumpHelp:"在 \(profile.label) 的 WorkBuddy 打开：\(card.title)",
                open:{vm.jump(card,in:profile)},chooseArt:{chooseIcon(card,in:profile)})
                .accessibilityIdentifier("timeline-workbuddy-card-"+profile.id)
        case let .scheduled(profile,entry):
            GeometryReader { geometry in
                Button {
                    burst=BurstSelection(entry:entry,origin:geometry.frame(in:.named("BuddyDeskBoard")),
                        profile:profile,bucket:hour.range,hour:hour.id)
                } label:{StackCard(entry:entry,provenance:"WorkBuddy · "+profile.label)}
                    .buttonStyle(.plain).focusable()
                    .focused($stackFocus,equals:"\(hour.id):\(profile.id):\(entry.id)")
                    .accessibilityLabel("WorkBuddy，\(profile.label)，\(entry.title)，\(entry.runs.count) 次定时运行")
                    .accessibilityIdentifier("schedule-stack").help("展开这小时、这个实例的定时运行")
            }
        case let .other(row,state):
            let card=MonitoredCard(row:row,phase:state)
            if row.destination != nil {
                Button { monitor.open(row) } label:{card}
                    .buttonStyle(.plain).help("在 \(row.source.rawValue) 打开：\(row.title)")
                    .accessibilityIdentifier("timeline-"+row.source.id+"-card")
                    .contextMenu {
                        if row.pinnedPrivateLink {
                            Button("从看板移除链接",role:.destructive) {monitor.message=monitor.removeChatGPTBookmark(row.id)}
                        }
                    }
            } else {
                card.help("此来源没有核实的直接会话链接。")
                    .accessibilityIdentifier("timeline-"+row.source.id+"-card")
            }
        }
    }
}

@MainActor enum TaskSprite {
    struct Manifest:Decodable {
        struct Animation:Decodable {
            let sheet:String
            let frameCount:Int
            let durationsMs:[Int]
            let holdFrame:Int
            let loop:Bool
        }
        let schemaVersion:Int
        let states:[String:Animation]
        let variants:[String:Animation]?
    }
    struct Clip {
        let frames:[CGImage]
        let times:[TimeInterval]
        let hold:Int
        let loop:Bool
        var duration:TimeInterval { times.reduce(0,+) }
        func frame(elapsed:TimeInterval)->Int {
            let total=duration
            guard total>0 else{return hold}
            let t=max(0,elapsed)
            if !loop && t>=total {return hold}
            var position=loop ? t.truncatingRemainder(dividingBy:total) : t
            for (i,seconds) in times.enumerated() {
                if position<seconds {return i}
                position-=seconds
            }
            return hold
        }
    }
    private static var manifests:[String:Manifest]=[:]
    private static var missing=Set<String>()
    private static var cache:[String:Clip]=[:]
    private static func root(_ id:String)->URL? {
        guard GroupArtCatalog.validID(id),let base=Bundle.main.resourceURL else{return nil}
        return base.appendingPathComponent(id==GroupArtAllocator.fallback ? "PixelTrial/office-person" : "PixelCharacters/characters/"+id,isDirectory:true)
    }
    private static func load(_ id:String,_ phase:RunPhase,completedUnread:Bool=false)->Clip? {
        let key=id+"|"+phase.rawValue+(completedUnread ? "|unread" : "")
        if let value=cache[key]{return value}
        guard !missing.contains(key),let directory=root(id) else{return nil}
        if manifests[id]==nil,let bytes=try? Data(contentsOf:directory.appendingPathComponent("manifest.json")),
           let manifest=try? JSONDecoder().decode(Manifest.self,from:bytes),manifest.schemaVersion==1 {manifests[id]=manifest}
        let definition=completedUnread ? manifests[id]?.variants?["completedUnread"] : manifests[id]?.states[phase.rawValue]
        let file=completedUnread ? "completed-unread.png" : phase.rawValue+".png"
        guard let a=definition,a.sheet==file,
              (2...16).contains(a.frameCount),a.durationsMs.count==a.frameCount,
              a.durationsMs.allSatisfy({(40...2000).contains($0)}),
              (0..<a.frameCount).contains(a.holdFrame),a.loop==(phase == .running),
              let source=CGImageSourceCreateWithURL(directory.appendingPathComponent(a.sheet) as CFURL,nil),
              let image=CGImageSourceCreateImageAtIndex(source,0,nil),
              image.width==44*a.frameCount,image.height==38 else{missing.insert(key);return nil}
        let images=(0..<a.frameCount).compactMap {image.cropping(to:CGRect(x:44*$0,y:0,width:44,height:38))}
        guard images.count==a.frameCount else{missing.insert(key);return nil}
        let clip=Clip(frames:images,times:a.durationsMs.map{Double($0)/1000},hold:a.holdFrame,loop:a.loop)
        if cache.count>=192,let old=cache.keys.first {cache.removeValue(forKey:old)}
        cache[key]=clip
        return clip
    }
    nonisolated static func usesCompletedUnread(_ phase:RunPhase,_ marker:ReadMark)->Bool {
        phase == .completed && marker == .unread
    }
    static func clip(_ id:String,_ phase:RunPhase,completedUnread:Bool=false)->Clip? {
        if completedUnread && phase == .completed,let variant=load(id,phase,completedUnread:true){return variant}
        return load(id,phase) ?? (id==GroupArtAllocator.fallback ? nil : load(GroupArtAllocator.fallback,phase))
    }
    nonisolated static func windowCanAnimate(ordered:Bool,minimized:Bool,appHidden:Bool,
                                              occlusionVisible:Bool,foregroundKeyOnScreen:Bool)->Bool {
        ordered && !minimized && !appHidden && (occlusionVisible || foregroundKeyOnScreen)
    }
    nonisolated static func playbackAllowed(continuous:Bool,motionEnabled:Bool,appActive:Bool,
                                            keyWindow:Bool,windowVisible:Bool,cardVisible:Bool)->Bool {
        motionEnabled && windowVisible && cardVisible && (continuous || (appActive && keyWindow))
    }
    enum CompletedPose:Equatable {case standard,unread,unverified}
    nonisolated static func completionPose(_ phase:RunPhase,_ read:ReadMark)->CompletedPose {
        guard phase == .completed else{return .standard}
        switch read {
        case .unread:return .unread
        case .seen:return .standard
        case .unverified:return .unverified
        }
    }
    static func cardClip(_ id:String,_ phase:RunPhase,read:ReadMark)->Clip? {
        switch completionPose(phase,read) {
        case .standard:return clip(id,phase)
        case .unread:return clip(id,phase,completedUnread:true)
        case .unverified:return neutralCompletion(id)
        }
    }
    private static func neutralCompletion(_ id:String)->Clip? {
        let key=id+"|completed-unverified"
        if let result=cache[key]{return result}
        // The first idle frame has no reading symbol. Use the existing artwork
        // for a one-shot nod without inventing a read/open state.
        guard let base=clip(id,.unknown)?.frames.first else{return nil}
        func lifted(_ px:Int)->CGImage {
            guard px != 0,
                  let context=CGContext(data:nil,width:44,height:38,bitsPerComponent:8,bytesPerRow:0,
                      space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
            else{return base}
            context.interpolationQuality = .none
            context.draw(base,in:CGRect(x:0,y:px,width:44,height:38))
            return context.makeImage() ?? base
        }
        let result=Clip(frames:[base,lifted(1),lifted(2),lifted(1),base],
                        times:[0.10,0.11,0.14,0.11,0.17],hold:4,loop:false)
        if cache.count>=192,let old=cache.keys.first{cache.removeValue(forKey:old)}
        cache[key]=result
        return result
    }
    static func hasUnreadCompletion(_ id:String)->Bool {
        guard let a=load(id,.completed,completedUnread:true) else{return false}
        return !a.loop && a.frames.count==4 && a.hold==3
    }
    static func hasAllStates(_ id:String)->Bool {
        RunPhase.allCases.allSatisfy{load(id,$0) != nil} && hasSideRun(id) && hasUnreadCompletion(id)
    }
    static func hasSideRun(_ id:String)->Bool {
        guard let clip=load(id,.running),clip.loop,clip.frames.count==4 else{return false}
        return clip.times.allSatisfy{abs($0-0.150)<0.0001}
    }
    static var library:[RunPhase:Clip] {
        Dictionary(uniqueKeysWithValues:RunPhase.allCases.compactMap {p in load(GroupArtAllocator.fallback,p).map{(p,$0)}})
    }
}

@MainActor final class TaskSpriteClock:NSObject {
    static let shared=TaskSpriteClock()
    private let views=NSHashTable<TaskSpriteView>.weakObjects()
    private var timer:Timer?
    private var observations:[NSObjectProtocol]=[]
    private var runningObservers=false
    var tickPendingForFixture:Bool {timer != nil}

    private func observeVisibleChanges() {
        guard !runningObservers else{return}
        runningObservers=true
        let names:[Notification.Name]=[
            NSWindow.didChangeOcclusionStateNotification,NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,NSWindow.didResizeNotification,
            NSApplication.didHideNotification,NSApplication.didUnhideNotification,
            NSApplication.didBecomeActiveNotification,NSApplication.didResignActiveNotification,
            NSView.boundsDidChangeNotification
        ]
        for name in names {
            observations.append(NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main) { [weak self] event in
                if name==NSView.boundsDidChangeNotification && !(event.object is NSClipView) {return}
                Task { @MainActor in self?.wakeIfVisible() }
            })
        }
        observations.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,object:nil,queue:.main
        ) { [weak self] _ in Task { @MainActor in self?.wakeIfVisible() } })
    }
    func synchronize(_ view:TaskSpriteView) {
        if view.window != nil && view.wantsTicks {views.add(view)} else {views.remove(view)}
        if !views.allObjects.isEmpty {observeVisibleChanges()}
        if views.allObjects.isEmpty {stop()}
        else {wakeIfVisible()}
    }
    private func wakeIfVisible() {
        guard timer==nil,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              views.allObjects.contains(where:{$0.readyToAnimate}) else{return}
        let clock=Timer(timeInterval:0.070,target:self,selector:#selector(tick),userInfo:nil,repeats:true)
        clock.tolerance=0.012
        RunLoop.main.add(clock,forMode:.common)
        timer=clock
    }
    private func stop(){timer?.invalidate();timer=nil}
    @objc private func tick() {
        let enabled = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let now=ProcessInfo.processInfo.systemUptime
        var hasLiveAnimation=false
        for view in views.allObjects {
            let draws=view.update(at:now,globallyActive:enabled)
            hasLiveAnimation = hasLiveAnimation || draws
            if !view.wantsTicks {views.remove(view)}
        }
        // Keep participants weakly registered so scrolling or reopening the
        // board can wake them, but don't poll continually while off screen.
        if !hasLiveAnimation {stop()}
    }
}

@MainActor final class TaskSpriteView:NSView {
    private var phase:RunPhase?
    private var character=GroupArtAllocator.fallback
    private var pose:TaskSprite.CompletedPose = .standard
    private var motionEnabled=true
    private var currentClip:TaskSprite.Clip?
    private var began:TimeInterval?
    private var shown=0
    private var hoverPreview=false
    func setMotionEnabled(_ enabled:Bool) {
        guard enabled != motionEnabled else{return}
        motionEnabled=enabled
        if let clip=currentClip {
            began=nil;shown=clip.hold
            if enabled && hoverPreview && !clip.loop && canPlay(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,continuous:false) {
                began=ProcessInfo.processInfo.systemUptime;shown=0
            }
            needsDisplay=true
        }
        TaskSpriteClock.shared.synchronize(self)
    }
    var fixtureObservation:(phase:RunPhase?,frame:Int,visible:Bool,clip:Bool) {
        (phase,shown,readyToAnimate,currentClip != nil)
    }
    func setHoverPreview(_ enabled:Bool) {
        guard enabled != hoverPreview else{return}
        hoverPreview=enabled
        guard let clip=currentClip,!clip.loop else{return}
        if enabled && canPlay(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,continuous:false) {
            began=ProcessInfo.processInfo.systemUptime
            shown=0
        } else if !enabled {
            began=nil
            shown=clip.hold
        }
        needsDisplay=true
        TaskSpriteClock.shared.synchronize(self)
    }
    var wantsTicks:Bool {
        guard motionEnabled,let clip=currentClip else{return false}
        return clip.loop || began != nil
    }
    var readyToAnimate:Bool {
        guard wantsTicks,let clip=currentClip else{return false}
        return canPlay(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,continuous:clip.loop)
    }
    private func canPlay(_ systemMotionAllowed:Bool,continuous:Bool)->Bool {
        guard motionEnabled,systemMotionAllowed,let window else{return false}
        let app=NSApplication.shared
        let unoccluded=window.occlusionState.contains(.visible)
        // Some desktops temporarily omit .visible even for their key window.
        // The fallback is only for a proved foreground, on-screen app window;
        // occluded background, hidden, and minimized windows still do not tick.
        let focusedOnScreen = !unoccluded && app.isActive && window.isKeyWindow && window.isOnActiveSpace
            && (window.screen?.frame.intersects(window.frame) == true)
        let windowVisible=TaskSprite.windowCanAnimate(ordered:window.isVisible,minimized:window.isMiniaturized,
            appHidden:app.isHidden,occlusionVisible:unoccluded,foregroundKeyOnScreen:focusedOnScreen)
        var cardVisible=windowVisible && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
        if cardVisible,let scroll=enclosingScrollView,let doc=scroll.documentView {
            cardVisible=scroll.documentVisibleRect.intersects(doc.convert(bounds,from:self))
        }
        return TaskSprite.playbackAllowed(continuous:continuous,motionEnabled:motionEnabled && systemMotionAllowed,
            appActive:app.isActive,keyWindow:window.isKeyWindow,windowVisible:windowVisible,cardVisible:cardVisible)
    }
    func configure(_ next:RunPhase,character id:String,readMark:ReadMark) {
        let nextPose=TaskSprite.completionPose(next,readMark)
        guard phase != next || character != id || pose != nextPose else{return}
        let changed=phase != nil
        phase=next
        character=id
        pose=nextPose
        currentClip=TaskSprite.cardClip(id,next,read:readMark)
        began=nil
        if let clip=currentClip {
            shown=clip.hold
            if changed && !clip.loop && canPlay(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,continuous:false) {
                began=ProcessInfo.processInfo.systemUptime
                shown=0
            }
        }
        needsDisplay=true
        TaskSpriteClock.shared.synchronize(self)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window==nil {began=nil;if let clip=currentClip{shown=clip.hold};needsDisplay=true}
        else {
            var parent=superview
            while let ancestor=parent {
                if let viewport=ancestor as? NSClipView {viewport.postsBoundsChangedNotifications=true}
                parent=ancestor.superview
            }
        }
        TaskSpriteClock.shared.synchronize(self)
    }
    func update(at now:TimeInterval,globallyActive:Bool)->Bool {
        guard phase != nil,let clip=currentClip else{return false}
        let next:Int
        let visible=canPlay(globallyActive,continuous:clip.loop)
        if visible {
            if clip.loop && began==nil {began=now}
            if let began {
                let elapsed=max(0,now-began)
                next=clip.frame(elapsed:elapsed)
                if !clip.loop && elapsed>=clip.duration {self.began=nil}
            } else {next=clip.hold}
        } else {
            began=nil
            next=clip.hold
        }
        if shown != next {shown=next;needsDisplay=true}
        return visible && wantsTicks
    }
    override func hitTest(_ point:NSPoint)->NSView? {nil}
    override func draw(_ dirtyRect:NSRect) {
        guard let clip=currentClip,clip.frames.indices.contains(shown),
              let context=NSGraphicsContext.current?.cgContext else{return}
        context.interpolationQuality = .none
        context.draw(clip.frames[shown],in:bounds)
    }
}

private struct TaskSpriteMotionKey:EnvironmentKey {static let defaultValue=true}
extension EnvironmentValues {
    var taskSpriteMotionEnabled:Bool {
        get{self[TaskSpriteMotionKey.self]}
        set{self[TaskSpriteMotionKey.self]=newValue}
    }
}
struct TaskSpriteBadge:NSViewRepresentable {
    @Environment(\.taskSpriteMotionEnabled) private var motionEnabled
    let phase:RunPhase
    let character:String
    let readMark:ReadMark
    var hoverPreview=false
    func makeNSView(context:Context)->TaskSpriteView {
        let view=TaskSpriteView()
        view.setMotionEnabled(motionEnabled)
        view.configure(phase,character:character,readMark:readMark)
        return view
    }
    func updateNSView(_ view:TaskSpriteView,context:Context) {
        view.setMotionEnabled(motionEnabled)
        view.configure(phase,character:character,readMark:readMark)
        view.setHoverPreview(hoverPreview)
    }
}


struct ArtAnchor:PreferenceKey {
    static var defaultValue:Anchor<CGRect>?=nil
    static func reduce(value:inout Anchor<CGRect>?,nextValue:()->Anchor<CGRect>?) {value=nextValue() ?? value}
}
@MainActor final class ArtClickDispatcher {
    private var pending:Task<Void,Never>?
    var single:(()->Void)?
    var double:(()->Void)?
    func receive(_ count:Int,interval:TimeInterval) {
        if count==2 {
            cancel()
            double?()
        } else if count==1 {
            cancel()
            pending=Task { [weak self] in
                do {try await Task.sleep(nanoseconds:UInt64(max(0,interval)*1_000_000_000))}
                catch {return}
                guard let self,!Task.isCancelled else{return}
                self.pending=nil
                self.single?()
            }
        }
    }
    func cancel(){pending?.cancel();pending=nil}
}
@MainActor final class ArtClickTarget:NSView {
    let dispatcher=ArtClickDispatcher()
    override var acceptsFirstResponder:Bool {true}
    override func mouseDown(with event:NSEvent) {
        dispatcher.receive(event.clickCount,interval:NSEvent.doubleClickInterval+0.03)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window==nil {dispatcher.cancel()}
    }
    override func keyDown(with event:NSEvent) {
        if [36,49,76].contains(Int(event.keyCode)) {dispatcher.cancel();dispatcher.double?()}
        else {super.keyDown(with:event)}
    }
    override func accessibilityPerformPress()->Bool {
        dispatcher.cancel()
        dispatcher.double?()
        return dispatcher.double != nil
    }
}
struct ArtClickArea:NSViewRepresentable {
    let open:()->Void
    let activate:()->Void
    func makeNSView(context:Context)->ArtClickTarget {
        let hit=ArtClickTarget()
        hit.setAccessibilityElement(true)
        hit.setAccessibilityRole(.button)
        hit.setAccessibilityLabel("更换角色")
        hit.setAccessibilityIdentifier("choose-session-art")
        hit.setAccessibilityHelp("悬停预览；单击打开 WorkBuddy，双击更换角色")
        updateNSView(hit,context:context)
        return hit
    }
    func updateNSView(_ view:ArtClickTarget,context:Context) {
        view.dispatcher.single=open
        view.dispatcher.double=activate
    }
}
struct ArtSpriteButton:View {
    let card:Session
    let phase:RunPhase
    let open:()->Void
    let choose:()->Void
    @State private var hovered=false
    var body:some View {
        TaskSpriteBadge(phase:phase,character:card.artID,readMark:card.readMark,hoverPreview:hovered)
            .frame(width:44,height:38)
            .background(hovered ? Color.primary.opacity(0.08) : .clear,in:RoundedRectangle(cornerRadius:6))
            .overlay {ArtClickArea(open:open,activate:choose)}
            .onHover{hovered=$0}
            .help("单击打开 WorkBuddy，双击更换角色")
    }
}
struct ActionSessionCard:View {
    let card:Session
    let phase:RunPhase
    var wide=false
    var jumpDisabled=false
    var provenance:String?=nil
    let jumpHelp:String
    let open:()->Void
    var chooseArt:(()->Void)?=nil
    var body:some View {
        Button(action:open) {
            SessionCard(card:card,phase:phase,wide:wide,reserveArt:chooseArt != nil,provenance:provenance)
        }.buttonStyle(.plain).disabled(jumpDisabled).help(jumpHelp)
            .overlayPreferenceValue(ArtAnchor.self) { anchor in
                if let anchor,let chooseArt {
                    GeometryReader { proxy in
                        let frame=proxy[anchor]
                        ArtSpriteButton(card:card,phase:phase,open:{if !jumpDisabled {open()}},choose:chooseArt)
                            .position(x:frame.midX,y:frame.midY)
                    }
                }
            }
    }
}
struct GroupArtPicker:View {
    let choice:ArtChoice
    let apply:(String)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected:String=""
    @State private var search=""
    @State private var category="全部"
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("选择会话角色").font(.title3.bold())
            Text(choice.group == nil ? "这条会话未分组，只更新它自己的角色。" : "选定后，同一分组的会话会同步换角色，各自保留状态动作。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Picker("类别",selection:$category) {
                    ForEach(["全部"]+GroupArtCatalog.order,id:\.self) {Text($0).tag($0)}
                }.pickerStyle(.segmented).labelsHidden()
                TextField("按名称搜索",text:$search).frame(width:125)
            }
            ScrollView {
                let needle=search.trimmingCharacters(in:.whitespacesAndNewlines)
                let options=GroupArtCatalog.entries.filter {
                    (category=="全部" || $0.category==category) && $0.matches(needle)
                }
                if options.isEmpty {Text("没有匹配的角色").foregroundStyle(.secondary).padding(24)}
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:7),count:6),spacing:7) {
                    ForEach(options) { entry in
                        Button {selected=entry.id} label:{
                            VStack(spacing:2) {
                                TaskSpriteBadge(phase:.completed,character:entry.id,readMark:.seen)
                                    .frame(width:44,height:38).allowsHitTesting(false)
                                Text(entry.displayName).font(.caption).lineLimit(1)
                            }.frame(maxWidth:.infinity).padding(.vertical,5).contentShape(Rectangle())
                            .background((selected==entry.id ? Color.accentColor : Color.primary).opacity(selected==entry.id ? 0.15 : 0.05),
                                        in:RoundedRectangle(cornerRadius:7))
                        }.buttonStyle(.plain)
                         .accessibilityIdentifier("art-option-"+entry.id)
                    }
                }
            }.frame(height:264)
            HStack {
                Spacer()
                Button("取消"){dismiss()}.keyboardShortcut(.cancelAction)
                Button("应用图标"){apply(selected)}.keyboardShortcut(.defaultAction)
            }
        }.padding(19).frame(width:550).onAppear{selected=choice.current}
    }
}

@MainActor enum BoardTimestamp {
    private static func formatter(_ format:String)->DateFormatter {
        let f=DateFormatter()
        f.locale=Locale(identifier:"en_US_POSIX")
        f.calendar=Calendar(identifier:.gregorian)
        f.timeZone = .autoupdatingCurrent
        f.dateFormat=format
        return f
    }
    private static let timeOnly=formatter("HH:mm")
    private static let monthAndTime=formatter("MM/dd HH:mm")
    private static let exactTime=formatter("yyyy年M月d日 HH:mm:ss")
    static func short(_ date:Date,now:Date=Date())->String {
        let pattern=Calendar.autoupdatingCurrent.isDate(date,inSameDayAs:now) ? timeOnly : monthAndTime
        return pattern.string(from:date)
    }
    static func exact(_ date:Date)->String {exactTime.string(from:date)}
}

struct BoardTimestampText:View {
    let date:Date
    var prefix=""
    var body:some View {
        Text(prefix+BoardTimestamp.short(date)).monospacedDigit().fixedSize()
            .help(BoardTimestamp.exact(date))
            .accessibilityLabel(prefix+BoardTimestamp.exact(date))
    }
}

private struct CompactCardLocationStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing:5) {
            configuration.icon
            configuration.title
        }
    }
}

private extension LabelStyle where Self == CompactCardLocationStyle {
    static var compactCardLocation: Self { Self() }
}

struct SessionPointsLabel:View {
    let value:Decimal?
    static func title(_ value:Decimal?)->String {
        guard let value else {return "积分 —"}
        if value>0 && value<Decimal(1)/Decimal(10_000) {return "积分 <0.0001"}
        return "积分 "+value.formatted(.number.precision(.fractionLength(0...4)).locale(Locale(identifier:"zh_CN")))
    }
    var body:some View {
        Text(Self.title(value))
            .font(.system(size:11,weight:value == nil ? .regular : .medium))
            .monospacedDigit().fixedSize()
            .foregroundStyle(.secondary)
            .help(value == nil ? "这条会话暂无积分记录" : "本机记录的会话累计消耗")
    }
}

struct SessionCard: View {
    @Environment(\.colorScheme) private var scheme
    @State private var hovering=false
    let card:Session
    let phase:RunPhase
    var wide:Bool=false
    var reserveArt=false
    var provenance:String?=nil
    private var emphasis:RunPhase.ColorEmphasis? {phase.emphasis(scheme)}
    private var statusLabel:some View {
        let ink=emphasis.map {Theme.hex($0.ink)} ?? phase.tint(scheme)
        return HStack(spacing:5) {
            Image(systemName:phase.icon)
            Text(phase.title)
        }.foregroundStyle(ink).background {
            if let emphasis {
                RoundedRectangle(cornerRadius:4).fill(Theme.hex(emphasis.fill))
                    .padding(.horizontal,-3).padding(.vertical,-2)
            }
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:5) {
                statusLabel.fixedSize()
                if let provenance {TimelineSourceStamp(label:provenance)}
                if card.historicalStatus {
                    Text("历史状态").font(.system(size:9)).foregroundStyle(.secondary)
                        .help("来自 WorkBuddy 保存的历史会话状态")
                }
                Spacer()
                if card.readMark != .unverified { ReadPill(mark:card.readMark) }
                Image(systemName:"arrow.up.right.square").foregroundStyle(.secondary)
            }.font(.system(size:11,weight:.medium))
            HStack(alignment:.center,spacing:6) {
                Text(card.title).font(.system(size:13,weight:.semibold))
                    .lineLimit(2).help(card.title).frame(maxWidth:.infinity,alignment:.leading)
                Group {
                    if reserveArt {Color.clear}
                    else {TaskSpriteBadge(phase:phase,character:card.artID,readMark:card.readMark)}
                }.frame(width:44,height:38).allowsHitTesting(false).accessibilityHidden(true)
                 .anchorPreference(key:ArtAnchor.self,value:.bounds){ reserveArt ? $0 : nil }
            }
            Spacer(minLength:0)
            HStack(spacing:5) {
                Label {
                    Text(card.locationLabel).lineLimit(1).truncationMode(.tail)
                } icon: {
                    Image(systemName:card.groupLabel == nil ? "folder" : "square.stack")
                        .accessibilityHidden(true)
                }
                .labelStyle(.compactCardLocation)
                .help(card.locationDescription)
                .accessibilityLabel(Text(card.locationDescription))
                Spacer(minLength:5)
                SessionPointsLabel(value:card.credits)
                Text("·").accessibilityHidden(true)
                BoardTimestampText(date:card.boardTime)
            }.font(.system(size:11)).foregroundStyle(.secondary)
        }.padding(11)
        .frame(maxWidth:wide ? .infinity : Theme.cardMax).frame(height:105)
        .background(Theme.hex(scheme == .dark ? 0x1B222C : 0xFFFFFF),in:RoundedRectangle(cornerRadius:7))
        .background(.clear)
        .overlay { RoundedRectangle(cornerRadius:7).fill(phase.color.opacity(hovering ? 0.065 : 0.04)).allowsHitTesting(false) }
        .overlay {
            RoundedRectangle(cornerRadius:7).strokeBorder(
                emphasis.map{Theme.hex($0.border).opacity(phase == .completed ? 0.58 : 1)}
                    ?? phase.tint(scheme).opacity(0.65),
                style:StrokeStyle(lineWidth:1,dash:phase == .unknown ? [5,3] : []))
                .allowsHitTesting(false)
        }
        .onHover { hovering=$0 }
    }
}
@MainActor final class StatusMenuController:NSObject,NSMenuDelegate {
    let menu=NSMenu(title:"AgentDesk")
    let themeMenu=NSMenu(title:"主题")
    let scheduleItem=NSMenuItem(title:"显示定时任务会话",action:nil,keyEquivalent:"")
    private let vm:DeskModel
    private let showBoard:()->Void
    private let quitApp:()->Void

    init(vm:DeskModel,showBoard:@escaping ()->Void,quitApp:@escaping ()->Void) {
        self.vm=vm
        self.showBoard=showBoard
        self.quitApp=quitApp
        super.init()
        menu.autoenablesItems=false
        themeMenu.autoenablesItems=false
        menu.delegate=self
        themeMenu.delegate=self
        func add(_ title:String,_ selector:Selector)->NSMenuItem {
            let item=NSMenuItem(title:title,action:selector,keyEquivalent:"")
            item.target=self
            menu.addItem(item)
            return item
        }
        _=add("打开 AgentDesk",#selector(revealBoard(_:)))
        menu.addItem(.separator())
        scheduleItem.target=self
        scheduleItem.action=#selector(toggleSchedules(_:))
        menu.addItem(scheduleItem)
        let theme=NSMenuItem(title:"主题",action:nil,keyEquivalent:"")
        menu.addItem(theme)
        theme.submenu=themeMenu
        for (index,shade) in Shade.allCases.enumerated() {
            let item=NSMenuItem(title:shade.title,action:#selector(changeTheme(_:)),keyEquivalent:"")
            item.target=self
            item.tag=index
            themeMenu.addItem(item)
        }
        menu.addItem(.separator())
        _=add("退出 AgentDesk",#selector(quit(_:)))
        syncCheckmarks()
    }
    func menuWillOpen(_ menu:NSMenu) {syncCheckmarks()}
    private func syncCheckmarks() {
        scheduleItem.state=vm.showScheduled ? .on : .off
        for (index,item) in themeMenu.items.enumerated() {
            item.state=Shade.allCases[index]==vm.shade ? .on : .off
        }
    }
    @objc private func revealBoard(_ sender:NSMenuItem) {showBoard()}
    @objc private func toggleSchedules(_ sender:NSMenuItem) {
        vm.setShowScheduled(!vm.showScheduled)
        syncCheckmarks()
    }
    @objc private func changeTheme(_ sender:NSMenuItem) {
        guard Shade.allCases.indices.contains(sender.tag) else{return}
        vm.setShade(Shade.allCases[sender.tag])
        syncCheckmarks()
    }
    @objc private func quit(_ sender:NSMenuItem) {quitApp()}
}

@MainActor final class DeskDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var menuItem: NSStatusItem?
    var board: DeskModel?
    private var statusMenu:StatusMenuController?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let vm = DeskModel(home: FileManager.default.homeDirectoryForCurrentUser)
        if let icon=AgentDeskIcon.image(size:128) {NSApplication.shared.applicationIconImage=icon}
        board = vm
        let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        created.title = "AgentDesk"
        created.contentView = NSHostingView(rootView: DeskView(vm: vm))
        created.isReleasedWhenClosed = false
        created.center()
        window = created
        installAppMenu()
        let status=NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        if let button=status.button {
            button.image=AgentDeskIcon.menuGlyph()
            button.imagePosition = .imageOnly
            button.toolTip="AgentDesk 菜单"
            button.setAccessibilityLabel("AgentDesk 菜单")
            button.setAccessibilityIdentifier("menubar-quick-settings")
        }
        let controls=StatusMenuController(vm:vm,showBoard:{ [weak self] in self?.show() },
            quitApp:{NSApplication.shared.terminate(nil)})
        statusMenu=controls
        status.menu=controls.menu
        menuItem=status
        show()
    }
    func installAppMenu() {
        let app=NSApplication.shared
        let bar=app.mainMenu ?? NSMenu(title:"主菜单")
        let appItem=bar.items.first ?? NSMenuItem(title:"AgentDesk",action:nil,keyEquivalent:"")
        if !bar.items.contains(where:{$0===appItem}) {bar.addItem(appItem)}
        let section=appItem.submenu ?? NSMenu(title:"AgentDesk")
        appItem.submenu=section
        let settings=NSMenuItem(title:"设置…",action:#selector(showPreferences(_:)),keyEquivalent:",")
        settings.keyEquivalentModifierMask = [.command]
        settings.target=self
        if section.items.isEmpty {
            section.addItem(withTitle:"关于 AgentDesk",action:#selector(NSApplication.orderFrontStandardAboutPanel(_:)),keyEquivalent:"")
            section.addItem(.separator())
            section.addItem(settings)
            section.addItem(.separator())
            section.addItem(withTitle:"退出 AgentDesk",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        } else {
            section.insertItem(settings,at:min(2,section.items.count))
        }
        app.mainMenu=bar
    }
    @objc func showPreferences(_ sender:NSMenuItem) {
        show()
        board?.showSourceSettings=true
    }
    func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
}
func check(_ value: @autoclosure () -> Bool, _ name: String) {
    if !value() { fputs("FAIL: \(name)\n", stderr); exit(1) }
    print("PASS: \(name)")
}
if let index=CommandLine.arguments.firstIndex(of:"--sprite-ui-test"),index+1<CommandLine.arguments.count {
    MainActor.assumeIsolated { SpriteAnimationTests.run(URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true),interactive:true) }
} else if CommandLine.arguments.contains("--sprite-test") {
    MainActor.assumeIsolated { SpriteAnimationTests.run(nil,interactive:false) }
} else if CommandLine.arguments.contains("--brand-test") {
    MainActor.assumeIsolated { AgentDeskBrandTest.run() }
} else if CommandLine.arguments.contains("--timeline-test") {
    MainActor.assumeIsolated { UnifiedTimelineTests.run() }
} else if CommandLine.arguments.contains("--timeline-ui-fixture") {
    MainActor.assumeIsolated { UnifiedTimelineTests.runFixtureApp() }
} else if let flag=CommandLine.arguments.firstIndex(of:"--render-conversations"), flag+1 < CommandLine.arguments.count {
    try MainActor.assumeIsolated {
        try UnifiedTimelineTests.render(URL(fileURLWithPath:CommandLine.arguments[flag+1],isDirectory:true))
    }
} else if CommandLine.arguments.contains("--conversation-probe") {
    // Counters only. Never print an ID, a name, or conversation text.
    let home = FileManager.default.homeDirectoryForCurrentUser
    let now = Date()
    for source in ConversationSource.allCases where source != .workBuddy {
        let start = ProcessInfo.processInfo.systemUptime
        let snap = ConversationFiles.load(source,home:home,now:now)
        let ms = (ProcessInfo.processInfo.systemUptime-start)*1000
        let known = snap.rows.filter { $0.phase(at:now) != .unknown }.count
        print("\(source.rawValue) mode=\(snap.mode) rows=\(snap.rows.count) historical=\(snap.rows.filter(\.phaseIsHistorical).count) known=\(known) readMs=\(Int(ms.rounded(.up)))")
    }
    MainActor.assumeIsolated {
        let link = URL(string:"codex://threads/11111111-1111-4111-8111-111111111111")!
        let target = NSWorkspace.shared.urlForApplication(toOpen:link)
        let verified = target.map(ConversationMonitor.verifiedClient) ?? false
        print("Handler found=\(target != nil); client signature=\(ConversationMonitor.verifiedClient(URL(fileURLWithPath:"/Applications/ChatGPT.app")))")
        print("Codex registered signed handler=\(verified); link was not dispatched")
    }
} else if CommandLine.arguments.contains("--chatgpt-links-test") {
    MainActor.assumeIsolated { ChatGPTIntegrationTests.links() }
} else if CommandLine.arguments.contains("--chatgpt-work-test") {
    MainActor.assumeIsolated { ChatGPTIntegrationTests.work() }
} else if CommandLine.arguments.contains("--dot-events-test") {
    MainActor.assumeIsolated { DotTaskEventTests.run(realExpiry:CommandLine.arguments.contains("--dot-real-expiry")) }
} else if CommandLine.arguments.contains("--bridge-test") {
    MainActor.assumeIsolated { ConversationBridgeTests.run(waitForRealExpiry:CommandLine.arguments.contains("--bridge-real-expiry")) }
} else if CommandLine.arguments.contains("--conversation-test") {
    MainActor.assumeIsolated { ConversationTests.run() }
} else if let flag=CommandLine.arguments.firstIndex(of:"--assert-local-phase"), flag+3 < CommandLine.arguments.count {
    let instance=CommandLine.arguments[flag+1]
    let sessionID=CommandLine.arguments[flag+2]
    guard let profile=Profile.supported.first(where:{$0.id==instance}), UUID(uuidString:sessionID) != nil else { fatalError("invalid local fixture selector") }
    let snapshot=History.snapshot(for:profile,at:FileManager.default.homeDirectoryForCurrentUser)
    let state=snapshot.sessions.first(where:{$0.id==sessionID})?.status
    print("LOCAL_FIXTURE_PHASE",state?.rawValue ?? "not_found")
    check(state?.rawValue == CommandLine.arguments[flag+3],"real local session matches expected phase")
} else if CommandLine.arguments.contains("--self-test") {
    MainActor.assumeIsolated {
        let key=String(repeating:"a",count:32), second=String(repeating:"b",count:32)
        let total=Decimal(string:"0.3056")!
        func parse(_ json:String)->Decimal? {NativeSessionCredits.record(Data(json.utf8))}
        check(parse("{\"\(key)\":0.1056,\"\(second)\":0.2}")==total,
              "session credits sum exact charge amounts without rounding each record")
        check(parse("{\"\(key)\":0}")==0 && SessionPointsLabel.title(0)=="积分 0" &&
              SessionPointsLabel.title(nil)=="积分 —" && SessionPointsLabel.title(total)=="积分 0.3056" &&
              SessionPointsLabel.title(Decimal(string:"0.0000001"))=="积分 <0.0001",
              "recorded zero, missing credits, and decimal display are distinct")
        check(["{}", "[]", "null", "{\"\(key)\":true}", "{\"\(key)\":-1}",
               "{\"\(key)\":\"5\"}", "{\"wrong\":4}", "{\"\(key)\":1,\"\(second)\":null}",
               "{\"\(key)\":1,\"\(key.uppercased())\":1}", "{\"\(key)\":1,\"\(key)\":2}","{\"\(key)\":1e999}"].allSatisfy{parse($0)==nil},
              "empty or invalid credit records cannot be mistaken for known totals")

        let creditTmp=FileManager.default.temporaryDirectory.appendingPathComponent("BuddyDesk-credits-"+UUID().uuidString,isDirectory:true)
        try! FileManager.default.createDirectory(at:creditTmp,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:creditTmp)}
        let creditDB=creditTmp.appendingPathComponent("workbuddy.db")
        var writer:OpaquePointer?
        check(sqlite3_open(creditDB.path,&writer)==SQLITE_OK,"open synthetic billing database")
        func execute(_ statement:String) {
            check(sqlite3_exec(writer,statement,nil,nil,nil)==SQLITE_OK,"update synthetic billing database")
        }
        check(NativeSessionCredits.load(creditDB,ids:["one"]).isEmpty,"older databases without billing schema remain unknown")
        execute("""
            CREATE TABLE session_usage(session_id TEXT PRIMARY KEY,used INTEGER NOT NULL,size INTEGER NOT NULL,updated_at INTEGER NOT NULL,credit_json TEXT);
            INSERT INTO session_usage VALUES
                ('one',999,1000,1,'{"\(key)":0.1056,"\(second)":0.2}'),
                ('zero',999,1000,1,'{"\(key)":0}'),
                ('other',999,1000,1,'{"\(key)":25}'),
                ('malformed',999,1000,1,'{"\(key)":true}'),
                ('missing',999,1000,1,NULL);
            """)
        check(NativeSessionCredits.load(creditDB,ids:["one","zero","malformed","missing"])==["one":total,"zero":Decimal.zero],
              "only exact requested session IDs with valid native credits are loaded")
        execute("PRAGMA journal_mode=WAL;")
        execute("UPDATE session_usage SET credit_json='{\""+key+"\":5.25}' WHERE session_id='one';")
        check(NativeSessionCredits.load(creditDB,ids:["one"])==["one":Decimal(string:"5.25")!],
              "native billing changes are visible while source WAL is active")
        execute("UPDATE session_usage SET credit_json=NULL WHERE session_id='one';")
        check(NativeSessionCredits.load(creditDB,ids:["one"]).isEmpty,"unavailable data does not reuse an older total")
        check(sqlite3_close(writer)==SQLITE_OK,"close synthetic billing database")
        let immutableDB=creditTmp.appendingPathComponent("immutable.db")
        writer=nil
        check(sqlite3_open(immutableDB.path,&writer)==SQLITE_OK,"open independent no-WAL billing fixture")
        execute("""
            PRAGMA journal_mode=DELETE;
            CREATE TABLE session_usage(session_id TEXT PRIMARY KEY,credit_json TEXT);
            INSERT INTO session_usage VALUES('zero','{"\(key)":0}');
            """)
        check(sqlite3_close(writer)==SQLITE_OK,"close no-WAL fixture writer")
        func hasNoSidecars()->Bool {
            Schedules.absent(immutableDB.path+"-wal") && Schedules.absent(immutableDB.path+"-shm")
        }
        check(hasNoSidecars(),"independent billing fixture has no sidecars before reading")
        check(NativeSessionCredits.load(immutableDB,ids:["zero"])==["zero":Decimal.zero] && hasNoSidecars(),
              "immutable credit reads do not generate WAL sidecars")
        check(TaskSprite.library.count==7,"bundled office-person has 7 valid sprites")
        let all=GroupArtCatalog.entries.map(\.id)
        check(all.count==144 && Set(all).count==144 && all.allSatisfy{TaskSprite.hasAllStates($0)},
            "144 roles load seven exact animations and straight-palm completed-unread clips")
        check(TaskSprite.playbackAllowed(continuous:true,motionEnabled:true,appActive:false,keyWindow:false,windowVisible:true,cardVisible:true),
            "visible running animation continues beside a different active app")
        check(!TaskSprite.playbackAllowed(continuous:true,motionEnabled:true,appActive:false,keyWindow:false,windowVisible:false,cardVisible:true) &&
              !TaskSprite.playbackAllowed(continuous:true,motionEnabled:true,appActive:true,keyWindow:true,windowVisible:true,cardVisible:false) &&
              !TaskSprite.playbackAllowed(continuous:true,motionEnabled:false,appActive:true,keyWindow:true,windowVisible:true,cardVisible:true),
            "covered window, offscreen card, and reduced motion stop continuous animation")
        check(!TaskSprite.playbackAllowed(continuous:false,motionEnabled:true,appActive:false,keyWindow:false,windowVisible:true,cardVisible:true),
            "visible background never replays one-shot animations")
        check(TaskSprite.usesCompletedUnread(.completed,.unread) && !TaskSprite.usesCompletedUnread(.completed,.seen) &&
            !TaskSprite.usesCompletedUnread(.completed,.unverified) && !TaskSprite.usesCompletedUnread(.waiting,.unread) &&
            !TaskSprite.usesCompletedUnread(.running,.unread),"only verified unread completion uses the raised palm")
        check(TaskSprite.library.filter{$0.value.loop}.map(\.key)==[.running],"only running sprite loops")
        if let run=TaskSprite.library[.running],let done=TaskSprite.library[.completed] {
            check(run.frame(elapsed:0)==0 && run.frame(elapsed:run.duration*3+0.01)==0,"running sprite wraps")
            check(done.frame(elapsed:0)==0 && done.frame(elapsed:done.duration+20)==done.hold,"completion holds after one play")
        }

    }
    check(RunPhase.allCases.filter{$0.emphasis(.light) != nil} == [.completed,.waiting] &&
          RunPhase.allCases.filter{$0.emphasis(.dark) != nil} == [.completed,.waiting],
          "only Completed and Waiting are restyled")
    check(RunPhase.completed.emphasis(.light)?.fill==0xDCEFE3 && RunPhase.waiting.emphasis(.light)?.fill==0xF7E4C1 &&
          RunPhase.completed.emphasis(.dark)?.fill==0x224736 && RunPhase.waiting.emphasis(.dark)?.fill==0x513818,
          "same four background colors as approved demo")
    MainActor.assumeIsolated {
        let model=DeskModel(home:FileManager.default.temporaryDirectory,defaults:nil)
        var didOpen=false, didQuit=false
        let controller=StatusMenuController(vm:model,showBoard:{didOpen=true},quitApp:{didQuit=true})
        let app=NSApplication.shared
        func dispatch(_ item:NSMenuItem) {
            guard let action=item.action else {fatalError("missing menu action")}
            check(app.sendAction(action,to:item.target,from:item),"AppKit dispatches "+item.title)
        }
        let rows=controller.menu.items.filter{!$0.isSeparatorItem}
        check(rows.map(\.title)==["打开 AgentDesk","显示定时任务会话","主题","退出 AgentDesk"],
              "native status menu keeps four concise rows")
        check(rows[2].submenu===controller.themeMenu && controller.scheduleItem.state == .on,
              "native menu shows the shared setting and theme submenu")
        dispatch(rows[0])
        check(didOpen,"native menu opens AgentDesk directly")
        dispatch(controller.scheduleItem)
        check(!model.showScheduled && controller.scheduleItem.state == .off,"native menu action toggles the board preference")
        model.setShowScheduled(true)
        controller.menuWillOpen(controller.menu)
        check(controller.scheduleItem.state == .on,"menu reopening reflects changes from the window gear")
        dispatch(controller.themeMenu.items[2])
        check(model.shade == .dark && controller.themeMenu.items[2].state == .on && controller.themeMenu.items[0].state == .off,
              "native theme choice changes shared state and the selected checkmark")
        dispatch(rows[3])
        check(didQuit,"native menu keeps the quit command")
        guard let bytes=AgentDeskIcon.image(size:64)?.tiffRepresentation,let bitmap=NSBitmapImageRep(data:bytes) else {
            fatalError("cannot rasterize rounded app icon")
        }
        let gridWidth=bitmap.pixelsWide,gridHeight=bitmap.pixelsHigh
        let corners=[(0,0),(0,gridHeight-1),(gridWidth-1,0),(gridWidth-1,gridHeight-1)]
        check(corners.allSatisfy{(bitmap.colorAt(x:$0.0,y:$0.1)?.alphaComponent ?? 1)<0.08} &&
            (bitmap.colorAt(x:gridWidth/2,y:gridHeight/2)?.alphaComponent ?? 0)>0.9,
            "rounded app icon keeps a solid center and transparent corners")
    }
    let categoryCounts=Dictionary(grouping:GroupArtCatalog.entries,by:\.category).mapValues(\.count)
    check(categoryCounts==["人物":36,"动物":36,"水果":36,"食物":36],"picker offers exactly 36 roles per category")
    let starPuns=GroupArtCatalog.entries.filter{$0.aliases?.isEmpty==false}
    check(starPuns.count==18 && starPuns.allSatisfy{$0.category=="人物" && $0.id.hasPrefix("hero-")} &&
        starPuns.first(where:{$0.matches("周杰伦")})?.displayName=="周杰轮" &&
        starPuns.first(where:{$0.matches("橙龙")})?.aliases==["成龙"],
        "18 replacement roles keep IDs and can be found by star or pun names")
    let aFeed=NativeGroups.Membership(groups:["a":"space:test","other":"space:other"],knownIDs:["a","other","personal"])
    let bFeed=NativeGroups.Membership(groups:["b":"space:test"],knownIDs:["b"])
    var choices=GroupArtAllocator()
    choices.reconcile(["A":aFeed,"B":bFeed],pools:GroupArtCatalog.pools)
    let unrelated=choices.art(profile:"A",session:"other")
    check(choices.pick("office-person",group:"space:test",profile:"A",session:"a",allowed:GroupArtCatalog.selectableIDs),"existing default role can be chosen manually")
    check(choices.art(profile:"A",session:"a")=="office-person" && choices.art(profile:"B",session:"b")=="office-person" &&
        choices.art(profile:"A",session:"other")==unrelated,"manual role propagates across exact group and only that group")
    check(choices.pick("cat",group:nil,profile:"A",session:"personal",allowed:GroupArtCatalog.selectableIDs),"unassigned conversation can have its own selection")
    choices=try JSONDecoder().decode(GroupArtAllocator.self,from:JSONEncoder().encode(choices))
    choices.reconcile(["A":aFeed,"B":bFeed],pools:GroupArtCatalog.pools)
    check(choices.art(profile:"B",session:"b")=="office-person" && choices.art(profile:"A",session:"personal")=="cat","manual selections survive restart and reconciliation")
    let oldData=Data("{\"byProfile\":{},\"artworkByGroup\":{}}".utf8)
    check((try? JSONDecoder().decode(GroupArtAllocator.self,from:oldData)) != nil,"existing installations keep their previous mappings")
    let movedFeed=NativeGroups.Membership(groups:["a":"space:other","other":"space:other"],knownIDs:aFeed.knownIDs)
    choices.reconcile(["A":movedFeed],pools:GroupArtCatalog.pools)
    check(choices.art(profile:"A",session:"a")==unrelated && choices.art(profile:"B",session:"b")=="office-person","moved session follows only its destination group")
    let top=InstancePhaseTotals([.running,.completed,.completed,.waiting,.failed,.unknown])
    check(top[.running]==1 && top[.completed]==2 && top[.waiting]==1,"instance header counts each requested phase independently")
    MainActor.assumeIsolated {
        check(SettingsKeyboardState.updated(false,type:.keyDown,key:48) &&
              !SettingsKeyboardState.updated(true,type:.leftMouseDown,key:0) &&
              !SettingsKeyboardState.updated(false,type:.keyDown,key:0),"neutral gear highlight is reserved for keyboard navigation")
        let checkCalendar=Calendar.autoupdatingCurrent
        let day=checkCalendar.date(from:DateComponents(year:2026,month:12,day:9,hour:21,minute:15,second:8))!
        let yesterday=checkCalendar.date(byAdding:.day,value:-1,to:day)!
        check(BoardTimestamp.short(day,now:day)=="21:15" &&
            BoardTimestamp.short(yesterday,now:day)=="12/08 21:15" &&
            BoardTimestamp.exact(day)=="2026年12月9日 21:15:08","card times are compact with full time preserved for help")
        let full=StatusScrollEdges(content:CGRect(x:0,y:0,width:620,height:25),viewport:640)
        let clipped=StatusScrollEdges(content:CGRect(x:0,y:0,width:780,height:25),viewport:640)
        let end=StatusScrollEdges(content:CGRect(x:-140,y:0,width:780,height:25),viewport:640)
        check(!full.leading && !full.trailing && !clipped.leading && clipped.trailing &&
            end.leading && !end.trailing,"scroll fade only appears at clipped status-strip edges")
        let preview=DeskModel(home:FileManager.default.temporaryDirectory,defaults:nil)
        let p=Profile.supported[0],other=Profile.supported[1]
        preview.openBuckets[p]=[]
        preview.openBuckets[other]=[.older]
        preview.restoreDefaultExpansion(in:p)
        check(preview.openBuckets[p]==[.lastHour,.oneToThree,.threeToFive,.fiveToTwelve] &&
              preview.openBuckets[other]==[.older],"default expansion restores only the current instance's four recent buckets")
        let glyph=AgentDeskIcon.menuGlyph()
        check(glyph.isTemplate && glyph.size.width==17 && !((AgentDeskIcon.image(size:18)?.isTemplate) ?? true),
              "menu uses a monochrome system template while the window icon stays full-color")
        let delegate=DeskDelegate()
        delegate.installAppMenu()
        let item=NSApplication.shared.mainMenu?.items.first?.submenu?.items.first{$0.title=="设置…"}
        check(item?.keyEquivalent=="," && item?.keyEquivalentModifierMask == [.command] &&
              item?.target===delegate,"application menu declares the standard Command-comma settings shortcut")
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    check(Bucket.of(now.addingTimeInterval(-3599), now: now) == .lastHour && Bucket.of(now.addingTimeInterval(-3600), now: now) == .oneToThree, "left-closed time windows")
    check(Bucket.of(now.addingTimeInterval(-72*3600), now: now) == .older, "72-hour boundary")
    check(History.date(1_800_000_000_000 as NSNumber) == now && History.date(1_800_000_000 as NSNumber) == nil, "millisecond timestamp")
    let d = Data(("{\"sessionId\":\"one\",\"type\":\"message\",\"role\":\"user\",\"timestamp\":1800000000000,\"content\":[{\"type\":\"text\",\"text\":\"测试消息\"}]}\n" +
                  "{\"sessionId\":\"one\",\"type\":\"message\",\"role\":\"assistant\",\"timestamp\":1800000990000}\n" +
                  "{\"sessionId\":\"two\",\"type\":\"message\",\"role\":\"user\",\"timestamp\":1800000990000}\n" +
                  "{\"sessionId\":\"one\",\"type\":\"message\",\"role\":\"user\",\"timestamp\":1800000990000}").utf8)
    let parsed = History.scanLines(d, expectedFileID: "one")
    check(parsed.0 == now && parsed.1 == "测试消息", "chat schema, source collision, assistant exclusion and partial line")
    let t1 = Data(("{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"p\",\"timestamp\":1800000000000,\"providerData\":{\"conversationRequestId\":\"r1\"},\"content\":[{\"type\":\"input_text\",\"text\":\"首条任务\"}]}\n" +
                   "{\"type\":\"ai-title\",\"sessionId\":\"p\",\"timestamp\":1800000000001,\"aiTitle\":\"真实标题\"}\n" +
                   "{\"type\":\"acp-terminal-state\",\"timestamp\":1800000000002,\"requestId\":\"r1\",\"stopReason\":\"end_turn\"}\n").utf8)
    let z=History.scanLines(t1,expectedFileID:"p")
    check(z.1=="首条任务" && z.4.title=="真实标题", "input_text and authoritative ai-title")
    check(z.4.status == .completed,"confirmed terminal linked by request ID")
    let t2=Data("{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"p\",\"timestamp\":1800000000003,\"providerData\":{\"conversationRequestId\":\"r2\"},\"content\":[{\"type\":\"input_text\",\"text\":\"新任务\"}]}\n".utf8)

    let small=["动物":["cat","fox"],"水果":[String](),"食物":[String]()]
    var art=GroupArtAllocator()
    let first=NativeGroups.Membership(groups:["a":"space:a","b":"space:a","c":"space:b","d":"space:c"],knownIDs:["a","b","c","d"])
    let across=NativeGroups.Membership(groups:["a":"space:b","x":"space:a"],knownIDs:["a","x"])
    art.reconcile(["A":first,"B":across],pools:small)
    check(art.art(profile:"A",session:"a")=="cat" && art.art(profile:"A",session:"b")=="cat","one exact icon for every session in a group")
    check(art.art(profile:"B",session:"x")=="cat" && art.art(profile:"B",session:"a")=="fox","same group shares exact icon across profiles; session identity stays scoped")
    check(art.art(profile:"A",session:"c")=="fox" && art.art(profile:"A",session:"d")=="cat","use different icons across groups until exhausted; repeat least-used")
    let stable=art
    art.reconcile(["B":across,"A":first],pools:small)
    check(art==stable,"refresh or profile order preserves group assignment")
    let reload=try JSONDecoder().decode(GroupArtAllocator.self,from:JSONEncoder().encode(art))
    check(reload==art,"group mapping survives restart")
    var moved=first
    moved.groups["a"]="space:b"
    art.reconcile(["A":moved],pools:small)
    check(art.art(profile:"A",session:"a")=="fox" && art.art(profile:"A",session:"b")=="cat" && art.art(profile:"B",session:"x")=="cat","group move adopts destination icon only for the moved session")
    moved.groups.removeValue(forKey:"b")
    art.reconcile(["A":moved],pools:small)
    check(art.art(profile:"A",session:"b")==GroupArtAllocator.fallback,"confirmed ungrouped falls back to trial avatar")

    let notices = [
        #"{"conversationRequestId":"notice","isMeta":true,"__codebuddyInteractionType":"notification","backgroundTaskNotification":true}"#,
        #"{"conversationRequestId":"notice","isMeta":true}"#,
        #"{"conversationRequestId":"notice","__codebuddyInteractionType":"notification"}"#,
        #"{"conversationRequestId":"notice","startsNewUserRequest":false}"#
    ]
    for provider in notices {
        let notice = Data((#"{"type":"message","role":"user","sessionId":"p","timestamp":1800000000008,"providerData":"# + provider + "}\n").utf8)
        check(History.scanLines(t1 + notice,expectedFileID:"p").4.status == .completed,"background notice does not replace completed turn")
        var twoWindows=z.4
        twoWindows.merge(History.scanLines(notice,expectedFileID:"p").4)
        check(twoWindows.status == .completed && twoWindows.requestIDs == ["r1"],"notice in separate scan window keeps real request identity")
        twoWindows.merge(History.scanLines(t2,expectedFileID:"p").4)
        check(twoWindows.status == .unknown && twoWindows.requestIDs == ["r2"],"genuine next turn replaces prior completion")
    }
    var combined=z.4
    combined.merge(History.scanLines(t2,expectedFileID:"p").4)
    check(combined.status == .unknown,"old terminal cannot mark next turn complete")
    let cancelled=Data("{\"type\":\"acp-terminal-state\",\"timestamp\":1800000000004,\"requestId\":\"r2\",\"stopReason\":\"cancelled\"}\n".utf8)
    combined.merge(History.scanLines(cancelled,expectedFileID:"p").4)
    check(combined.status == .stopped,"explicit cancellation is not failure")
    let failed=Data("{\"type\":\"acp-terminal-state\",\"timestamp\":1800000000009,\"rootRequestId\":\"r2\",\"stopReason\":\"error\"}\n".utf8)
    combined.merge(History.scanLines(failed,expectedFileID:"p").4)
    check(combined.status == .failed,"explicit terminal error")
    check(SessionJump.lockPID("host-with-hyphens-4071")==4071 && SessionJump.lockPID("broken")==nil,"instance lock parsing")
    check(SessionJump.nativeURL("external/path") == nil && SessionJump.nativeURL("12345678-1234-1234-1234-123456789ABC")?.absoluteString == "workbuddy://chat/12345678-1234-1234-1234-123456789abc","strict local deep-link construction")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let a = folder.appendingPathComponent(".workbuddy/projects/w")
    let b = folder.appendingPathComponent(".workbuddy-b/projects/w")
    try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
    try d.write(to: a.appendingPathComponent("one.jsonl"))
    let other = Data("{\"sessionId\":\"one\",\"type\":\"message\",\"role\":\"user\",\"timestamp\":1800000000000,\"content\":\"不同实例\"}\n".utf8)
    try other.write(to: b.appendingPathComponent("one.jsonl"))
    check(History.snapshot(for: Profile.supported[0], at: folder).sessions.first?.title == "测试消息" && History.snapshot(for: Profile.supported[1], at: folder).sessions.first?.title == "不同实例", "same session ID isolated per profile")

    let groupHome=folder.appendingPathComponent("group-fixture")
    let groupRoot=groupHome.appendingPathComponent(".workbuddy")
    let groupLogs=groupRoot.appendingPathComponent("projects/w")
    try FileManager.default.createDirectory(at:groupLogs,withIntermediateDirectories:true)
    try d.write(to:groupLogs.appendingPathComponent("one.jsonl"))
    let groupDB=groupRoot.appendingPathComponent("workbuddy.db")
    var groupFixture:OpaquePointer?
    check(sqlite3_open(groupDB.path,&groupFixture)==SQLITE_OK,"open scratch group fixture")
    func groupSQL(_ sql:String) {
        check(sqlite3_exec(groupFixture,sql,nil,nil,nil)==SQLITE_OK,"write scratch group fixture")
    }
    func groupCard() -> Session? { History.snapshot(for:Profile.supported[0],at:groupHome).sessions.first }
    defer {sqlite3_close(groupFixture)}
    groupSQL("""
       CREATE TABLE sessions(id TEXT, group_id TEXT, space_id TEXT, deleted_at INTEGER);
       CREATE TABLE spaces(id TEXT, status TEXT, deleted_at INTEGER);
       INSERT INTO sessions VALUES('one',NULL,'a',NULL);
       INSERT INTO spaces VALUES('a','active',-1),('b','active',-1);
       """)
    check(NativeGroups.load(groupDB)?.groups["one"]=="space:a" && groupCard()?.groupLabel==nil,"legacy identity survives without names")
    groupSQL("ALTER TABLE spaces ADD COLUMN name TEXT; UPDATE spaces SET name='  示例组  ' WHERE id='a'; UPDATE spaces SET name='目标组' WHERE id='b';")
    check(groupCard()?.locationLabel=="示例组","verified space label is shown")
    groupSQL("UPDATE spaces SET name='更名后的组' WHERE id='a';")
    check(groupCard()?.locationLabel=="更名后的组","group rename updates the card")
    groupSQL("UPDATE sessions SET space_id='b';")
    check(groupCard()?.locationLabel=="目标组","group move updates the card")
    groupSQL("ALTER TABLE sessions ADD COLUMN group_title TEXT; UPDATE sessions SET group_id='g',group_title='显式分组';")
    check(groupCard()?.locationLabel=="显式分组","explicit group name wins over a simultaneous space")
    groupSQL("UPDATE sessions SET group_title=' ';")
    check(groupCard()?.groupLabel==nil,"unnamed explicit group does not borrow another space name")
    groupSQL("UPDATE sessions SET group_id=NULL; UPDATE spaces SET deleted_at=1 WHERE id='b';")
    check(groupCard()?.groupLabel==nil && groupCard()?.locationLabel==groupCard()?.workspace,"removed or ungrouped card falls back to its own directory")
    groupSQL("UPDATE sessions SET space_id=NULL;")
    check(groupCard()?.groupLabel==nil && groupCard()?.locationLabel==groupCard()?.workspace,"no group falls back to directory")
    check(groupCard()?.locationDescription.hasPrefix("工作目录：")==true,"fallback has accessible directory semantics")
    check(groupCard()?.workspace != "目标组","workspace is not overwritten")
    check(History.title("<system-reminder data-role=\"user-context\">\n内部文字\n</system-reminder>\n<user_query>\n可见标题\n</user_query>")=="可见标题", "remove injected WorkBuddy context")
    check(History.title("<system-reminder>不完整的上下文")==nil, "do not display incomplete injected context")
    let dbURL=folder.appendingPathComponent("fixtures.db")
    var db:OpaquePointer?
    check(sqlite3_open(dbURL.path,&db)==SQLITE_OK,"create scratch SQLite fixture")
    let ddl="""
    CREATE TABLE automations(id TEXT, name TEXT, schedule_type TEXT, rrule TEXT);
    CREATE TABLE automation_runs(automation_id TEXT, metadata_json TEXT, created_at INTEGER);
    INSERT INTO automations VALUES('job','工作量评估邮件归档','recurring','FREQ=HOURLY'),('other','工作量评估邮件归档','recurring','FREQ=HOURLY'),('oneoff','临时任务','once',NULL);
    INSERT INTO automation_runs VALUES
      ('job','{"sessionId":"1"}',1800000000000),('job','{"conversationId":"2"}',1799999999000),
      ('other','{"sessionId":"3","conversationId":"3"}',1799999998000),
      ('job','{"sessionId":"conflict"}',1799999998000),('other','{"sessionId":"conflict"}',1799999998000),
      ('oneoff','{"sessionId":"4"}',1799999997000),('job','invalid',0);
    """
    check(sqlite3_exec(db,ddl,nil,nil,nil)==SQLITE_OK,"seed Schedule database")
    sqlite3_close(db)
    let realIDs:Set<String>=["1","2","3","4","conflict","unmatched"]
    let known=Schedules.load(dbURL,sessionIDs:realIDs) ?? [:]
    check(known.count==4 && known["conflict"]==nil && known["1"]?.name=="工作量评估邮件归档","exact IDs, canonical title, ambiguous session excluded")
    let sample=(1...4).map { i -> Session in
        let id=String(i)
        return Session(id:id,workspace:"Fixture",title:"Title",time:now,schedule:known[id])
    }
    let merged=BoardEntry.inBucket(sample)
    check(merged.count==3 && merged[0].runs.map(\.id)==["1","2"] && !merged[1].grouped && !merged[2].grouped,"same job stacks; same title and frequency do not merge different jobs")
    check(BoardEntry.inBucket([sample[0]]).allSatisfy{ !$0.grouped } && BoardEntry.inBucket([sample[1]]).allSatisfy{ !$0.grouped },"independent buckets never merge")
    check(sample[1].boardTime==now.addingTimeInterval(-1),"schedule placement uses run creation time")
    let wb=URL(fileURLWithPath:dbURL.path+"-wal")
    check(!FileManager.default.fileExists(atPath:wb.path),"SQLite reader did not create WAL")
    try Data([1]).write(to:wb)
    check(Schedules.load(dbURL,sessionIDs:realIDs)==nil,"active WAL without its coordinator is rejected")
    try FileManager.default.removeItem(at:wb)
    db=nil
    check(sqlite3_open(dbURL.path,&db)==SQLITE_OK,"open schedule writer fixture")
    check(sqlite3_exec(db,"PRAGMA journal_mode=WAL; INSERT INTO automation_runs VALUES('job','{\"sessionId\":\"wal-run\"}',1800000001000);",nil,nil,nil)==SQLITE_OK,
          "commit a schedule association only in WAL")
    check(Schedules.load(dbURL,sessionIDs:["wal-run"])?["wal-run"]?.id=="job","recognize new scheduled session without checkpoint")
    sqlite3_close(db)

    MainActor.assumeIsolated {
        let domain="BuddyDesk.SettingsTest."+UUID().uuidString
        let prefs=UserDefaults(suiteName:domain)!
        defer {prefs.removePersistentDomain(forName:domain)}
        let setup=DeskModel(home:folder,defaults:prefs)
        var normal=Session(id:"normal",workspace:"Fixture",title:"Normal",time:now)
        normal.readMark = .unread
        var scheduled=sample
        scheduled[0].readMark = .unread
        let mixed=scheduled+[normal]
        check(setup.showScheduled && setup.visibleSessions(mixed).count==5,"scheduled sessions are shown by default")
        setup.setShowScheduled(false)
        for profile in Profile.supported {
            setup.choose(profile)
            check(setup.visibleSessions(mixed).map(\.id)==["normal"],"hide scheduled singles and stacks in instance "+profile.id)
        }
        check(mixed.filter{$0.readMark == .unread}.count==2 && setup.visibleSessions(mixed).count==1,"display does not mutate WorkBuddy read evidence or unread totals")
        check(setup.countScheduledUnread && setup.unreadTotal(mixed)==2,"unread total includes scheduled by default even when their cards are hidden")
        setup.setCountScheduledUnread(false)
        check(setup.unreadTotal(mixed)==1 && mixed.filter{$0.readMark == .unread}.count==2,"unread switch excludes scheduled without changing any native read marks")
        check(!DeskModel(home:folder,defaults:prefs).countScheduledUnread,"unread counting choice persists independently")
        check(BurstSelection(entry:merged[0],origin:.zero,profile:setup.profile,bucket:.lastHour).retaining(setup.visibleSessions(mixed))==nil,
              "a currently open scheduled stack disappears when hidden")
        setup.setShade(.dark)
        let reopened=DeskModel(home:folder,defaults:prefs)
        check(!reopened.showScheduled && reopened.shade == .dark,"schedule and theme preferences survive reopening")
        reopened.setShowScheduled(true)
        check(BoardEntry.inBucket(reopened.visibleSessions(mixed)).first?.runs.count==2,"show restores the exact original stack")
        check(AgentDeskIcon.image(size:17)?.size.width==17 && AgentDeskIcon.image(size:18)?.isTemplate==false,"both native surfaces load the real bundled icon")
    }


    let liveTime=Date()

    let turn=TurnIdentity(prompt:liveTime,requests:["current"],messageID:"u")
    let currentWork=liveTime.addingTimeInterval(0.1)
    let observedAt=liveTime.addingTimeInterval(1)
    let started=WorkingRows.resolve(.unknown,turn:turn,activity:currentWork,row:liveTime.addingTimeInterval(-12.35),available:true,previous:nil,now:observedAt)
    check(started.0 == .running,"live WorkBuddy starts early, confirmed by exact current request activity")
    let hold=WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,available:false,previous:started.1,now:observedAt.addingTimeInterval(1))
    check(hold.0 == .running && hold.1?.confirmedAt==observedAt,"one failed read preserves same turn without renewing evidence")
    let next=TurnIdentity(prompt:liveTime.addingTimeInterval(1),requests:["next"],messageID:"new")
    check(WorkingRows.resolve(.unknown,turn:next,activity:nil,row:nil,available:false,previous:hold.1,now:observedAt.addingTimeInterval(1)).0 == .unknown,"cannot inherit running into a new request")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,available:false,previous:hold.1,now:observedAt.addingTimeInterval(5)).0 == .unknown,"carry expires when source unavailable")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,available:true,previous:hold.1,now:observedAt).0 == .unknown,"confirmed non-working state clears carry")
    check(WorkingRows.resolve(.completed,turn:turn,activity:currentWork,row:liveTime,available:true,previous:hold.1,now:observedAt).0 == .completed,"terminal overrides active database")
    check(WorkingRows.resolve(.failed,turn:turn,activity:nil,row:nil,available:false,previous:hold.1,now:observedAt).0 == .failed,"failed terminal overrides carried running")
    check(WorkingRows.resolve(.stopped,turn:turn,activity:nil,row:nil,available:false,previous:hold.1,now:observedAt).0 == .stopped,"stopped terminal overrides carried running")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:currentWork,row:liveTime.addingTimeInterval(-45),available:true,previous:nil,now:observedAt).0 == .unknown,"do not reuse old working row")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:liveTime.addingTimeInterval(-12.35),available:true,previous:nil,now:observedAt).0 == .unknown,"early row without matching WorkBuddy activity stays unknown")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:currentWork,row:liveTime,available:true,previous:nil,now:observedAt.addingTimeInterval(901)).0 == .running,"confirmed long running does not time out at 15 minutes")

    let waiting=WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,pending:liveTime,available:true,previous:nil,now:observedAt)
    check(waiting.0 == .waiting,"same-turn native pending maps to Waiting")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,pending:turn.prompt.addingTimeInterval(-1),available:true,previous:nil,now:observedAt).0 == .unknown,"prior-turn pending is not reused")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,pending:observedAt.addingTimeInterval(3),available:true,previous:nil,now:observedAt).0 == .unknown,"future pending is ignored")
    check(WorkingRows.resolve(.completed,turn:turn,activity:nil,row:nil,pending:liveTime,available:true,previous:waiting.1,now:observedAt).0 == .completed,"exact completion supersedes native pending")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,available:false,previous:waiting.1,now:observedAt.addingTimeInterval(2)).0 == .waiting,"temporary read failure preserves waiting for same turn")
    check(WorkingRows.resolve(.unknown,turn:turn,activity:nil,row:nil,available:true,previous:waiting.1,now:observedAt).0 == .unknown,"known absence clears prior waiting immediately")
    let terminalActivity=turn.prompt.addingTimeInterval(1)
    let terminal=WorkingRows.Row(updated:terminalActivity,phase:.completed,lastActivity:terminalActivity)
    check(WorkingRows.historical(.unknown,turn:turn,activity:terminalActivity,row:terminal,now:terminalActivity) == .completed,"native completed with latest-turn activity fills an unknown history gap")
    check(WorkingRows.historical(.unknown,turn:next,activity:nil,row:terminal,now:next.prompt) == nil,"native completion cannot carry into a newer prompt")
    check(WorkingRows.historical(.unknown,turn:turn,activity:nil,row:terminal,now:terminalActivity) == nil,"title edit timestamp alone cannot verify completion")
    check(WorkingRows.historical(.unknown,turn:turn,activity:terminalActivity.addingTimeInterval(1),row:terminal,now:terminalActivity.addingTimeInterval(1)) == nil,"newer correlated activity invalidates the stored completion")
    check(WorkingRows.historical(.unknown,turn:turn,activity:terminalActivity,row:WorkingRows.Row(updated:terminalActivity,phase:.running,lastActivity:terminalActivity),now:terminalActivity) == nil,"active rows never imply completion")
    check(WorkingRows.historical(.failed,turn:turn,activity:terminalActivity,row:terminal,now:terminalActivity) == nil,"exact log status supersedes native history")
    check(WorkingRows.historical(.waiting,turn:turn,activity:terminalActivity,row:terminal,now:terminalActivity) == nil,"live waiting supersedes native history")

    let activeDB=folder.appendingPathComponent(".workbuddy/workbuddy.db")
    var liveDB:OpaquePointer?
    let liveMs=Int64(liveTime.timeIntervalSince1970*1000)
    check(sqlite3_open(activeDB.path,&liveDB)==SQLITE_OK,"open temporary live fixture")
    check(sqlite3_exec(liveDB,"CREATE TABLE sessions(id TEXT,status TEXT,updated_at INTEGER,deleted_at INTEGER); INSERT INTO sessions VALUES('active-fixture','working',\(liveMs),NULL);",nil,nil,nil)==SQLITE_OK,"store explicit working state in fixture")
    sqlite3_close(liveDB)
    let testFile=a.appendingPathComponent("active-fixture.jsonl")
    let userLine="{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"active-fixture\",\"timestamp\":\(liveMs),\"providerData\":{\"conversationRequestId\":\"r-fresh\"},\"content\":\"状态刷新：测试\"}\n"
    let finish="{\"type\":\"acp-terminal-state\",\"timestamp\":\(liveMs+1),\"requestId\":\"r-fresh\",\"stopReason\":\"end_turn\"}\n"
    try Data(userLine.utf8).write(to:testFile)
    let prev=History.snapshot(for:Profile.supported[0],at:folder)
    check(prev.sessions.first(where:{$0.id=="active-fixture"})?.status == .running,"fixture initially renders running from exact DB row")
    var elapsed:Double?
    var watcherResult:RunPhase?
    let start=Date()
    guard let watch=LogWatch(root:folder,callback:{ ids in
        guard ids.contains("A") else{return}
        let snap=History.snapshot(for:Profile.supported[0],at:folder,cachedLogs:prev.logCache)
        if snap.sessions.first(where:{$0.id=="active-fixture"})?.status == .completed {
            elapsed=Date().timeIntervalSince(start)-0.2
            watcherResult = .completed
        }
    }) else {fatalError("cannot start fixture watcher")}
    DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {
        guard let handle=try? FileHandle(forWritingTo:testFile) else{return}
        defer {try? handle.close()}
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf:Data(finish.utf8))
    }
    let until=Date().addingTimeInterval(5)
    withExtendedLifetime(watch) {
        while watcherResult == nil && Date()<until { _ = RunLoop.main.run(mode:.default,before:Date().addingTimeInterval(0.04)) }
    }
    check(watcherResult == .completed,"real filesystem event invalidates log cache and consumes completion")
    if let elapsed { print(String(format:"WATCH_DELTA %.3fs (fixture, before model debounce)",elapsed)) }


} else if CommandLine.arguments.contains("--latency-test") {
    try MainActor.assumeIsolated {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("BuddyDeskLatency-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let p=Profile.supported[1]
        let old=Int64(Date().timeIntervalSince1970*1000)-100_000
        for profile in Profile.supported {
            let base=root.appendingPathComponent(profile.directory+"/projects")
            for n in 0..<4 {
                let project=base.appendingPathComponent("sample-\(n)")
                try FileManager.default.createDirectory(at:project,withIntermediateDirectories:true)
                for i in 0..<(profile.id=="C" ? 2 : 100) {
                    let sid="session-\(n)-\(i)"
                    let file=project.appendingPathComponent(sid+".jsonl")
                    let line="{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"\(sid)\",\"timestamp\":\(old),\"content\":\"sample\"}\n"
                    try Data(line.utf8).write(to:file)
                }
            }
        }
        let dbPath=root.appendingPathComponent(p.directory+"/workbuddy.db").path
        var db:OpaquePointer?
        check(sqlite3_open(dbPath,&db)==SQLITE_OK,"open temporary native state fixture")
        defer {sqlite3_close(db)}
        check(sqlite3_exec(db,"PRAGMA journal_mode=WAL; CREATE TABLE sessions(id TEXT PRIMARY KEY, status TEXT, updated_at INTEGER, deleted_at INTEGER); INSERT INTO sessions VALUES ('session-0-99','active',\(old),NULL);",nil,nil,nil)==SQLITE_OK,"seed native state fixture in WAL")

        check(sqlite3_exec(db,"ALTER TABLE sessions ADD COLUMN group_id TEXT; ALTER TABLE sessions ADD COLUMN space_id TEXT; CREATE TABLE spaces(id TEXT PRIMARY KEY, status TEXT, deleted_at INTEGER); INSERT INTO spaces VALUES('a','active',-1),('z','active',-1); UPDATE sessions SET space_id='a' WHERE id='session-0-99'; INSERT INTO sessions(id,status,updated_at,space_id) VALUES('session-1-99','active',\(old),'a'),('session-2-99','active',\(old),'z');",nil,nil,nil)==SQLITE_OK,"seed real group and space schema")

        let defaultsKey="BuddyDesk.Latency."+UUID().uuidString
        let defaults=UserDefaults(suiteName:defaultsKey)!
        defer {defaults.removePersistentDomain(forName:defaultsKey)}
        let model=DeskModel(home:root,defaults:defaults)
        model.startWatching()
        model.refresh()
        func wait(_ deadline:TimeInterval,_ condition:()->Bool)->Bool {
            let end=ProcessInfo.processInfo.systemUptime+deadline
            while !condition(), ProcessInfo.processInfo.systemUptime<end {
                _=RunLoop.main.run(mode:.default,before:Date().addingTimeInterval(0.008))
            }
            return condition()
        }
        check(wait(8){model.snapshots[p]?.sessions.count==400},"initial scan of 808 fixture logs")
        let lastID="session-0-99"
        let pendingFixture=root.appendingPathComponent(p.directory+"/projects/sample-0/"+lastID+".jsonl")
        let beforeLog=try Data(contentsOf:pendingFixture)
        for (dbStatus,expected) in [("pending",RunPhase.waiting),("working",.running),("pending",.waiting),("active",.unknown)] {
            let t=Int64(Date().timeIntervalSince1970*1000)
            check(sqlite3_exec(db,"UPDATE sessions SET status='\(dbStatus)', updated_at=\(t) WHERE id='\(lastID)';",nil,nil,nil)==SQLITE_OK,"persist native status transition")
            let start=ProcessInfo.processInfo.systemUptime
            check(wait(1){model.snapshots[p]?.sessions.first(where:{$0.id==lastID})?.status == expected},"native \(dbStatus) -> \(expected.rawValue) in <1s")
            print(String(format:"NATIVE_STATE_MS %@ %.0f",dbStatus,(ProcessInfo.processInfo.systemUptime-start)*1000))
        }
        let afterLog=try Data(contentsOf:pendingFixture)
        check(beforeLog==afterLog,"native status changes require no log writes")
        let beforeDelete=model.snapshots[p]!
        let deletedCard=beforeDelete.sessions.first(where:{$0.id==lastID})!
        let survivingCard=beforeDelete.sessions.first(where:{$0.id=="session-1-99"})!
        let opened=BurstSelection(entry:BoardEntry(runs:[deletedCard,survivingCard]),origin:.zero,profile:p,bucket:.lastHour)
        check(sqlite3_exec(db,"UPDATE sessions SET deleted_at=\(old) WHERE id='\(lastID)';",nil,nil,nil)==SQLITE_OK,"commit WorkBuddy deletion into fixture WAL")
        let deletedAt=ProcessInfo.processInfo.systemUptime
        check(NativeDeletions.load(URL(fileURLWithPath:dbPath))?.ids.contains(lastID)==true,"fresh navigation guard sees deletion even before watcher")
        check(wait(1){model.snapshots[p]?.sessions.count==399},"deleted session vanishes in <1s without deleting its log")
        print(String(format:"SESSION_DELETE_MS %.0f",(ProcessInfo.processInfo.systemUptime-deletedAt)*1000))
        let afterDelete=model.snapshots[p]!
        check(afterDelete.logCache.values.contains(where:{$0.session?.id==lastID}),"deletion filters an unchanged cached log")
        check(opened.retaining(afterDelete.sessions)?.entry.runs.map(\.id)==[survivingCard.id],"open stack drops only the deleted card")
        check(opened.retaining([])==nil,"empty stack closes")
        check(model.snapshots[Profile.supported[0]]?.sessions.count==400,"same IDs in another instance are untouched")
        check(!History.snapshot(for:p,at:root).sessions.contains(where:{$0.id==lastID}),"deleted log does not reappear after restart")
        check(sqlite3_exec(db,"UPDATE sessions SET deleted_at=NULL WHERE id='\(lastID)';",nil,nil,nil)==SQLITE_OK,"restore fixture session")
        check(wait(1){model.snapshots[p]?.sessions.count==400},"cleared deletion mark shows restored session")
        let unmodifiedLog=try Data(contentsOf:pendingFixture)
        check(unmodifiedLog==beforeLog,"deletion and restoration never write to the conversation log")

        @MainActor func artOnBoard(_ id:String)->String? {model.snapshots[p]?.sessions.first(where:{$0.id==id})?.artID}
        guard let startIcon=artOnBoard(lastID),let sibling=artOnBoard("session-1-99"),let destination=artOnBoard("session-2-99") else{fatalError("test art not available")}
        check(startIcon != GroupArtAllocator.fallback && startIcon == sibling && startIcon != destination,"shared real group uses one icon and distinct group uses another")
        check(sqlite3_exec(db,"UPDATE sessions SET space_id='z' WHERE id='session-0-99';",nil,nil,nil)==SQLITE_OK,"move one session via database only")
        let groupStarted=ProcessInfo.processInfo.systemUptime
        check(wait(1){artOnBoard(lastID)==destination},"group move adopts exact destination icon under 1s")
        print(String(format:"GROUP_ICON_MOVE %.0fms",(ProcessInfo.processInfo.systemUptime-groupStarted)*1000))
        check(artOnBoard("session-1-99")==sibling,"moving a session does not change unmoved cards")
        let moved=artOnBoard(lastID)
        check(sqlite3_exec(db,"ALTER TABLE spaces ADD COLUMN name TEXT; UPDATE spaces SET name='changed' WHERE id='z';",nil,nil,nil)==SQLITE_OK,"rename fixture group")
        _=RunLoop.main.run(mode:.default,before:Date().addingTimeInterval(0.32))
        check(artOnBoard(lastID)==moved,"group rename keeps stable icon")
        check(sqlite3_exec(db,"UPDATE sessions SET group_id='manual-test' WHERE id='session-0-99';",nil,nil,nil)==SQLITE_OK,"write explicit group")
        check(wait(1){artOnBoard(lastID).map{ $0 != moved && $0 != GroupArtAllocator.fallback }==true},"explicit WorkBuddy group overrides the space")
        check(sqlite3_exec(db,"UPDATE sessions SET group_id=NULL,space_id=NULL WHERE id='session-0-99';",nil,nil,nil)==SQLITE_OK,"remove group")
        check(wait(1){artOnBoard(lastID)==GroupArtAllocator.fallback},"removing group restores neutral icon")

        var ms:[Double]=[]
        for i in 0..<24 {
            let sid="session-\(i%4)-\(i)"
            let file=root.appendingPathComponent(p.directory+"/projects/sample-\(i%4)/"+sid+".jsonl")
            let t=Int64(Date().timeIntervalSince1970*1000)
            let user="{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"\(sid)\",\"timestamp\":\(t),\"providerData\":{\"conversationRequestId\":\"fresh-\(i)\"},\"content\":\"sample update\"}\n"
            let done="{\"type\":\"acp-terminal-state\",\"timestamp\":\(t+1),\"requestId\":\"fresh-\(i)\",\"stopReason\":\"end_turn\"}\n"
            let h=try FileHandle(forWritingTo:file)
            try h.seekToEnd()
            try h.write(contentsOf:Data(user.utf8))
            try h.synchronize()
            try h.write(contentsOf:Data(done.utf8))
            try h.synchronize()
            try h.close()
            let started=ProcessInfo.processInfo.systemUptime
            let arrived=wait(1.0){model.snapshots[p]?.sessions.first(where:{$0.id==sid})?.status == .completed}
            ms.append((ProcessInfo.processInfo.systemUptime-started)*1000)
            check(arrived,"test \(i+1): disk write to published board state in <1s")
        }
        print(String(format:"LATENCY n=%d p50=%.0fms max=%.0fms (808 synthetic logs, persisted change to board model)",
                     ms.count,ms.sorted()[ms.count/2],ms.max() ?? 0))

        let manual=root.appendingPathComponent("other-account-nonstandard-data",isDirectory:true)
        let logs=manual.appendingPathComponent("projects/fixture",isDirectory:true)
        try FileManager.default.createDirectory(at:logs,withIntermediateDirectories:true)
        let manualDB=manual.appendingPathComponent("workbuddy.db")
        let manualID="manual-source-fixture"
        let fresh=Int64(Date().timeIntervalSince1970*1000)
        var alternate:OpaquePointer?
        check(sqlite3_open(manualDB.path,&alternate)==SQLITE_OK,"open temporary nonstandard source fixture")
        check(sqlite3_exec(alternate,"CREATE TABLE sessions(id TEXT PRIMARY KEY, status TEXT, updated_at INTEGER, deleted_at INTEGER); INSERT INTO sessions VALUES ('\(manualID)','active',\(fresh),NULL);",nil,nil,nil)==SQLITE_OK,"seed native source schema in custom folder")
        sqlite3_close(alternate)
        let manualLog=logs.appendingPathComponent(manualID+".jsonl")
        let prompt="{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"\(manualID)\",\"timestamp\":\(fresh),\"providerData\":{\"conversationRequestId\":\"custom-request\"},\"content\":\"Custom directory\"}\n"
        try Data(prompt.utf8).write(to:manualLog)
        check(model.sourceRoot(p).lastPathComponent==p.directory && model.directoryReport(p) == .ready,"default is detected relative to the current user's home")
        check(model.setDirectory(logs,for:p) != nil && model.sourceRoot(p).lastPathComponent==p.directory,"reject picking projects subfolder")
        check(WorkBuddySource.status(manual.appendingPathComponent("absent")) == .missing &&
              WorkBuddySource.status(logs) == .wrongFolder,"missing location and wrong directory are distinguished")
        let invalid=manual.appendingPathComponent("incompatible",isDirectory:true)
        try FileManager.default.createDirectory(at:invalid.appendingPathComponent("projects"),withIntermediateDirectories:true)
        try Data("not a database".utf8).write(to:invalid.appendingPathComponent("workbuddy.db"))
        check(WorkBuddySource.status(invalid) == .incompatible,"an unsupported file gets its own diagnostic")
        check(sqlite3_exec(db,"ALTER TABLE sessions ADD COLUMN unread INTEGER DEFAULT 0; ALTER TABLE sessions ADD COLUMN last_activity_at INTEGER; UPDATE sessions SET unread=1,last_activity_at=\(old) WHERE id='\(lastID)';",nil,nil,nil)==SQLITE_OK,"seed read confirmation at the original location")
        check(wait(2){model.snapshots[p]?.sessions.first(where:{$0.id==lastID})?.readMark == .unread},"observe original source unread")
        check(sqlite3_exec(db,"UPDATE sessions SET unread=0 WHERE id='\(lastID)';",nil,nil,nil)==SQLITE_OK,"record native read confirmation")
        check(wait(2){model.snapshots[p]?.sessions.first(where:{$0.id==lastID})?.readMark == .seen},"observe original source confirmed read")
        guard let original=model.snapshots[p]?.sessions.first(where:{$0.id==lastID}),
              let choice=model.artChoice(original,in:p) else{fatalError("cannot find original source role")}
        check(choice.group==nil && model.applyArt("cat",choice:choice),"pick a local role for the original source")
        check(model.setDirectory(manual,for:p)==nil,"accept a valid nonstandard source directory")
        check(wait(2){model.snapshots[p]?.sessions.map(\.id)==[manualID]},"custom directory replaces only the selected instance")
        check(model.snapshots[p]?.sessions.first?.readMark == .unverified &&
              model.snapshots[p]?.sessions.first?.artID == GroupArtAllocator.fallback,"switching source does not borrow the original preferences")
        let shelfBytes=defaults.data(forKey:DirectoryPreferenceShelf.key)!
        let restored=try JSONDecoder().decode(DirectoryPreferenceShelf.self,from:shelfBytes)
        let originalRoot=WorkBuddySource.root(p,home:root,locations:[:])
        check(restored.get(originalRoot).personal?[lastID]=="cat" &&
              restored.get(originalRoot).read?.entries[lastID]?.mark == .seen,"persist directory preferences separately across app launches")
        check(model.snapshots[Profile.supported[0]]?.sessions.count==400,"other instances stay unchanged")
        check(model.setDirectory(manual,for:Profile.supported[0]) != nil,"refuse the same directory for two instances")
        check(DeskModel(home:root,defaults:defaults).sourceRoot(p).lastPathComponent==manual.lastPathComponent,"custom location survives restart")
        let finished="{\"type\":\"acp-terminal-state\",\"timestamp\":\(fresh+1),\"requestId\":\"custom-request\",\"stopReason\":\"end_turn\"}\n"
        let handle=try FileHandle(forWritingTo:manualLog)
        try handle.seekToEnd()
        try handle.write(contentsOf:Data(finished.utf8))
        try handle.close()
        let customStart=ProcessInfo.processInfo.systemUptime
        check(wait(1){model.snapshots[p]?.sessions.first?.status == .completed},"custom source watcher notices log-only update in under one second")
        print(String(format:"CUSTOM_SOURCE_WATCH %.0fms",(ProcessInfo.processInfo.systemUptime-customStart)*1000))
        let gesture=ArtClickDispatcher()
        var openCount=0,pickCount=0
        gesture.single={openCount+=1}
        gesture.double={pickCount+=1}
        gesture.receive(1,interval:0.12)
        check(openCount==0 && pickCount==0,"single click waits through the double-click decision")
        check(wait(1){openCount==1 && pickCount==0},"single click opens WorkBuddy routing only")
        gesture.receive(1,interval:0.12)
        gesture.receive(2,interval:0.12)
        check(pickCount==1,"double click opens the picker immediately")
        check(!wait(0.24){openCount>1},"double click cancels the pending WorkBuddy jump")
        gesture.receive(1,interval:0.12)
        gesture.cancel()
        check(!wait(0.24){openCount>1},"removing the card cancels any pending jump")
        check(model.setDirectory(nil,for:p)==nil,"restore auto detection")
        check(wait(2){model.snapshots[p]?.sessions.count==400},"restoring defaults reloads original instance")
        let recovered=model.snapshots[p]?.sessions.first(where:{$0.id==lastID})
        check(recovered?.readMark == .seen && recovered?.artID=="cat","switching back restores confirmed reads and custom roles")

    }


} else if CommandLine.arguments.contains("--rename-test") {
    try MainActor.assumeIsolated {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.appendingPathComponent("BuddyDeskRename-"+UUID().uuidString)
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:root)}
        let a=Profile.supported[0], b=Profile.supported[1]
        let ms=Int64(Date().timeIntervalSince1970*1000)-3000
        func makeJSON(_ p:Profile,_ title:String) throws -> URL {
            let folder=root.appendingPathComponent(p.directory+"/projects/fixture")
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            let f=folder.appendingPathComponent("same.jsonl")
            let line="{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"same\",\"timestamp\":\(ms),\"content\":\"\(title)\"}\n"
            try Data(line.utf8).write(to:f)
            return f
        }
        _=try makeJSON(a,"实例 A 原标题")
        let log=try makeJSON(b,"实例 B 原标题")
        let original=Schedules.stamp(log.path)
        let dbPath=root.appendingPathComponent(b.directory+"/workbuddy.db").path
        var writer:OpaquePointer?
        check(sqlite3_open(dbPath,&writer)==SQLITE_OK,"temporary WorkBuddy database opened")
        defer {sqlite3_close(writer)}
        func apply(_ sql:String) { check(sqlite3_exec(writer,sql,nil,nil,nil)==SQLITE_OK,"fixture transaction committed") }
        apply("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE sessions(id TEXT PRIMARY KEY, title TEXT, custom_title TEXT, deleted_at INTEGER, unread INTEGER DEFAULT 0, last_activity_at INTEGER);
            CREATE TABLE automations(id TEXT PRIMARY KEY, name TEXT, schedule_type TEXT, rrule TEXT);
            CREATE TABLE automation_runs(automation_id TEXT, metadata_json TEXT, created_at INTEGER);
            CREATE TABLE session_usage(session_id TEXT PRIMARY KEY,used INTEGER NOT NULL,size INTEGER NOT NULL,updated_at INTEGER NOT NULL,credit_json TEXT);
            INSERT INTO session_usage VALUES('same',999,1000,1,'{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":1.25}');
            INSERT INTO sessions VALUES('same','generated',NULL,NULL,0,\(ms));
            INSERT INTO sessions VALUES('different','other','不可串入',NULL,1,\(ms));
            INSERT INTO automations VALUES('task','定时任务定义','recurring','FREQ=HOURLY');
            INSERT INTO automation_runs VALUES('task','{"sessionId":"same"}',\(ms));
            PRAGMA wal_checkpoint(TRUNCATE);
            """)
        let key="BuddyDesk.Rename."+UUID().uuidString
        let defaults=UserDefaults(suiteName:key)!
        defer {defaults.removePersistentDomain(forName:key)}
        let model=DeskModel(home:root,defaults:defaults)
        func wait(_ seconds:TimeInterval,_ ready:()->Bool)->Bool {
            let end=ProcessInfo.processInfo.systemUptime+seconds
            while !ready() && ProcessInfo.processInfo.systemUptime<end {
                _=RunLoop.main.run(mode:.default,before:Date().addingTimeInterval(0.008))
            }
            return ready()
        }
        model.startWatching()
        model.refresh()
        check(wait(5){model.snapshots[b]?.sessions.first?.title=="定时任务定义"},"original scheduled name is visible")

        check(model.snapshots[b]?.sessions.first?.credits==Decimal(string:"1.25")!,
              "scheduled session card receives the exact local session total")
        check(History.snapshot(for:a,at:root).sessions.first?.credits==nil,
              "same session ID in another source cannot borrow billed credits")
        apply("UPDATE session_usage SET credit_json='{\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\":3.125}' WHERE session_id='same';")
        let creditStart=ProcessInfo.processInfo.systemUptime
        check(wait(1){model.snapshots[b]?.sessions.first?.credits==Decimal(string:"3.125")!},
              "credit-only WAL change refreshes the correct card within one second")
        print("CREDIT_SYNC_MS \(Int((ProcessInfo.processInfo.systemUptime-creditStart)*1000))")
        check(model.snapshots[b]?.sessions.first?.readMark == .unverified, "old/default zero is not evidence that a session was opened")
        apply("UPDATE sessions SET unread=1 WHERE id='same';")
        let tUnread=ProcessInfo.processInfo.systemUptime
        check(wait(1){model.snapshots[b]?.sessions.first?.readMark == .unread},"committed WorkBuddy unread row appears without clicking AgentDesk")
        let unreadMS=(ProcessInfo.processInfo.systemUptime-tUnread)*1000
        check(model.snapshots[b]?.sessions.first.map {TaskSprite.usesCompletedUnread(.completed,$0.readMark)} == true,
            "WorkBuddy unread drives completed-card palm")
        check(model.snapshots[a]?.sessions.first?.readMark == .unverified,"same ID in another instance remains unverified")
        apply("UPDATE sessions SET unread=0 WHERE id='same';")
        let tSeen=ProcessInfo.processInfo.systemUptime
        check(wait(1){model.snapshots[b]?.sessions.first?.readMark == .seen},"clearing WorkBuddy flag independently flips same card to read")
        let seenMS=(ProcessInfo.processInfo.systemUptime-tSeen)*1000
        let savedData=defaults.data(forKey:SavedReadProfile.storageKey)
        check(savedData != nil,"confirmed read evidence stored on disk")
        let saved=try JSONDecoder().decode([String:SavedReadProfile].self,from:savedData ?? Data())
        let reopened=History.snapshot(for:b,at:root,priorRead:saved[b.id])
        check(reopened.sessions.first?.readMark == .seen,"fresh history after restart keeps confirmed reading")
        let wrongProfile=History.snapshot(for:a,at:root,priorRead:saved[b.id])
        check(wrongProfile.sessions.first?.readMark == .unverified,"other instance cannot borrow read evidence")
        let nativeReadOnly=History.snapshot(for:b,at:root)
        check(nativeReadOnly.sessions.first?.readMark == .unverified,"missing history never turns WorkBuddy default zero into confirmed read")
        check(model.snapshots[b]?.sessions.first.map {TaskSprite.usesCompletedUnread(.completed,$0.readMark)} == false,
            "WorkBuddy confirming read restores the same avatar's regular completion")
        print(String(format:"READ_SYNC_LATENCY unread=%.0fms seen=%.0fms",unreadMS,seenMS))
        check(Schedules.stamp(log.path)==original,"read sync did not require a JSONL change")
        apply("UPDATE sessions SET last_activity_at=last_activity_at+1 WHERE id='same';")
        check(wait(1){model.snapshots[b]?.sessions.first?.readMark == .unverified},"do not carry the read mark into newer content")
        let newer=History.snapshot(for:b,at:root,priorRead:saved[b.id])
        check(newer.sessions.first?.readMark == .unverified,"persisted reading rejected after an actual WorkBuddy revision change")
        apply("UPDATE sessions SET unread=1 WHERE id='same';")
        check(wait(1){model.snapshots[b]?.sessions.first?.readMark == .unread},"new unread can reappear")
        var timings:[Double]=[]
        for i in 1...12 {
            let name="手动标题 \(i)"
            apply("UPDATE sessions SET custom_title='\(name)' WHERE id='same';")
            check(NativeTitles.load(URL(fileURLWithPath:dbPath),ids:["same"],cached:nil)?.titles["same"]==name,
                  "read committed rename directly while WAL is active")
            let start=ProcessInfo.processInfo.systemUptime
            let arrived=wait(1){model.snapshots[b]?.sessions.first?.title == name}
            timings.append((ProcessInfo.processInfo.systemUptime-start)*1000)
            check(arrived,"committed WAL rename \(i) reached board without clicking refresh")
            check(model.snapshots[a]?.sessions.first?.title=="实例 A 原标题","same ID in the other profile never changes")
        }
        check(Schedules.stamp(dbPath+"-wal").map{$0.bytes>0}==true,"renames read before any checkpoint")
        check(Schedules.stamp(log.path)==original,"rename updates with unchanged JSONL")
        check(BoardEntry(runs:Array(repeating:model.snapshots[b]!.sessions[0],count:2)).title=="定时任务定义","group stack retains canonical job name")
        apply("UPDATE sessions SET custom_title=NULL WHERE id='same';")
        check(wait(1){model.snapshots[b]?.sessions.first?.title=="定时任务定义"},"clearing rename restores canonical fallback")
        print(String(format:"RENAME_LATENCY n=%d max=%.0fms",timings.count,timings.max() ?? 0))
    }


} else if let arg=CommandLine.arguments.firstIndex(of:"--render-pixel-trial"),arg+1 < CommandLine.arguments.count {
    try MainActor.assumeIsolated {
        let output=URL(fileURLWithPath:CommandLine.arguments[arg+1],isDirectory:true)
        _=NSApplication.shared
        let w=825,h=290,now=Date()
        let items=[("小人 · 未读","office-person",ReadMark.unread),("小人 · 已读","office-person",.seen),
                   ("猫 · 未读","cat",.unread),("猫 · 已读","cat",.seen),
                   ("巧克力 · 未读","chocolate",.unread),("巧克力 · 已读","chocolate",.seen)]
        for shade in [Shade.light,Shade.dark] {
            let board=VStack(alignment:.leading,spacing:12) {
                Text("AgentDesk · 完成未读举手").font(.system(size:18,weight:.semibold))
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:9),count:4),alignment:.leading,spacing:9) {
                    ForEach(items.indices,id:\.self) { i in
                        let (title,sprite,mark)=items[i]
                        let phase=RunPhase.completed
                        let s=Session(id:"preview-\(i)",workspace:"样例空间",title:title,time:now,status:phase,readMark:mark,artID:sprite)
                        SessionCard(card:s,phase:phase)
                    }
                }
                Spacer(minLength:0)
            }.padding(15).frame(width:CGFloat(w),height:CGFloat(h),alignment:.topLeading)
             .background(Theme.hex(shade == .dark ? 0x171C25 : 0xF1F4F7))
             .environment(\.colorScheme,shade == .dark ? .dark : .light)
            let bounds=CGRect(x:0,y:0,width:w,height:h)
            let window=NSWindow(contentRect:bounds,styleMask:.borderless,backing:.buffered,defer:false)
            window.appearance=NSAppearance(named:shade == .dark ? .darkAqua : .aqua)
            let host=NSHostingView(rootView:board)
            host.frame=bounds
            window.contentView=host
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let rep=host.bitmapImageRepForCachingDisplay(in:bounds) else{throw CocoaError(.fileWriteUnknown)}
            host.cacheDisplay(in:bounds,to:rep)
            guard let data=rep.representation(using:.png,properties:[:]) else{throw CocoaError(.fileWriteUnknown)}
            let file=output.appendingPathComponent("AgentDesk-像素小人-\(shade.rawValue).png")
            try data.write(to:file)
            print("PIXEL_TRIAL_RENDER \(file.lastPathComponent)")
        }
    }
} else if let index = CommandLine.arguments.firstIndex(of:"--render-fixture"),
          index+1 < CommandLine.arguments.count {
    try MainActor.assumeIsolated {
        let output = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
        _ = NSApplication.shared
        let vm = DeskModel(home:FileManager.default.homeDirectoryForCurrentUser,defaults:nil)
        let now=Date()
        let p=Profile.supported[0]
        let titles=["会话管理看板 · 验证隔离","检查增量同步游标","整理系统接口验收记录","桌面窗口交互回归","更新工作台配置","核对项目交接文档","优化会话状态样式","验证只读采集边界","调试时间分区","整理测试结果"]
        let offsets: [Double] = [0.2,0.37,0.55,0.72,0.80,0.89,0.95,1.2,1.7,2.1,2.4,2.9,3.4,4.7,6.5,10.3,15,35,90]
        let all=offsets.enumerated().map { i,age in Session(id:"fixture-\(i)",workspace:["AgentDesk","项目交付","测试台"][i%3],title:titles[i%titles.count],time:now.addingTimeInterval(-age*3600),status:RunPhase.allCases[i%RunPhase.allCases.count],groupLabel:i%3==0 ? "示例协作组" : (i%3==1 ? "很长的示例项目协作组名称用于检查截断" : nil)) }
        vm.snapshots[p]=Snapshot(sessions:all,accessible:true,truncatedFiles:0,scannedFiles:all.count)
        for (w,h) in [(2560,1440),(1920,1080),(1440,900),(1280,800),(1024,768),(700,610),(640,610)] {
            for shade in [Shade.light,Shade.dark] {
                vm.setShade(shade)
                let view=DeskView(vm:vm).frame(width:CGFloat(w),height:CGFloat(h)).environment(\.colorScheme,shade == .dark ? .dark : .light)
                let bounds=NSRect(x:0,y:0,width:CGFloat(w),height:CGFloat(h))
                let window=NSWindow(contentRect:bounds,styleMask:.borderless,backing:.buffered,defer:false)
                window.appearance=NSAppearance(named:shade == .dark ? .darkAqua : .aqua)
                let host=NSHostingView(rootView:view)
                host.frame=bounds
                window.contentView=host
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                guard let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:w,pixelsHigh:h,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                rep.size=bounds.size
                host.cacheDisplay(in:bounds,to:rep)
                guard let png=rep.representation(using:.png,properties:[:]) else { throw CocoaError(.fileWriteUnknown) }
                let file=output.appendingPathComponent("AgentDesk-\(shade.rawValue)-\(w)x\(h)-fixture.png")
                try png.write(to:file)
                print("RENDER: \(file.lastPathComponent) \(rep.pixelsWide)x\(rep.pixelsHigh)")
            }
        }
    }


} else if let flag=CommandLine.arguments.firstIndex(of:"--assert-shared-art"),flag+4<CommandLine.arguments.count {
    let args=CommandLine.arguments
    let h=FileManager.default.homeDirectoryForCurrentUser
    let pairs=[(args[flag+1],args[flag+2]),(args[flag+3],args[flag+4])]
    var snapshots:[String:Snapshot]=[:]
    for (pid,sid) in pairs {
        guard UUID(uuidString:sid) != nil,let p=Profile.supported.first(where:{$0.id==pid}) else{fatalError("invalid fixture selector")}
        if snapshots[pid]==nil {snapshots[pid]=History.snapshot(for:p,at:h)}
        check(snapshots[pid]?.sessions.contains(where:{$0.id==sid}) == true,"actual session has an AgentDesk card")
    }
    var mapping=GroupArtAllocator()
    mapping.reconcile(snapshots.compactMapValues(\.groupMembership),pools:GroupArtCatalog.pools)
    let pair=pairs.compactMap{mapping.byProfile[$0.0]?[$0.1]}
    check(pair.count==2 && pair[0].group==pair[1].group && pair[0].art==pair[1].art,"actual cards share the exact character")
    print("SHARED_ART \(pair[0].art)")

} else if CommandLine.arguments.contains("--dynamic-test") {
    try MainActor.assumeIsolated {
        let name="BuddyDeskDynamic-"+UUID().uuidString
        let home=FileManager.default.temporaryDirectory.appendingPathComponent(name,isDirectory:true)
        let defaults=UserDefaults(suiteName:name)!
        defer {
            defaults.removePersistentDomain(forName:name)
            try? FileManager.default.removeItem(at:home)
        }
        try FileManager.default.createDirectory(at:home,withIntermediateDirectories:true)
        func fixture(_ name:String)throws->URL {
            let folder=home.appendingPathComponent(name,isDirectory:true)
            try FileManager.default.createDirectory(at:folder.appendingPathComponent("projects/workspace"),withIntermediateDirectories:true)
            var db:OpaquePointer?
            defer {sqlite3_close(db)}
            check(sqlite3_open(folder.appendingPathComponent("workbuddy.db").path,&db)==SQLITE_OK,"open isolated dynamic fixture")
            check(sqlite3_exec(db,"CREATE TABLE sessions(id TEXT,status TEXT,updated_at INTEGER,deleted_at INTEGER);",nil,nil,nil)==SQLITE_OK,"initialize isolated dynamic fixture")
            return folder
        }
        let model=DeskModel(home:home,defaults:defaults)
        check(model.profiles.count==3 && model.visibleProfiles.isEmpty,"no default directories produces an empty board")
        model.setHideUnconfigured(false)
        check(model.visibleProfiles.count==3,"show all default placeholders on request")
        model.setHideUnconfigured(true)
        _ = try fixture(".workbuddy-b")
        let fourth=try fixture("custom-fourth")
        let fifth=try fixture("custom-fifth")
        check(model.addInstance(fourth)==nil && model.addInstance(fifth)==nil,"allow fourth and fifth native dirs")
        let chosen=model.profile
        check(model.profiles.count==5 && model.visibleProfiles.map(\.id).contains("B"),"discover tracked default and custom dirs")
        check(model.addInstance(fifth) != nil,"duplicate directory rejected")
        let alias=home.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:fifth)
        check(model.addInstance(alias) != nil,"canonical duplicate directory rejected")
        check(model.addInstance(home) != nil,"unverified directory rejected")
        model.renameInstance(chosen,to:"团队工作台")
        check(model.profile.id==chosen.id && model.profile.label=="团队工作台","rename preserves selected ID")
        let reload=DeskModel(home:home,defaults:defaults)
        check(reload.profile.id==chosen.id && reload.profile.label=="团队工作台" && reload.profiles.count==5,"restart restores binding and selection")
        reload.startWatching()
        reload.refresh()
        func wait(_ ready:()->Bool)->Bool {
            let until=Date().addingTimeInterval(4)
            while !ready() && Date()<until {
                _=RunLoop.main.run(mode:.default,before:Date().addingTimeInterval(0.015))
            }
            return ready()
        }
        check(wait {reload.snapshots[chosen]?.accessible==true},"custom source is read independently")
        let now=Int64(Date().timeIntervalSince1970*1000)
        let json="{\"type\":\"message\",\"role\":\"user\",\"sessionId\":\"dynamic-only\",\"timestamp\":\(now),\"content\":\"fifth instance\"}\n"
        try Data(json.utf8).write(to:fifth.appendingPathComponent("projects/workspace/dynamic-only.jsonl"))
        check(wait {reload.snapshots[chosen]?.sessions.contains(where:{$0.id=="dynamic-only"})==true},"watch ordinary edits in custom root")
        check(reload.snapshots[Profile.supported[1]]?.sessions.contains(where:{$0.id=="dynamic-only"})==false,"custom updates never cross instances")
        reload.removeInstance(chosen)
        check(reload.profile.id=="B" && reload.snapshots[chosen]==nil && reload.profiles.count==4,"removal clears only the binding and selects visible fallback")
        check(FileManager.default.fileExists(atPath:fifth.appendingPathComponent("workbuddy.db").path),"no source file removed")
        check(DeskModel(home:home,defaults:defaults).profiles.count==4,"removal persists")
        print("DYNAMIC_TEST PASS")
    }
} else if CommandLine.arguments.contains("--group-art-diagnostics") {
    let home=FileManager.default.homeDirectoryForCurrentUser
    var reads:[String:NativeGroups.Membership]=[:]
    for profile in Profile.supported {
        let db=home.appendingPathComponent(profile.directory).appendingPathComponent("workbuddy.db")
        if let snapshot=NativeGroups.load(db) {reads[profile.id]=snapshot}
    }
    var art=GroupArtAllocator()
    art.reconcile(reads,pools:GroupArtCatalog.pools)
    for profile in Profile.supported {
        let groupCount=Set(reads[profile.id]?.groups.values.map{$0} ?? []).count
        let assignments=Array(art.byProfile[profile.id]?.values ?? [:].values)
        print("GROUP_ART \(profile.id) groups=\(groupCount) assigned=\(assignments.count) distinct=\(Set(assignments.map(\.art)).count)")
    }

} else if CommandLine.arguments.contains("--route-diagnostics") {
    MainActor.assumeIsolated {
        let home=FileManager.default.homeDirectoryForCurrentUser
        for p in Profile.supported {
            let target=SessionJump.target(p,home)
            print("ROUTE \(p.id): \(target == nil ? "unverified" : "verified_pid")")
        }
    }
} else if let index=CommandLine.arguments.firstIndex(of:"--assert-local-group-label"), index+5 < CommandLine.arguments.count {
    let args=CommandLine.arguments
    guard let profile=Profile.supported.first(where:{$0.id==args[index+1]}) else {exit(2)}
    let snapshot=History.snapshot(for:profile,at:FileManager.default.homeDirectoryForCurrentUser)
    guard let card=snapshot.sessions.first(where:{$0.id==args[index+2]}) else {exit(3)}
    check(card.title==args[index+3] && card.locationLabel==args[index+4] && card.workspace==args[index+5],
          "local card resolves the verified group and retains its workspace")
    check(card.locationDescription=="分组：\(args[index+4])\n工作目录：\(args[index+5])","native help and accessibility share the exact card detail")
    print("LOCAL_GROUP_LABEL PASS")
} else if CommandLine.arguments.contains("--smoke") {
    let home = FileManager.default.homeDirectoryForCurrentUser
    for p in Profile.supported {
        let s = History.snapshot(for: p, at: home)
        let statuses=Dictionary(grouping:s.sessions,by:{$0.status}).map { "\($0.key.rawValue)=\($0.value.count)" }.sorted().joined(separator:",")
        let titles=s.sessions.filter{$0.hasDisplayTitle}.count
        let creditKnown=s.sessions.filter{$0.credits != nil}.count
        print("CREDIT_CHECK \(p.id) known=\(creditKnown) unknown=\(s.sessions.count-creditKnown)")
        print("HISTORICAL \(p.id) fallback=\(s.sessions.filter(\.historicalStatus).count)")
        let removed=s.logCache.values.compactMap{$0.session?.id}.filter{s.deletions?.ids.contains($0)==true}
        print("DELETION_CHECK \(p.id) hidden=\(Set(removed).count) activeMatches=\(s.sessions.filter{s.deletions?.ids.contains($0.id)==true}.count) verified=\(s.deletions != nil)")
        print("\(p.id): accessible=\(s.accessible) scanned=\(s.scannedFiles) sessions=\(s.sessions.count) displayTitle=\(titles) status=[\(statuses)]")
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = DeskDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
