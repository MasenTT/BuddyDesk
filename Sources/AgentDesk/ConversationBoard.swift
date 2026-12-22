import SwiftUI
import AppKit
import Foundation
import Security
import UniformTypeIdentifiers

struct ConversationScan: Sendable {
    typealias Generation = [ConversationFiles.Stamp?]
    var inputs: [ConversationSource:Generation] = [:]
    var snapshots: [ConversationSource:ConversationSnapshot] = [:]

    // Poll only metadata, on a utility queue. Do not run a query on every tick.
    static func perform(home: URL, enabled: Set<ConversationSource>, previous: [ConversationSource:Generation],
                        now: Date) -> Self {
        var result = Self()
        for source in enabled where source != .workBuddy {
            let paths = ConversationFiles.paths(source, home:home)
            let before = paths.map(ConversationFiles.stamp)
            if before == previous[source] { continue }
            let snapshot = ConversationFiles.load(source, home:home, now:now)
            guard before == paths.map(ConversationFiles.stamp) else { continue }
            if snapshot.mode != .readingError { result.inputs[source] = before }
            result.snapshots[source] = snapshot
        }
        return result
    }
}

@MainActor final class ConversationMonitor: ObservableObject {
    @Published private(set) var snapshots: [ConversationSource:ConversationSnapshot] = [:]
    @Published var message: String?
    @Published private(set) var chatGPTBookmarks:[ChatGPTBookmark]=[]
    @Published var showChatGPTBookmarks=false
    private var bookmarkStore:ChatGPTBookmarkStore {ChatGPTBookmarkStore(home:home)}

    @Published private(set) var verifiedChatGPTClient=false
    private var lastClientCheck:TimeInterval = -.infinity
    private let home: URL
    private let defaults: UserDefaults?
    private let fixtureMode:Bool
    private let legacyDotSnapshot:Bool
    private var generations: [ConversationSource:ConversationScan.Generation] = [:]
    private var generation = 0
    private var working = false
    private var nextRefresh: TimeInterval = 0
    private var enabled: Set<ConversationSource>
    private struct BridgeSlot {
        let generation:UUID
        let listener:LocalConversationBridge
        var lastReceivedUptime:TimeInterval?
        var lastReceived:Date?
    }
    @Published private(set) var bridgeSnapshots:[ConversationSource:ConversationSnapshot]=[:]
    private var bridges:[ConversationSource:BridgeSlot]=[:]
    private var didRestoreBridge=false
    private func taskProvider(_ source:ConversationSource)->TaskReportProvider? {
        legacyDotSnapshot ? nil : TaskReportProvider.forSource(source)
    }
    private func bridgeAllowedKey(_ source:ConversationSource)->String {
        taskProvider(source).map{$0.preferenceStem+".allowed"} ?? "conversationBridge.\(source.id).allowed"
    }
    private func bridgeScopeKey(_ source:ConversationSource)->String {
        taskProvider(source).map{$0.preferenceStem+".scope"} ?? "conversationBridge.\(source.id).scope"
    }

    func restoreConfiguredBridges() {
        guard !didRestoreBridge else{return}
        didRestoreBridge=true
        for source in [ConversationSource.chatGPT,.dot] where enabled.contains(source) &&
                  defaults?.bool(forKey:bridgeAllowedKey(source))==true {
            startBridge(source)
        }
    }

    func startBridge(_ source:ConversationSource) {
        guard !fixtureMode,source.isCloud,enabled.contains(source),bridges[source]==nil else{return}
        let uid=UUID()
        let provider=taskProvider(source)
        if let provider,defaults?.bool(forKey:provider.preferenceStem+".discardPending")==true {
            guard TaskReportJournal.remove(in:home,provider:provider) else {message="未能清除旧任务记录，未重新启用。";return}
            defaults?.removeObject(forKey:provider.preferenceStem+".discardPending")
        }
        let pinned=defaults?.string(forKey:bridgeScopeKey(source))
        do {
            let listener=try LocalConversationBridge(home:home,source:source,expectedAccount:pinned,taskProvider:provider) { [weak self] data,scope in
                Task { @MainActor in
                    guard let self,self.bridges[source]?.generation==uid else{return}
                    self.bridges[source]?.lastReceivedUptime=ProcessInfo.processInfo.systemUptime
                    self.bridges[source]?.lastReceived=Date()
                    if self.defaults?.object(forKey:self.bridgeScopeKey(source))==nil {
                        self.defaults?.set(scope,forKey:self.bridgeScopeKey(source))
                    }
                    self.bridgeSnapshots[source]=data
                }
            }
            bridges[source]=BridgeSlot(generation:uid,listener:listener)
            bridgeSnapshots[source] = listener.initialTaskSnapshot ?? .init(mode:.bridgeWaiting)
            defaults?.set(true,forKey:bridgeAllowedKey(source))
            message=nil
        } catch {
            message=(error as? LocalConversationBridge.Setup)?.text ?? "无法安全启用本机推送。"
        }
    }

