import AppKit
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum ChatGPTPrivateLink {
    static let prefix="https://chatgpt.com/c/"
    static func id(_ input:String)->String? {
        guard input.utf8.count<=512 else{return nil}
        let raw=input.trimmingCharacters(in:.whitespacesAndNewlines)
        guard raw.hasPrefix(prefix) else{return nil}
        let suffix=String(raw.dropFirst(prefix.count))
        guard suffix.utf8.count==36,let uuid=UUID(uuidString:suffix),
              suffix.lowercased()==uuid.uuidString.lowercased() else{return nil}
        return uuid.uuidString.lowercased()
    }
    static func url(_ id:String)->URL? {
        guard Self.id(prefix+id)==id else{return nil}
        return URL(string:prefix+id)
    }
}

struct ChatGPTBookmark: Identifiable, Codable, Equatable, Sendable {
    let id:String,title:String,addedAtMs:Int64
    var addedAt:Date { Date(timeIntervalSince1970:Double(addedAtMs)/1000) }
    var row:ConversationRow {
        .init(id:id,title:title,updated:addedAt,source:.chatGPT,pinnedPrivateLink:true)
    }
}

struct ChatGPTBookmarkStore {
    enum Issue:Error {case invalidLink, duplicate, invalidStore, limit, missing}
    let home:URL
    private var root:URL {home.appendingPathComponent("Library/Application Support/BuddyDesk")}
    private var directory:URL {root.appendingPathComponent("PrivateLinks")}
    var file:URL {directory.appendingPathComponent("chatgpt-links.json")}
    private static let sizeLimit=128*1024
    private static let countLimit=200

    func load()->Result<[ChatGPTBookmark],Error> {
        Result {
            guard ConversationFiles.stamp(file) != nil else{return []}
            guard ConversationFiles.isOwned(directory,directory:true,privateOnly:true),
                  ConversationFiles.isOwned(root,directory:true) else{throw Issue.invalidStore}
            let fd=open(file.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)
            guard fd>=0 else{throw Issue.invalidStore}
            let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer{try? handle.close()}
            var meta=stat()
            guard fstat(fd,&meta)==0,meta.st_uid==geteuid(),meta.st_nlink==1,
                  meta.st_mode&S_IFMT==S_IFREG,meta.st_mode&0o077==0,
                  meta.st_size>0,meta.st_size<=Self.sizeLimit,
                  let bytes=try handle.read(upToCount:Self.sizeLimit+1),bytes.count==meta.st_size,
                  let json=(try? JSONSerialization.jsonObject(with:bytes)) as? [String:Any],
                  Set(json.keys)==Set(["version","links"]),json["version"] as? Int==1,
                  let values=json["links"] as? [[String:Any]],values.count<=Self.countLimit
            else{throw Issue.invalidStore}
            var links:[ChatGPTBookmark]=[],used:Set<String>=[]
            for value in values {
                guard Set(value.keys)==Set(["id","title","addedAtMs"]),
                      let id=value["id"] as? String,ChatGPTPrivateLink.url(id) != nil,
                      used.insert(id).inserted,let title=value["title"] as? String,title==Self.alias(title),
                      let ms=value["addedAtMs"] as? Int64,History.date(NSNumber(value:ms)) != nil else{throw Issue.invalidStore}
                links.append(.init(id:id,title:title,addedAtMs:ms))
            }
            return links.sorted { $0.addedAtMs==$1.addedAtMs ? $0.id<$1.id : $0.addedAtMs > $1.addedAtMs }
        }
    }
    private static func alias(_ proposed:String)->String {
        let clean=ConversationRow.cleanName(String(proposed.prefix(64)),source:.chatGPT)
        return clean == "未命名的 ChatGPT 会话" ? "ChatGPT 会话" : clean
    }
    func adding(_ supplied:String,alias:String,now:Date=Date()) throws -> [ChatGPTBookmark] {
        guard let id=ChatGPTPrivateLink.id(supplied) else{throw Issue.invalidLink}
        var links=try load().get()
        guard !links.contains(where:{$0.id==id}) else{throw Issue.duplicate}
        guard links.count<Self.countLimit else{throw Issue.limit}
        links.insert(.init(id:id,title:Self.alias(alias),addedAtMs:TaskReportEvent.ms(now)),at:0)
        try save(links);return links
    }
    func removing(_ id:String) throws -> [ChatGPTBookmark] {
        let original=try load().get(),links=original.filter{$0.id != id}
        guard links.count<original.count else{throw Issue.missing}
        if links.isEmpty {
            guard ConversationFiles.isOwned(file,privateOnly:true),unlink(file.path)==0 else{throw Issue.invalidStore}
        } else {try save(links)}
        return links
    }
    private func save(_ links:[ChatGPTBookmark]) throws {
        let fm=FileManager.default
        for dir in [root,directory] {
            if ConversationFiles.stamp(dir)==nil {
                try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            }
            guard ConversationFiles.isOwned(dir,directory:true,privateOnly:dir==directory) else{throw Issue.invalidStore}
        }
        guard ConversationFiles.stamp(file)==nil || ConversationFiles.isOwned(file,privateOnly:true) else{throw Issue.invalidStore}
        let data=try JSONSerialization.data(withJSONObject:["version":1,"links":
            links.map{ ["id":$0.id,"title":$0.title,"addedAtMs":$0.addedAtMs] as [String:Any] }])
        guard data.count<=Self.sizeLimit else{throw Issue.limit}
        let temp=directory.appendingPathComponent(".link-"+UUID().uuidString)
        let fd=open(temp.path,O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW|O_CLOEXEC,mode_t(0o600))
        guard fd>=0 else{throw Issue.invalidStore}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{try? handle.close();_=unlink(temp.path)}
        try handle.write(contentsOf:data)
        try handle.synchronize()
        try handle.close()
        guard rename(temp.path,file.path)==0 else{throw Issue.invalidStore}
    }
}

