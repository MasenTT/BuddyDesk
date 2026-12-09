import AppKit
import Carbon
import Darwin
import Foundation
import SwiftUI
import SQLite3
import CoreServices

enum ReadMark: String, CaseIterable, Identifiable, Sendable {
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




struct TurnIdentity:Sendable,Equatable {
    let prompt:Date
    let requests:Set<String>
    let messageID:String?
}
struct WorkingObservation:Sendable {
    let turn:TurnIdentity
    let confirmedAt:Date
}
enum WorkingRows {
    struct Read:Sendable {
        let device:Int32, inode:UInt64
        let rows:[String:Date]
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
    private static func read(_ uri:String,ids:Set<String>)->[String:Date]? {
        var db:OpaquePointer?
        defer {if let db {sqlite3_close(db)}}
        guard sqlite3_open_v2(uri,&db,SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,nil)==SQLITE_OK,
              sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)==SQLITE_OK else{return nil}
        var q:OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT id, updated_at FROM sessions WHERE status='working' AND deleted_at IS NULL",-1,&q,nil)==SQLITE_OK,let q else{return nil}
        defer {sqlite3_finalize(q)}
        var output:[String:Date]=[:]
        while true {
            let step=sqlite3_step(q)
            if step==SQLITE_DONE {return output}
            guard step==SQLITE_ROW else{return nil}
            if let raw=sqlite3_column_text(q,0), let date=History.date(NSNumber(value:sqlite3_column_int64(q,1))) {
                let id=String(cString:raw)
                if ids.contains(id) {output[id]=date}
            }
        }
    }
    static func resolve(_ exact:RunPhase,turn:TurnIdentity?,activity:Date?,row:Date?,available:Bool,
                        previous:WorkingObservation?,now:Date)->(RunPhase,WorkingObservation?) {
        guard exact == .unknown,let turn,turn.prompt<=now.addingTimeInterval(2) else{return (exact,nil)}
        if available {
            if let row, row<=now.addingTimeInterval(2) {
                let delta=row.timeIntervalSince(turn.prompt)
                let currentWork=activity.map{$0>=turn.prompt && $0<=now.addingTimeInterval(2)} ?? false
                // WorkBuddy may mark the session working before persisting the user turn.
                // Allow the earlier timestamp only with evidence from this exact request.
                if delta >= -2 || (delta >= -30 && currentWork) ||
                    (previous?.turn==turn && previous.map{abs(now.timeIntervalSince($0.confirmedAt))<=4} == true && delta >= -30) {
                    return (.running,WorkingObservation(turn:turn,confirmedAt:now))
                }
            }
            return (.unknown,nil)
        }
        if let previous,previous.turn==turn,(0...4).contains(now.timeIntervalSince(previous.confirmedAt)) {
            return (.running,previous)
        }
        return (.unknown,nil)
    }
}


final class LogWatch {
    private var stream:FSEventStreamRef?
    private let callback:(Set<String>)->Void
    init?(root:URL,callback:@escaping(Set<String>)->Void) {
        self.callback=callback
        let paths=Profile.supported.map{root.appendingPathComponent($0.directory).path}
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
                let pathParts=url.pathComponents
                let rescan=flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0
                if rescan {changed.formUnion(Profile.supported.map(\.id));continue}
                guard name.hasPrefix("workbuddy.db") || url.pathExtension=="jsonl" ||
                      name=="projects" || Profile.supported.contains(where:{$0.directory==name}) else {continue}
                for profile in Profile.supported where pathParts.contains(profile.directory) {
                    if name.hasPrefix("workbuddy.db") && (url.deletingLastPathComponent().lastPathComponent != profile.directory || name.hasSuffix("-shm")) {continue}
                    changed.insert(profile.id)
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
    // Immutable read-only mode creates neither locks nor SQLite sidecars. Accept a
    // result only if the main file and empty/absent WAL stay unchanged throughout.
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
        guard let dbStamp=stamp(path), (wal?.bytes == 0 || (wal == nil && absent(walPath))),
              absent(journalPath) else { return nil }
        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        guard sqlite3_open_v2(url.absoluteString+"?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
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
        guard stamp(path)==dbStamp, stamp(walPath)==wal,
              (wal != nil || absent(walPath)), absent(journalPath) else { return nil }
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
}
struct StackCard: View {
    @Environment(\.colorScheme) private var scheme
    let entry:BoardEntry
    let accent=Theme.hex(0x7785EF)
    var body:some View {
        ZStack(alignment:.topLeading) {
            RoundedRectangle(cornerRadius:9).fill(accent.opacity(0.28)).padding(.leading,8).offset(x:0,y:8)
            RoundedRectangle(cornerRadius:9).fill(accent.opacity(0.45)).padding(.leading,4).offset(x:0,y:4)
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:6) {
                    Image(systemName:"square.stack").foregroundStyle(accent)
                    Text("定时任务").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(entry.runs.count) 次运行").monospacedDigit().foregroundStyle(accent)
                    Image(systemName:"arrow.up.left.and.arrow.down.right").foregroundStyle(accent)
                }.font(.system(size:11,weight:.semibold))
                Text(entry.title).font(.system(size:13,weight:.semibold)).lineLimit(2)
                Spacer(minLength:0)
                HStack {
                    Text("最近 \(entry.runs[0].boardTime.formatted(date:.omitted,time:.shortened))")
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
                        Button {open(run)} label:{SessionCard(card:run,phase:phase(run),wide:true)}
                            .buttonStyle(.plain).help("在 \(selection.profile.label) 的 WorkBuddy 打开")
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




struct Profile: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let directory: String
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
    var boardTime: Date { schedule?.started ?? time }
}
struct Snapshot: Sendable {
    let sessions: [Session]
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
    static func snapshot(for profile: Profile, at home: URL, cachedSchedules: [String:ScheduleInfo]? = nil, cachedLogs: [URL:CachedLog] = [:], cachedTitles:NativeTitles? = nil, priorWorking:Snapshot? = nil) -> Snapshot {
        let base = home.appendingPathComponent(profile.directory, isDirectory: true)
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
        let nativeRead=NativeReadRows.load(database,ids:sessionIDs)
        var reading:[String:NativeReadObservation]=[:]
        let named=result.values.map { item -> Session in
            let info=identified[item.id]
            let custom=titles?.titles[item.id]
            let (phase,observation)=WorkingRows.resolve(item.status,turn:item.turn,activity:item.correlatedActivity,
                row:working?.rows[item.id],available:working != nil,previous:sameDB ? priorWorking?.running[item.id] : nil,now:now)
            if let observation {running[item.id]=observation}
            let read=NativeReadRows.observe(nativeRead?[item.id],available:nativeRead != nil,
                     previous:sameDB ? priorWorking?.readObservations[item.id] : nil,logRevision:item.revision)
            if let read {reading[item.id]=read}
            return Session(id:item.id,workspace:item.workspace,title:custom ?? info?.name ?? item.title,time:item.time,revision:item.revision,
                           status:phase,hasDisplayTitle:custom != nil || info != nil || item.hasDisplayTitle,schedule:info,prompt:item.prompt,turn:item.turn,readMark:read?.mark ?? .unverified)
        }
        return Snapshot(sessions: named.sorted {
            $0.boardTime == $1.boardTime ? $0.id < $1.id : $0.boardTime > $1.boardTime
        }, accessible: true, truncatedFiles: truncated, scannedFiles: scanned, scheduleCache:identified, logCache:nextCache,nativeTitles:titles,workingFile:stamp,running:running,runningNeedsRetry:working == nil && !running.isEmpty,
            readObservations:reading,readNeedsRetry:nativeRead == nil && !reading.isEmpty)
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

struct StatusLegend:View {
    let counts:[RunPhase:Int]
    let selected:RunPhase?
    let active:Bool
    let choose:(RunPhase?)->Void
    @Environment(\.colorScheme) private var scheme
    @State private var showingHelp=false
    var body:some View {
        HStack(spacing:8) {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:6) {
                    overall
                    ForEach(RunPhase.allCases) { phase in chip(phase) }
                }.padding(.vertical,2).padding(.horizontal,2)
            }
            Button {showingHelp.toggle()} label:{
                Label("状态说明",systemImage:"info.circle").fixedSize()
            }.help("查看每种颜色代表什么")
             .accessibilityIdentifier("phase-legend")
             .popover(isPresented:$showingHelp,arrowEdge:.bottom) { meanings }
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
         .help(phase.meaning)
         .accessibilityLabel("\(phase.title)，\(count) 条")
         .accessibilityIdentifier("phase-"+phase.rawValue)
         .accessibilityAddTraits(s ? .isSelected : [])
    }
    private var meanings:some View {
        VStack(alignment:.leading,spacing:10) {
            Text("状态颜色说明").font(.headline)
            Text("点击状态筛选，再点一次恢复全部。").foregroundStyle(.secondary)
            Divider()
            ForEach(RunPhase.allCases) { phase in
                HStack(alignment:.top,spacing:8) {
                    Image(systemName:phase.icon).foregroundStyle(phase.tint(scheme)).frame(width:17)
                    Text(phase.title).fontWeight(.semibold).foregroundStyle(phase.tint(scheme))
                        .frame(width:63,alignment:.leading)
                    Text(phase.meaning).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
            }
        }.font(.system(size:12)).padding(16).frame(width:395)
         .accessibilityIdentifier("phase-meanings")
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
    @MainActor static func target(_ p: Profile, _ home: URL) -> Target? {
        let root=profileHome(p,home)
        let lock=p.id == "C" ? root.appendingPathComponent("launcher.pid") :
            root.appendingPathComponent("app/SingletonLock")
        let fm=FileManager.default
        let raw: String?
        if p.id == "C" {
            guard let attrs=try? fm.attributesOfItem(atPath:lock.path),attrs[.type] as? FileAttributeType == .typeRegular,
                  ((attrs[.size] as? NSNumber)?.intValue ?? 99) < 48
            else { return nil }
            raw=(try? String(contentsOf:lock,encoding:.utf8))?.trimmingCharacters(in:.whitespacesAndNewlines)
        } else {
            if let link=try? fm.destinationOfSymbolicLink(atPath:lock.path) { raw=lockPID(link).map(String.init) } else { raw=nil }
        }
        guard let raw,let pid=Int32(raw),pid>1,
              let app=NSRunningApplication(processIdentifier:pid),!app.isTerminated,
              app.bundleIdentifier==nativeBundle,
              let name=app.bundleURL?.lastPathComponent,
              (p.id == "C" ? name == "WorkBuddy-C.app" : name == "WorkBuddy.app"),
              let bundle=app.bundleURL
        else { return nil }
        var path=[CChar](repeating:0,count:4096)
        let got=path.withUnsafeMutableBytes { buddyPIDPath(pid,$0.baseAddress,UInt32($0.count)) }
        let expected=bundle.appendingPathComponent("Contents/MacOS/Electron").resolvingSymlinksInPath().path
        guard got>0, URL(fileURLWithPath:String(cString:path)).resolvingSymlinksInPath().path==expected else { return nil }
        var kernel=kinfo_proc(); var size=MemoryLayout<kinfo_proc>.stride
        var selector:[Int32]=[CTL_KERN,KERN_PROC,KERN_PROC_PID,pid]
        guard sysctl(&selector,4,&kernel,&size,nil,0)==0,size>0 else { return nil }
        var info=stat()
        guard lstat(lock.path,&info)==0 else { return nil }
        let stamp=Int64(info.st_mtimespec.tv_sec)
        let born=Int64(kernel.kp_proc.p_starttime.tv_sec)
        guard born>0,abs(stamp-born)<180 else { return nil }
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
            if n == -1743 { return "macOS 未授权 BuddyDesk 控制 WorkBuddy。请检查「系统设置 → 隐私与安全性 → 自动化」。" }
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
           (x["providerData"] as? [String:Any])?["startsNewUserRequest"] as? Bool != false,prompt.map({ at >= $0 }) ?? true {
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

@MainActor final class DeskModel: ObservableObject {
    static let defaultBuckets: Set<Bucket> = [.lastHour, .oneToThree, .threeToFive, .fiveToTwelve]
    @Published var profile: Profile
    @Published var snapshots: [Profile: Snapshot] = [:]
    @Published var search: [Profile: String] = [:]
    @Published var openBuckets: [Profile: Set<Bucket>] = [:]
    @Published var phases: [Profile: RunPhase] = [:]
    @Published var readFilters:[Profile:ReadMark]=[:]
    @Published var busy = false
    @Published var lastRefresh: Date?
    @Published var shade: Shade
    @Published var actionNotice: String?
    @Published var jumpBusy=false
    let home: URL
    let defaults: UserDefaults?
    private var watch:LogWatch?
    private var metadataTimer:Timer?
    private struct MetadataStamp:Equatable {
        let db:Schedules.Stamp?
        let wal:Schedules.Stamp?
    }
    private var metadataStamps:[Profile:MetadataStamp]=[:]
    private func checkMetadataChanges() {
        var changed=Set<Profile>()
        for profile in Profile.supported {
            let base=home.appendingPathComponent(profile.directory).appendingPathComponent("workbuddy.db").path
            let stamp=MetadataStamp(db:Schedules.stamp(base),wal:Schedules.stamp(base+"-wal"))
            if let prior=metadataStamps.updateValue(stamp,forKey:profile), prior != stamp {changed.insert(profile)}
            if snapshots[profile]?.runningNeedsRetry==true || snapshots[profile]?.readNeedsRetry==true {changed.insert(profile)}
        }
        enqueue(changed)
    }
    private var debounce:Task<Void,Never>?
    private var pending=Set<Profile>()
    private var liveClients:[Profile:SessionJump.Target]=[:]
    init(home: URL, defaults: UserDefaults? = .standard) {
        self.home = home; self.defaults = defaults
        profile = Profile.supported.first { $0.id == defaults?.string(forKey:"selectedProfile") } ?? Profile.supported[0]
        shade = Shade(rawValue: defaults?.string(forKey:"boardTheme") ?? "") ?? .system
    }
    func choose(_ p: Profile) {
        profile = p
        defaults?.set(p.id,forKey:"selectedProfile")
    }
    func setShade(_ s: Shade) { shade = s; defaults?.set(s.rawValue,forKey:"boardTheme") }
    func phase(_ card: Session) -> RunPhase {
        guard card.status == .running else{return card.status}
        guard let live=liveClients[profile],!live.app.isTerminated else{return .unknown}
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
        watch=LogWatch(root:home) { [weak self] ids in
            Task { @MainActor in
                guard let self else {return}
                self.enqueue(Set(Profile.supported.filter{ids.contains($0.id)}))
            }
        }
    }
    private func enqueue(_ profiles:Set<Profile>) {
        pending.formUnion(profiles)
        guard debounce == nil, !busy, !pending.isEmpty else {return}
        debounce=Task { [weak self] in
            try? await Task.sleep(nanoseconds:100_000_000)
            guard let self else {return}
            self.debounce=nil
            self.runPending()
        }
    }
    func jump(_ card: Session, in p: Profile) {
        guard !jumpBusy, profile == p,
              let url=SessionJump.nativeURL(card.id),
              let current=snapshots[p]?.sessions.first(where:{$0.id==card.id}),current.id==card.id
        else { actionNotice="无法确认这张卡片的来源，未跳转。";return }
        guard let target=SessionJump.target(p,home) else {
            actionNotice="找不到 \(p.label) 的可靠运行身份，请先打开该 WorkBuddy 实例。";return
        }
        jumpBusy=true; actionNotice=nil
        let pid=target.pid
        Task {
            let problem=await Task.detached(priority:.userInitiated) { SessionJump.deliver(url,to:pid) }.value
            jumpBusy=false
            if let problem { actionNotice=problem; return }
            guard SessionJump.target(p,home)?.pid==pid else {
                actionNotice="目标实例已变化，不能确认跳转。"; return
            }
        }
    }
    func fastFallback() {
        if defaults != nil && watch == nil { enqueue([profile]) }
    }
    func refresh() {
        guard defaults != nil else {return}
        pending.formUnion(Profile.supported)
        runPending()
    }
    private func runPending() {
        guard !busy, !pending.isEmpty else {return}
        let requested=pending
        pending.removeAll()
        busy = true
        let home = self.home
        let previous=snapshots
        Task {
            let data = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: requested.map { ($0, History.snapshot(for: $0, at: home,
                    cachedSchedules:previous[$0]?.scheduleCache, cachedLogs:previous[$0]?.logCache ?? [:],
                    cachedTitles:previous[$0]?.nativeTitles,priorWorking:previous[$0])) })
            }.value
            var clients:[Profile:SessionJump.Target]=[:]
            for p in Profile.supported {clients[p]=SessionJump.target(p,home)}
            liveClients=clients
            snapshots.merge(data){_,new in new}; busy=false; lastRefresh=Date()
            enqueue([])
            if ProcessInfo.processInfo.environment["BUDDYDESK_LIVE_CHECK"]=="1" {
                let w=NSApplication.shared.windows.first { $0.title=="BuddyDesk" && $0.isVisible }
                let counts=Profile.supported.map { p in "\(p.id):\(snapshots[p]?.sessions.count ?? 0)" }.joined(separator:",")
                let open=Profile.supported.filter { SessionJump.target($0,home) != nil }.map(\.id).joined(separator:",")
                let grouped=Profile.supported.map { p in
                    let sessions=snapshots[p]?.sessions ?? []
                    let buckets=Dictionary(grouping:sessions){Bucket.of($0.boardTime,now:Date())}
                    return "\(p.id):\(sessions.filter{$0.schedule != nil}.count)/\(buckets.values.flatMap{BoardEntry.inBucket($0)}.filter{$0.grouped}.count)"
                }.joined(separator:",")
                let phases=Profile.supported.map { p in "\(p.id):\(snapshots[p]?.sessions.filter{$0.status == .running}.count ?? 0)/\(snapshots[p]?.sessions.filter{$0.status == .completed}.count ?? 0)" }.joined(separator:",")
                let renames=Profile.supported.map { p in "\(p.id):\(snapshots[p]?.nativeTitles?.titles.count ?? 0)" }.joined(separator:",")
                print("NATIVE_TITLES \(renames)")
                print("BUDDYDESK_LIVE running/completed=\(phases)")
                print("BUDDYDESK_LIVE version=0.6.1 visible=\(w != nil) sessions=\(counts) matchedScheduled/stacks=\(grouped) routedProfiles=\(open)")
                fflush(stdout)
            }
        }
    }
}
struct DeskView: View {
    @ObservedObject var vm: DeskModel
    @Environment(\.colorScheme) private var systemScheme
    @State private var anchor = Date()
    @State private var burst:BurstSelection?
    @FocusState private var stackFocus:String?
    let timer = Timer.publish(every: 15, on:.main, in:.common).autoconnect()
    let fallbackTimer = Timer.publish(every: 0.35, on:.main, in:.common).autoconnect()
    private var theme: ColorScheme { vm.shade == .system ? systemScheme : vm.shade == .dark ? .dark : .light }
    var body: some View {
        let selected=vm.profile
        let snap=vm.snapshots[selected]
        let all=snap?.sessions ?? []
        let content=matching(all, selected)
        return VStack(spacing:0) {
            tabs
            Divider()
            toolbar(all, filtered:content, selected:selected)
            Divider()
            if let notice=vm.actionNotice {
                HStack {
                    Image(systemName:"link").foregroundStyle(.secondary)
                    Text(notice).font(.system(size:12))
                    Spacer()
                    Button {vm.actionNotice=nil} label:{Image(systemName:"xmark")}.buttonStyle(.plain).help("关闭提示")
                }.padding(.horizontal,Theme.margin).padding(.vertical,7)
                Divider()
            }
            board(all, filtered:content, selected:selected, accessible:snap?.accessible)
                .id(selected.id)
            Divider()
            HStack(spacing:8) {
                Image(systemName: snap?.accessible == true ? "externaldrive" : "externaldrive.badge.exclamationmark")
                Text(snap == nil ? "读取中" : snap?.accessible == true ? "本地只读 · \(snap?.scannedFiles ?? 0) 个日志" : "数据目录不可读")
                if let n=snap?.truncatedFiles,n>0 { Text("· \(n) 个长日志仅扫描首尾") }
                Spacer()
                if let d=vm.lastRefresh { Text("更新 \(d.formatted(date:.omitted,time:.shortened))") }
                Text("仅显示可验证的状态 · 跳转按实例定位")
            }.font(.system(size:11)).foregroundStyle(.secondary)
                .padding(.horizontal,Theme.margin).frame(height:26)
        }
        .allowsHitTesting(burst == nil).accessibilityHidden(burst != nil)
        .overlay {
            if let burst {
                BurstView(selection:updatedBurst(burst),phase:vm.phase,close:{closeBurst()},open:{ run in
                    closeBurst(); vm.jump(run,in:burst.profile)
                }).id(burst.id).zIndex(1)
            }
        }
        .coordinateSpace(name:"BuddyDeskBoard")
        .onChange(of:selected) { _ in burst=nil }
        .frame(minWidth: 640,minHeight: 420)
        .background(Theme.hex(theme == .dark ? 0x12161C : 0xF7F8FA))
        .environment(\.colorScheme,theme)
        .onAppear { vm.startWatching(); vm.refresh() }
        .onReceive(timer) { anchor=$0; vm.refresh() }
        .onReceive(fallbackTimer) { _ in vm.fastFallback() }
    }
    private func updatedBurst(_ burst:BurstSelection)->BurstSelection {
        guard let sessions=vm.snapshots[burst.profile]?.sessions else{return burst}
        let current=Dictionary(uniqueKeysWithValues:sessions.map{($0.id,$0)})
        var updated=burst
        updated.entry=BoardEntry(runs:burst.entry.runs.map{current[$0.id] ?? $0})
        return updated
    }
    private func closeBurst() {
        guard let opened=burst else { return }
        burst=nil
        stackFocus="\(opened.bucket.rawValue):\(opened.entry.id)"
    }
    var tabs: some View {
        HStack(spacing:12) {
            Label("BuddyDesk",systemImage:"square.grid.2x2").font(.system(size:12,weight:.semibold))
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:4) {
                    ForEach(Profile.supported) { p in
                            Button { vm.choose(p) } label: {
                            HStack(spacing:6) {
                                Circle().fill(vm.snapshots[p]?.accessible == true ? Theme.hex(0x22A06B) : Theme.hex(0x94A3B8)).frame(width:6,height:6)
                                Text(p.label).fontWeight(p==vm.profile ? .semibold : .regular)
                            }.padding(.horizontal,11).frame(height:28)
                                .background(p==vm.profile ? Color.primary.opacity(0.075) : .clear,in:RoundedRectangle(cornerRadius:6))
                        }.buttonStyle(.plain)
                        .help(vm.snapshots[p]?.accessible == true ? "本地数据可读；不代表客户端已在线" : "本地数据不可用或未扫描")
                    }
                }
            }
            Menu { ForEach(Shade.allCases) { s in Button(s.title) { vm.setShade(s) } } }
            label: { Image(systemName:"circle.lefthalf.filled") }
                .menuStyle(.borderlessButton).fixedSize().help("切换深浅主题")
        }.font(.system(size:12)).padding(.horizontal,Theme.margin).frame(height:32)
    }
    func matching(_ all:[Session],_ selected:Profile)->[Session] {
        let needle=vm.search[selected, default:""].trimmingCharacters(in:.whitespacesAndNewlines)
        return all.filter { item in
            (needle.isEmpty || item.title.localizedCaseInsensitiveContains(needle) || item.workspace.localizedCaseInsensitiveContains(needle)) &&
            (vm.phases[selected].map { vm.phase(item)==$0 } ?? true) &&
            (vm.readFilters[selected].map { item.readMark == $0 } ?? true)
        }
    }
    func toolbar(_ all:[Session],filtered:[Session],selected:Profile)->some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:8) {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索当前实例的会话或工作区",text:Binding(get:{ vm.search[selected, default:""] },set:{ vm.search[selected]=$0 })).frame(maxWidth:240)
                Spacer()
                readingMenu(all,selected:selected)
                Button("全部展开") { vm.openBuckets[selected]=Set(Bucket.allCases) }
                Button("全部折叠") { vm.openBuckets[selected]=[] }
            }
            HStack(spacing:10) {
                StatusLegend(counts:phaseCounts(all),selected:vm.phases[selected],active:!all.isEmpty) {
                    vm.phases[selected]=$0
                }
                Text("共 \(all.count) · 匹配 \(filtered.count)")
                    .monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }
        }.font(.system(size:12)).padding(.horizontal,Theme.margin).padding(.vertical,8)
    }
    private func readingMenu(_ all:[Session],selected:Profile)->some View {
        let unread=all.filter{$0.readMark == .unread}.count
        let read=all.filter{$0.readMark == .seen}.count
        return Menu {
            Button("全部阅读状态") {vm.readFilters[selected]=nil}
            Button("未读 · \(unread)") {vm.readFilters[selected] = .unread}
            Button("已读 · \(read)") {vm.readFilters[selected] = .seen}
        } label: {
            Label(vm.readFilters[selected].map { "仅" + $0.title } ?? "未读 \(unread)",systemImage:"envelope")
        }.fixedSize().accessibilityIdentifier("reading-filter")
         .help("只同步 WorkBuddy；已读仅统计已确认清除未读标记的会话")
    }
    private func phaseCounts(_ sessions:[Session])->[RunPhase:Int] {
        sessions.reduce(into:[:]) { $0[vm.phase($1),default:0] += 1 }
    }
    func board(_ all:[Session],filtered:[Session],selected:Profile,accessible:Bool?)->some View {
        let total=Dictionary(grouping:all) { Bucket.of($0.boardTime,now:anchor) }
        let matching=Dictionary(grouping:filtered) { Bucket.of($0.boardTime,now:anchor) }
        return ScrollView {
            LazyVStack(alignment:.leading,spacing:12) {
                if accessible != true {
                    Text(accessible == nil ? "正在读取会话…" : "当前实例的数据目录不可读。")
                        .foregroundStyle(.secondary).padding(.vertical,10)
                }
                ForEach(Bucket.allCases,id:\.rawValue) { b in
                    section(b,items:total[b] ?? [],shown:matching[b] ?? [],selected:selected)
                }
            }.padding(.horizontal,Theme.margin).padding(.vertical,10)
        }
    }
    func section(_ b:Bucket,items:[Session],shown:[Session],selected:Profile)->some View {
        let opened=vm.openBuckets[selected,default:DeskModel.defaultBuckets].contains(b)
        return VStack(alignment:.leading,spacing:7) {
            HStack(spacing:10) {
                Button {
                    var set=vm.openBuckets[selected,default:DeskModel.defaultBuckets]
                    if opened {set.remove(b)}else{set.insert(b)}
                    vm.openBuckets[selected]=set
                } label: {
                    HStack(spacing:8) {
                        Image(systemName:opened ? "chevron.down" : "chevron.right").frame(width:10)
                        Text(b.label).font(.system(size:14,weight:.semibold))
                        Text(b.range).font(.caption).foregroundStyle(.secondary)
                        Text("\(items.count) 条").monospacedDigit().foregroundStyle(.secondary)
                        if shown.count != items.count { Text("\(shown.count) 匹配").foregroundStyle(.secondary) }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.font(.system(size:11)).frame(minHeight:31)
            if opened {
                if shown.isEmpty { Text("暂无匹配会话").font(.system(size:11)).foregroundStyle(.secondary).padding(.bottom,3) }
                else {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:Theme.cardMin,maximum:Theme.cardMax),spacing:Theme.spacing,alignment:.leading)],alignment:.leading,spacing:Theme.spacing) {
                        ForEach(BoardEntry.inBucket(shown)) { entry in
                            if entry.grouped {
                                GeometryReader { g in
                                    Button {
                                        burst=BurstSelection(entry:entry,origin:g.frame(in:.named("BuddyDeskBoard")),profile:selected,bucket:b)
                                    } label:{ StackCard(entry:entry) }
                                    .buttonStyle(.plain).focusable().focused($stackFocus,equals:"\(b.rawValue):\(entry.id)")
                                    .accessibilityLabel("\(entry.title)，\(entry.runs.count) 次定时运行")
                                    .accessibilityIdentifier("schedule-stack")
                                    .help("展开运行卡片")
                                }.frame(height:105)
                            } else {
                                let card=entry.runs[0]
                                Button { vm.jump(card,in:selected) } label: {
                                    SessionCard(card:card,phase:vm.phase(card))
                                }.buttonStyle(.plain).disabled(vm.jumpBusy)
                                  .help("在 \(selected.label) 的 WorkBuddy 打开：\(card.title)")
                            }
                        }
                    }
                }
            }
            Divider()
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
struct SessionCard: View {
    @Environment(\.colorScheme) private var scheme
    @State private var hovering=false
    let card:Session
    let phase:RunPhase
    var wide:Bool=false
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
                statusLabel
                Spacer()
                if card.readMark != .unverified { ReadPill(mark:card.readMark) }
                Image(systemName:"arrow.up.right.square").foregroundStyle(.secondary)
            }.font(.system(size:11,weight:.medium))
            Text(card.title).font(.system(size:13,weight:.semibold))
                .lineLimit(2).help(card.title)
            Spacer(minLength:0)
            HStack(spacing:5) {
                Image(systemName:"folder")
                Text(card.workspace).lineLimit(1).help(card.workspace)
                Spacer(minLength:5)
                Text(card.boardTime.formatted(date:.abbreviated,time:.shortened)).monospacedDigit()
            }.font(.system(size:11)).foregroundStyle(.secondary)
        }.padding(11)
        .frame(maxWidth:wide ? .infinity : Theme.cardMax).frame(height:105)
        .background(Theme.hex(scheme == .dark ? 0x1B222C : 0xFFFFFF),in:RoundedRectangle(cornerRadius:7))
        .background(.clear)
        .overlay { RoundedRectangle(cornerRadius:7).fill(phase.color.opacity(hovering ? 0.065 : 0.04)).allowsHitTesting(false) }
        .overlay {
            RoundedRectangle(cornerRadius:7).strokeBorder(emphasis.map {Theme.hex($0.border)} ?? phase.tint(scheme).opacity(0.65),
                style:StrokeStyle(lineWidth:1,dash:phase == .unknown ? [5,3] : []))
                .allowsHitTesting(false)
        }
        .onHover { hovering=$0 }
    }
}
@MainActor final class DeskDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var menuItem: NSStatusItem?
    var board: DeskModel?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let vm = DeskModel(home: FileManager.default.homeDirectoryForCurrentUser)
        board = vm
        let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        created.title = "BuddyDesk"
        created.contentView = NSHostingView(rootView: DeskView(vm: vm))
        created.isReleasedWhenClosed = false
        created.center()
        window = created
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.title = "Buddy"
        let menu = NSMenu()
        for (i, p) in Profile.supported.enumerated() {
            let item = NSMenuItem(title: "打开 \(p.label)", action: #selector(showProfile(_:)), keyEquivalent: "")
            item.tag = i
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 BuddyDesk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApplication.shared
        menu.addItem(quit)
        status.menu = menu
        menuItem = status
        show()
    }
    @objc func showProfile(_ sender: NSMenuItem) {
        guard Profile.supported.indices.contains(sender.tag) else { return }
        board?.choose(Profile.supported[sender.tag])
        show()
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
if CommandLine.arguments.contains("--self-test") {
    check(RunPhase.allCases.filter{$0.emphasis(.light) != nil} == [.completed,.waiting] &&
          RunPhase.allCases.filter{$0.emphasis(.dark) != nil} == [.completed,.waiting],
          "only Completed and Waiting are restyled")
    check(RunPhase.completed.emphasis(.light)?.fill==0xDCEFE3 && RunPhase.waiting.emphasis(.light)?.fill==0xF7E4C1 &&
          RunPhase.completed.emphasis(.dark)?.fill==0x224736 && RunPhase.waiting.emphasis(.dark)?.fill==0x513818,
          "same four background colors as approved demo")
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
    check(Schedules.load(dbURL,sessionIDs:realIDs)==nil,"active WAL rejected instead of reading incomplete data")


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

        check(model.snapshots[b]?.sessions.first?.readMark == .unverified, "old/default zero is not evidence that a session was opened")
        apply("UPDATE sessions SET unread=1 WHERE id='same';")
        let tUnread=ProcessInfo.processInfo.systemUptime
        check(wait(1){model.snapshots[b]?.sessions.first?.readMark == .unread},"committed WorkBuddy unread row appears without clicking BuddyDesk")
        let unreadMS=(ProcessInfo.processInfo.systemUptime-tUnread)*1000
        check(model.snapshots[a]?.sessions.first?.readMark == .unverified,"same ID in another instance remains unverified")
        apply("UPDATE sessions SET unread=0 WHERE id='same';")
        let tSeen=ProcessInfo.processInfo.systemUptime
        check(wait(1){model.snapshots[b]?.sessions.first?.readMark == .seen},"clearing WorkBuddy flag independently flips same card to read")
        let seenMS=(ProcessInfo.processInfo.systemUptime-tSeen)*1000
        print(String(format:"READ_SYNC_LATENCY unread=%.0fms seen=%.0fms",unreadMS,seenMS))
        check(Schedules.stamp(log.path)==original,"read sync did not require a JSONL change")
        apply("UPDATE sessions SET last_activity_at=last_activity_at+1 WHERE id='same';")
        check(wait(1){model.snapshots[b]?.sessions.first?.readMark == .unverified},"do not carry the read mark into newer content")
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
        let all=offsets.enumerated().map { i,age in Session(id:"fixture-\(i)",workspace:["BuddyDesk","项目交付","测试台"][i%3],title:titles[i%titles.count],time:now.addingTimeInterval(-age*3600),status:RunPhase.allCases[i%RunPhase.allCases.count]) }
        vm.snapshots[p]=Snapshot(sessions:all,accessible:true,truncatedFiles:0,scannedFiles:all.count)
        for (w,h) in [(2560,1440),(1920,1080),(1440,900),(1280,800),(1024,768)] {
            for shade in [Shade.light,Shade.dark] {
                vm.shade=shade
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
                let file=output.appendingPathComponent("BuddyDesk-\(shade.rawValue)-\(w)x\(h)-fixture.png")
                try png.write(to:file)
                print("RENDER: \(file.lastPathComponent) \(rep.pixelsWide)x\(rep.pixelsHigh)")
            }
        }
    }
} else if CommandLine.arguments.contains("--route-diagnostics") {
    MainActor.assumeIsolated {
        let home=FileManager.default.homeDirectoryForCurrentUser
        for p in Profile.supported {
            let target=SessionJump.target(p,home)
            print("ROUTE \(p.id): \(target == nil ? "unverified" : "verified_pid")")
        }
    }
} else if CommandLine.arguments.contains("--smoke") {
    let home = FileManager.default.homeDirectoryForCurrentUser
    for p in Profile.supported {
        let s = History.snapshot(for: p, at: home)
        let statuses=Dictionary(grouping:s.sessions,by:{$0.status}).map { "\($0.key.rawValue)=\($0.value.count)" }.sorted().joined(separator:",")
        let titles=s.sessions.filter{$0.hasDisplayTitle}.count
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