    func stopBridge(_ source:ConversationSource) {
        bridges.removeValue(forKey:source)?.listener.stop()
        bridgeSnapshots[source]=nil
        if let provider=taskProvider(source) {
            if TaskReportJournal.remove(in:home,provider:provider) {
                defaults?.removeObject(forKey:provider.preferenceStem+".discardPending")
            } else {
                defaults?.set(true,forKey:provider.preferenceStem+".discardPending")
                message="接收已关闭，但旧记录未能删除。修复本机文件权限后可重新清除。"
            }
        }
        defaults?.removeObject(forKey:bridgeAllowedKey(source))
        defaults?.removeObject(forKey:bridgeScopeKey(source))
        generations[source]=nil
        refresh()
    }

    func closeBridgeSockets() {
        let slots=bridges.values
        bridges.removeAll()
        bridgeSnapshots.removeAll()
        slots.forEach { $0.listener.stop() }
    }

    func revealBridgeConfig(_ source:ConversationSource) {
        guard let slot=bridges[source],
              ConversationFiles.isOwned(slot.listener.descriptor,privateOnly:true) else {
            message="没有可用的本机配对配置。";return
        }
        NSWorkspace.shared.activateFileViewerSelecting([slot.listener.descriptor])
    }

    func expireLiveSources(at uptime:TimeInterval=ProcessInfo.processInfo.systemUptime,now:Date=Date()) {
        for (source,slot) in bridges {
            if let snapshot=bridgeSnapshots[source],snapshot.mode == .taskJournal {
                let cutoff=now.addingTimeInterval(-TaskReportJournal.retainedSeconds)
                let rows=snapshot.rows.filter{$0.updated>=cutoff}
                if rows.count != snapshot.rows.count {
                    bridgeSnapshots[source] = .init(mode:.taskJournal,rows:rows,syncDate:snapshot.syncDate)
                }
                continue
            }
            guard let arrived=slot.lastReceivedUptime,let wall=slot.lastReceived,
                  bridgeSnapshots[source]?.mode == .bridgeLive else {continue}
            let maxWait=LocalConversationWire.silenceTimeout
            if uptime-arrived>=maxWait || now.timeIntervalSince(wall)>=maxWait {
                bridgeSnapshots[source] = .init(mode:.bridgeDisconnected,syncDate:bridgeSnapshots[source]?.syncDate)
            }
        }
    }