struct ChatGPTBookmarkSheet:View {
    @ObservedObject var monitor:ConversationMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var link=""
    @State private var alias=""
    @State private var notice:String?
    @State private var targeted=false

    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Label("ChatGPT 会话链接",systemImage:"link").font(.headline)
                Spacer()
                Button("关闭"){dismiss()}.keyboardShortcut(.cancelAction)
            }
            Text("粘贴或拖入浏览器地址栏里的私有会话链接。请勿使用「分享」生成的链接。只保存你的本机别名，状态显示未知。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            TextField("https://chatgpt.com/c/…",text:$link)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("chatgpt-bookmark-url")
                .overlay(RoundedRectangle(cornerRadius:5).strokeBorder(Color.accentColor.opacity(targeted ? 0.85 : 0),lineWidth:2)
                    .allowsHitTesting(false))
                .onDrop(of:[UTType.url,.plainText],isTargeted:$targeted,perform:receive)
            HStack {
                TextField("本机名称（可选）",text:$alias).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("chatgpt-bookmark-alias")
                Button("添加链接",action:add).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("chatgpt-bookmark-save")
                    .disabled(link.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
            if let notice {Text(notice).font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("chatgpt-bookmark-notice")}
            Divider()
            if monitor.chatGPTBookmarks.isEmpty {
                Text("没有保存的链接").font(.callout).foregroundStyle(.secondary).padding(.vertical,12)
            } else {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        ForEach(monitor.chatGPTBookmarks) { entry in
                            HStack {
                                VStack(alignment:.leading,spacing:3) {
                                    Text(entry.title).lineLimit(1)
                                    BoardTimestampText(date:entry.addedAt,prefix:"加入于 ")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("打开"){monitor.open(entry.row)}
                                Button("移除",role:.destructive) {notice=monitor.removeChatGPTBookmark(entry.id)}
                                    .accessibilityIdentifier("chatgpt-bookmark-remove")
                            }.padding(.vertical,4)
                        }
                    }
                }.frame(maxHeight:190)
            }
            Text("打开时交给系统默认浏览器，需要在浏览器里登录有权访问该会话的账号。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.padding(20).frame(width:510)
    }

    private func add() {
        notice=monitor.addChatGPTBookmark(link,alias:alias)
        if notice==nil {link="";alias=""}
    }

    private func receive(_ items:[NSItemProvider])->Bool {
        guard let item=items.first,items.count==1 else{return false}
        if item.canLoadObject(ofClass:NSURL.self) {
            _ = item.loadObject(ofClass:NSURL.self) { value,_ in
                guard let url=value as? NSURL, let raw=url.absoluteString,raw.utf8.count<=512 else{return}
                Task { @MainActor in link=raw;notice=nil }
            }
            return true
        }
        if item.canLoadObject(ofClass:NSString.self) {
            _ = item.loadObject(ofClass:NSString.self) { value,_ in
                guard let raw=value as? String,raw.utf8.count<=512 else{return}
                Task { @MainActor in link=raw;notice=nil }
            }
            return true
        }
        return false
    }
}