    static func key(_ source: ConversationSource) -> String { "conversationMonitor.\(source.id).enabled" }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, defaults: UserDefaults? = .standard,
         fixtureMode:Bool=false,legacyDotSnapshot:Bool=false) {
        self.home = home
        self.defaults = defaults
        self.legacyDotSnapshot=legacyDotSnapshot
        self.fixtureMode=fixtureMode && defaults==nil && home != FileManager.default.homeDirectoryForCurrentUser
        self.enabled = Set(ConversationSource.allCases.filter { source in
            source != .workBuddy && defaults?.object(forKey:Self.key(source)) as? Bool != false
        })
    }
    var unifiedRows:[ConversationRow] {
        let reports=ConversationSource.gptSources.map(status)
        let imported=ConversationSource.gptSources.compactMap{ source in
            (taskProvider(source) != nil && enabled.contains(source) && bridgeSnapshots[source] != nil) ? snapshots[source] : nil
        }
        let links=enabled.contains(.chatGPT) ? chatGPTBookmarks.map(\.row) : []
        return UnifiedConversations.rows(reports+imported+[.init(mode:.feed,rows:links)])
    }
    func loadChatGPTBookmarks() {
        guard !fixtureMode else{return}
        switch bookmarkStore.load() {
        case .success(let records):
            if chatGPTBookmarks != records {chatGPTBookmarks=records}
        case .failure:message="无法安全读取本机 ChatGPT 链接。未加载不合规的记录。"
        }
    }
    func addChatGPTBookmark(_ raw:String,alias:String)->String? {
        guard !fixtureMode else{return "预览不能修改链接。"}
        do { chatGPTBookmarks=try bookmarkStore.adding(raw,alias:alias);return nil }
        catch ChatGPTBookmarkStore.Issue.invalidLink {return "只接受 https://chatgpt.com/c/ 开头、没有附加参数的私有会话链接。"}
        catch ChatGPTBookmarkStore.Issue.duplicate {return "这个会话链接已经在看板里。"}
        catch ChatGPTBookmarkStore.Issue.limit {return "已达本机 200 条链接上限。"}
        catch {return "未能安全保存本机链接，未替换原记录。"}
    }
    func removeChatGPTBookmark(_ id:String)->String? {
        guard !fixtureMode else{return "预览不能修改链接。"}
        do {chatGPTBookmarks=try bookmarkStore.removing(id);return nil}
        catch {return "移除失败；请核对本机链接存储权限。"}
    }

    func refreshLocalClientPresence() {
        guard !fixtureMode,home.path==NSHomeDirectory() else{return}
        let now=ProcessInfo.processInfo.systemUptime
        guard now-lastClientCheck>=30 else{return}
        lastClientCheck=now
        let workspace=NSWorkspace.shared
        let installed=URL(fileURLWithPath:"/Applications/ChatGPT.app",isDirectory:true)
        let candidates=Set([installed,home.appendingPathComponent("Applications/ChatGPT.app")] +
            [workspace.urlForApplication(withBundleIdentifier:"com.openai.codex")].compactMap{$0})
        Task { [weak self] in
            let present=await Task.detached(priority:.utility) {
                candidates.contains { bundle in
                    Bundle(url:bundle)?.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String=="ChatGPT"
                        && Self.verifiedClient(bundle)
                }
            }.value
            self?.verifiedChatGPTClient=present
        }
    }

    var chatGPTWorkBadge:String {
        guard enabled.contains(.chatGPT) else{return "已关闭"}
        return bridgeSnapshots[.chatGPT]?.badge(for:.chatGPT) ?? "未接入"
    }
    func status(_ source: ConversationSource) -> ConversationSnapshot {
        enabled.contains(source) ? (bridgeSnapshots[source] ?? snapshots[source] ?? .init(mode:.checking)) : .init(mode:.disabled)
    }
    // Only used when rendering a synthetic board with an isolated home and no defaults.
    func setFixture(_ snapshot: ConversationSnapshot, for source: ConversationSource) {
        guard defaults == nil, home != FileManager.default.homeDirectoryForCurrentUser else { return }
        snapshots[source] = snapshot
    }
    func setEnabled(_ state: Bool, for source: ConversationSource) {
        guard source != .workBuddy else { return }
        generation += 1
        message = nil
        if state { enabled.insert(source) } else {
            enabled.remove(source)
            stopBridge(source)
        }
        defaults?.set(state, forKey:Self.key(source))
        snapshots[source] = nil
        generations[source] = nil
        refresh()
    }
    func refresh() {
        guard !fixtureMode else{return}
        expireLiveSources()
        guard !working, !enabled.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Periodic revalidation also covers a DB busy at the instant of a write.
        if now >= nextRefresh { generations = [:]; nextRefresh = now + 30 }
        let legacyBridgeSources=bridges.keys.filter{taskProvider($0)==nil}
        let current = generation, last = generations, root = home, active = enabled.subtracting(legacyBridgeSources)
        working = true
        Task { [weak self] in
            let delta = await Task.detached(priority:.utility) {
                ConversationScan.perform(home:root,enabled:active,previous:last,now:Date())
            }.value
            guard let self else { return }
            self.working = false
            guard self.generation == current else { self.refresh(); return }
            for (key,value) in delta.snapshots where self.enabled.contains(key) {
                self.generations[key] = delta.inputs[key]
                if self.snapshots[key] != value { self.snapshots[key] = value }
            }
        }
    }
    func importSnapshot(_ source: ConversationSource) {
        guard source.isCloud, enabled.contains(source) else { return }
        let panel = NSOpenPanel()
        panel.title = "导入 \(source.rawValue) 会话元数据快照"
        panel.prompt = "导入"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "仅接受 AgentDesk 元数据格式（兼容原 BuddyDesk 快照），不要选对话正文或原始导出包。导入将替换本机此来源的快照。"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            try ConversationImport.save(file, source:source, home:home, now:Date())
            message = nil
            generations[source] = nil
            generation += 1
            refresh()
        } catch {
            message = "导入失败：请使用该来源的完整、私有、无正文的元数据快照（最多 2 MB）。原快照未替换。"
        }
    }

    func open(_ row: ConversationRow) {
        let valid:Bool
        if row.pinnedPrivateLink {
            valid=(try? bookmarkStore.load().get().contains(where:{$0.row == row})) == true
        } else if let live=bridgeSnapshots[row.source],live.mode == .bridgeLive {
            expireLiveSources()
            valid=bridgeSnapshots[row.source]?.mode == .bridgeLive && bridgeSnapshots[row.source]?.rows.contains(row)==true
        } else if let last=generations[row.source] {
            valid=ConversationFiles.paths(row.source,home:home).map(ConversationFiles.stamp)==last
                && snapshots[row.source]?.rows.contains(row)==true
        } else {valid=false}
        guard let url = row.destination, row.pinnedPrivateLink || enabled.contains(row.source),valid else {
            message = "会话信息已变化，正在重新核对。"; refresh(); return
        }
        message = nil
        let workspace = NSWorkspace.shared
        if row.source == .chatGPT {
            if !workspace.open(url) { message = "无法打开此 ChatGPT 链接。" }
            return
        }
        guard row.source == .codex, let app = workspace.urlForApplication(toOpen:url),
              Self.verifiedClient(app) else {
            message = "未找到已验证的 Codex / ChatGPT 客户端，未向其他应用发送会话链接。"
            return
        }
        workspace.open([url],withApplicationAt:app,configuration:NSWorkspace.OpenConfiguration()) { [weak self] _,error in
            guard error != nil else { return }
            Task { @MainActor in
                self?.message = "客户端未接受此会话链接。"
            }
        }
    }

    nonisolated static func verifiedClient(_ url: URL) -> Bool {
        var client: SecStaticCode?, req: SecRequirement?
        let rule = #"anchor apple generic and identifier "com.openai.codex" and certificate leaf[subject.OU] = "2DC432GLL2""#
        guard SecStaticCodeCreateWithPath(url as CFURL,[],&client) == errSecSuccess, let client,
              SecRequirementCreateWithString(rule as CFString,[],&req) == errSecSuccess, let req else { return false }
        return SecStaticCodeCheckValidity(client,[],req) == errSecSuccess
    }
}

enum ConversationImport {
    enum Rejected: Error { case invalid }
    static func save(_ file: URL, source: ConversationSource, home: URL, now: Date) throws {
        guard source.isCloud, ConversationFiles.isOwned(file),
              let input = try? FileHandle(forReadingFrom:file) else { throw Rejected.invalid }
        defer { try? input.close() }
        guard let data = try input.read(upToCount:2 * 1024 * 1024 + 1) else { throw Rejected.invalid }
        let parsed = ConversationFiles.parseFeed(data,source:source,now:now)
        guard parsed.mode == .feed, let sync = parsed.syncDate else { throw Rejected.invalid }
        // Re-encode only allowlisted values instead of copying the imported blob.
        func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
        let records: [[String:Any]] = parsed.rows.map { row in
            var record: [String:Any] = ["id":row.id,"title":row.title,"updatedAtMs":millis(row.updated)]
            if row.recordedPhase != .unknown, let observed = row.phaseDate {
                record["status"] = row.recordedPhase.rawValue
                record["statusAtMs"] = millis(observed)
            }
            return record
        }
        let output = try JSONSerialization.data(withJSONObject:[
            "version":1,"source":source.rawValue,"syncedAtMs":millis(sync),"sessions":records
        ] as [String:Any], options:[.sortedKeys])
        guard output.count <= 2 * 1024 * 1024 else { throw Rejected.invalid }
        let dest = source.feed(in:home), folder = dest.deletingLastPathComponent()
        for dir in [folder.deletingLastPathComponent(),folder] {
            if ConversationFiles.stamp(dir) == nil {
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            }
            guard ConversationFiles.isOwned(dir,directory:true) else { throw Rejected.invalid }
        }
        let tmp = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath:tmp.path,contents:nil,attributes:[.posixPermissions:0o600]) else {
            throw Rejected.invalid
        }
        defer { try? FileManager.default.removeItem(at:tmp) }
        let handle = try FileHandle(forWritingTo:tmp)
        try handle.write(contentsOf:output)
        try handle.close()
        guard ConversationFiles.isOwned(tmp,privateOnly:true), rename(tmp.path,dest.path) == 0 else { throw Rejected.invalid }
    }
}

struct LocalBridgeMenu: View {
    @ObservedObject var model:ConversationMonitor
    let source:ConversationSource
    var body:some View {
        let snapshot=model.status(source)
        VStack(alignment:.leading,spacing:10) {
            Label(source.rawValue,systemImage:source.icon).font(.headline)
            Text(snapshot.details(for:source)).font(.system(size:12)).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("gpt-source-details-"+source.id)
            if source.isCloud && model.verifiedChatGPTClient {
                Text("已识别本机 ChatGPT 客户端。安装客户端不授予读取 ChatGPT 或 Dot 云端会话的权限。")
                    .font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    .accessibilityIdentifier("installed-client-not-source-"+source.id)
            }
            if let date=snapshot.syncDate {
                BoardTimestampText(date:date,prefix:snapshot.mode == .taskJournal ? "上次上报 " : (source.isCloud ? "上次同步 " : "上次读取 "))
                    .font(.system(size:11)).foregroundStyle(.secondary)
            }
            if source == .chatGPT {
                Text("ChatGPT Work "+model.chatGPTWorkBadge).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("chatgpt-work-local-state")
                Button("添加或管理会话链接（\(model.chatGPTBookmarks.count)）") {
                    model.loadChatGPTBookmarks()
                    model.showChatGPTBookmarks=true
                }.accessibilityIdentifier("chatgpt-bookmarks-open")
                Text("链接只用于打开原会话，不同步聊天、已读或任务状态。")
                    .font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Toggle("监听此来源",isOn:Binding(get:{snapshot.mode != .disabled},
                set:{model.setEnabled($0,for:source)})).toggleStyle(.switch).controlSize(.small)
                .help("关闭会撤销本机上报配对并清除相关状态；不会删除手动添加的链接。")
            if source.isCloud && snapshot.mode != .disabled {
                Divider()
                if model.bridgeSnapshots[source] != nil {
                    Button("在 Finder 中显示配对配置") {model.revealBridgeConfig(source)}
                    Text("配对配置仅供你信任的本机程序使用。不要发给他人或上传。")
                        .font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Button("撤销配对并清除上报记录",
                           role:.destructive) {model.stopBridge(source)}
                        .accessibilityIdentifier("bridge-revoke-"+source.id)
                } else {
                    Button(source == .dot ? "启用 Dot 任务上报" : "启用 ChatGPT Work 任务上报") { model.startBridge(source) }
                        .accessibilityIdentifier("bridge-enable-"+source.id)
                    Button("导入快照…") {model.importSnapshot(source)}
                    Text(source == .dot ? "仅接收已授权、明确上报的任务状态；不读取 Dot 聊天或云端活动。" : "只接收有本机权限的 Work 任务主动发出的事件。未启用账号级同步，不读取聊天正文。")
                        .font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
            }
        }.padding(14).frame(width:285,alignment:.leading)
            .onAppear { model.refreshLocalClientPresence() }
    }
}

extension ConversationSnapshot {
    func badge(for source:ConversationSource)->String {
        switch mode {
        case .disabled:return "已关闭"
        case .checking:return "读取中"
        case .missing:return source.isCloud ? "未接入" : "未发现索引"
        case .protectedData:return "未授权读取"
        case .unsupported:return "格式不支持"
        case .readingError:return "暂不可读"
        case .local:return "本机 · \(rows.count)"
        case .feed:return "快照 · \(rows.count)"
        case .bridgeWaiting:return "等待推送"
        case .bridgeLive:return "本机推送 · \(rows.count)"
        case .bridgeDisconnected:return "推送已断开"
        case .taskJournal:return rows.isEmpty ? "等待任务上报" : "任务上报 · \(rows.count)"
        }
    }
    func details(for source:ConversationSource)->String {
        switch mode {
        case .disabled:return "已停止读取索引和快照；本机配对已撤销。"
        case .checking:return "正在核对本机元数据。"
        case .missing where source.isCloud:return "没有上游推送源，尚未接入 OpenAI 云端。"
        case .missing:return "未发现本地 Codex 索引。云端会话不会自动出现在这里。"
        case .protectedData:return "文件权限或账户归属无法核实，未读取此来源。"
        case .unsupported:return "元数据格式不受支持，未尝试从聊天正文推测。"
        case .readingError:return "文件可能正在写入，将自动重试。"
        case .local(let phaseIndex):return phaseIndex
            ? "本机已核实账户归属的 Codex 会话，不含云端。历史终态只表示最近一次已记录的轮次。"
            : "本机已核实账户归属的 Codex 会话。未读到轮次状态，显示状态未知。"
        case .feed:return "来自导入的本地快照，不代表云端实时状态。"
        case .bridgeWaiting:return "接收端已启动，尚未收到已授权程序推送。没有直接连接 OpenAI 云端。"
        case .bridgeLive:return "来自已配对本机程序的实时推送，不代表 OpenAI 的官方实时连接。"
        case .bridgeDisconnected:return "30 秒未收到有效推送，旧状态已隐藏。有效推送到达后自动恢复。"
        case .taskJournal:return "仅显示已授权上报的 "+(TaskReportProvider.forSource(source)?.rawValue ?? source.rawValue)+" 任务。活跃状态超过 30 秒未确认会标为待更新，终态保留 72 小时。不需要心跳，不是云端会话订阅。"
        }
    }
}
enum UnifiedConversations {
    static func rows(_ snapshots:[ConversationSnapshot])->[ConversationRow] {
        var merged:[String:ConversationRow]=[:]
        for row in snapshots.flatMap(\.rows) {
            if let old=merged[row.listKey],old.updated>=row.updated {continue}
            merged[row.listKey]=row
        }
        return merged.values.sorted {
            if $0.updated != $1.updated {return $0.updated>$1.updated}
            return $0.listKey<$1.listKey
        }
    }
}
struct MonitoredCard: View {
    let row: ConversationRow
    let phase: RunPhase
    @State private var hovered = false
    @State private var spriteHovered=false
    @Environment(\.colorScheme) private var scheme
    private var mascot:String {
        switch row.source {
        case .chatGPT:return "cat"
        case .dot:return "capybara"
        default:return GroupArtAllocator.fallback
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:5) {
                Label(row.explicitTaskReport && phase == .unknown ? "待更新" : phase.title,
                      systemImage:phase.icon).foregroundStyle(phase.tint(scheme)).fixedSize()
                    .help(phase == .unknown ? "没有新的可核实更新，不代表任务已结束。" : phase.meaning)
                TimelineSourceStamp(label:row.platformLabel)
                if row.phaseIsHistorical {
                    Text("上次记录").foregroundStyle(.secondary).font(.system(size:10))
                        .help(row.phaseDate.map { "记录时间：" + BoardTimestamp.exact($0) } ?? "最近一次有记录的终态")
                }
                Spacer()
                if row.destination != nil { Image(systemName:"arrow.up.right.square").foregroundStyle(.secondary) }
            }.font(.system(size:11,weight:.medium))
            HStack(alignment:.center,spacing:6) {
                Text(row.title).font(.system(size:13,weight:.semibold)).lineLimit(2).help(row.title)
                    .frame(maxWidth:.infinity,alignment:.leading)
                TaskSpriteBadge(phase:phase,character:mascot,readMark:.unverified,hoverPreview:spriteHovered)
                    .frame(width:44,height:38)
                    .background(Color.primary.opacity(spriteHovered ? 0.07 : 0),in:RoundedRectangle(cornerRadius:6))
                    .onHover{spriteHovered=$0}.accessibilityHidden(true)
                    .help("像素角色动作只反映已核实的任务状态，不代表已读或未读。")
            }
            Spacer(minLength:0)
            HStack {
                Text(row.pinnedPrivateLink ? "手动链接 · 加入时间" :
                     row.explicitTaskReport ? "本机任务上报" :
                     row.accountScope != nil ? "本机推送" : row.source.isCloud ? "元数据快照" : "本机索引")
                Spacer()
                BoardTimestampText(date:row.updated)
            }.font(.system(size:11)).foregroundStyle(.secondary)
        }.padding(11).frame(maxWidth:Theme.cardMax,alignment:.leading).frame(height:105)
            .background(Theme.hex(scheme == .dark ? 0x1B222C : 0xFFFFFF),in:RoundedRectangle(cornerRadius:7))
            .overlay { RoundedRectangle(cornerRadius:7).fill(phase.color.opacity(hovered ? 0.065 : 0.025)).allowsHitTesting(false) }
            .overlay { RoundedRectangle(cornerRadius:7).strokeBorder(phase.tint(scheme).opacity(phase == .unknown ? 0.23 : 0.64)) }
            .contentShape(Rectangle()).onHover { hovered = $0 && row.destination != nil }
    }
}
