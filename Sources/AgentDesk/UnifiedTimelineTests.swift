import Foundation
import AppKit
import SwiftUI

@MainActor enum UnifiedTimelineTests {
    static func run() {
        let now=Date(timeIntervalSince1970:1_791_010_001)
        let a=Profile.supported[0],b=Profile.supported[1]
        let old=now.addingTimeInterval(-3601),fresh=now.addingTimeInterval(-40)
        func native(_ p:Profile,_ id:String,_ at:Date,_ phase:RunPhase = .completed)->TimelineItem {
            .workBuddy(p,Session(id:id,workspace:"fixture",title:"同名会话",time:at,status:phase),phase)
        }
        func remote(_ source:ConversationSource,_ id:String,_ at:Date)->TimelineItem {
            .other(ConversationRow(id:id,title:"同名会话",updated:at,source:source),.unknown)
        }
        let workA=native(a,"same-session",fresh)
        let workB=native(b,"same-session",fresh.addingTimeInterval(-3),.waiting)
        let codex=remote(.codex,"same-session",fresh.addingTimeInterval(4))
        let chat=remote(.chatGPT,"same-session",old)
        let dot=remote(.dot,"dot-session",now.addingTimeInterval(-6*3600-1))
        let at12=remote(.codex,"12-hours",now.addingTimeInterval(-12*3600))
        let at13=remote(.codex,"13-hours",now.addingTimeInterval(-13*3600))
        let at3=remote(.codex,"3-hours",now.addingTimeInterval(-3*3600))
        let all=[dot,chat,at12,at13,at3,workB,codex,workA,workB]
        let hours=TimelineHour.assemble(all,now:now)
        check(hours.map(\.id)==[0,1,3,6,12,13],"Every nonempty hour is exactly one row in recent-to-old order")
        check(hours[0].items.map(\.id)==[codex.id,workA.id,workB.id],"Same-hour sources sort by timestamp, not platform")
        check(Set(hours.flatMap(\.items).map(\.id)).count==8,
              "Same title and ID on different instances and sources stay separate; identical duplicate is removed")
        check(hours.map(\.range)==[.lastHour,.oneToThree,.threeToFive,.fiveToTwelve,.twelveToTwentyFour,.twelveToTwentyFour] &&
              DeskModel.defaultBuckets==[.lastHour,.oneToThree,.threeToFive,.fiveToTwelve],
              "Hour boundaries and default 1/3/5/12-hour groups remain compatible")
        check(all.filter(TimelineScope.workBuddyInstance(a.id).matches).map(\.id)==[workA.id] &&
              all.filter(TimelineScope.product(.chatGPT).matches).map(\.id)==[chat.id] &&
              all.filter(TimelineScope.all.matches).count==all.count,
              "Instance and source filters are precise; default includes all sources")
        func scheduled(_ p:Profile,_ id:String,_ at:Date)->TimelineItem {
            let s=ScheduleInfo(id:"schedule-same",name:"同名定时任务",recurring:true,started:at)
            let session=Session(id:id,workspace:"fixture",title:"定时任务运行",time:at,status:.completed,schedule:s)
            return .workBuddy(p,session,.completed)
        }
        let aNew=scheduled(a,"r1",fresh),aOld=scheduled(a,"r2",fresh.addingTimeInterval(-10))
        let aOtherHour=scheduled(a,"r3",old),bSame=scheduled(b,"r1",fresh.addingTimeInterval(-1))
        let groups=TimelineHour.assemble([aNew,bSame,aOld,aOtherHour,codex],now:now)
        var stackIsA=false
        for card in groups[0].cards {
            if case let .scheduled(p,entry)=card {
                stackIsA=p==a && entry.runs.map(\.id)==["r1","r2"]
            }
        }
        check(groups[0].cards.count==3 && groups[1].cards.count==1 && stackIsA,
              "Only same-hour repeating tasks from the same WorkBuddy instance stack")
        check(groups[0].cards.first?.id==codex.id,
              "Interleaving clouds and WorkBuddy schedule stacks keeps recent-first card order")
        check(Set(hours[0].items.compactMap(\.profile).map(\.id)) == [a.id,b.id] &&
              hours.first(where:{$0.id==1})?.items.first?.profile == nil,
              "WorkBuddy keeps correct instance routing and remote rows never invent an instance")
        check(!TimelineKeyboardOutline.shows(keyboard:false,focused:true) &&
              TimelineKeyboardOutline.shows(keyboard:true,focused:true),
              "Timeline toolbar uses subtle keyboard-only focus and has no persistent mouse focus glow")
    }

    static func fixtures(home:URL,cloudDemo:Bool)->(DeskModel,ConversationMonitor) {
        let vm=DeskModel(home:home,defaults:nil)
        let monitor=ConversationMonitor(home:home,defaults:nil,fixtureMode:true)
        let now=Date()
        let pa=Profile.supported[0],pb=Profile.supported[1]
        func at(_ minutes:Double)->Date {now.addingTimeInterval(-minutes*60)}
        func row(_ id:String,_ title:String,_ minutes:Double,_ status:RunPhase)->Session {
            Session(id:id,workspace:"演示空间",title:title,time:at(minutes),status:status,
                    groupLabel:"样例分组",credits:Decimal(string:"0.35"))
        }
        func job(_ id:String,_ minutes:Double)->Session {
            var r=row(id,"每日归档",minutes,.completed)
            r.schedule=ScheduleInfo(id:"demo-job",name:"每日归档",recurring:true,started:at(minutes))
            return r
        }
        vm.snapshots[pa]=Snapshot(sessions:[row("same","同步交付清单",5,.completed),job("job-1",60.25),
            job("job-2",90.25),row("A-3","复核记录",198,.waiting),row("A-7","归档历史记录",410,.completed)],
            accessible:true,truncatedFiles:0,scannedFiles:5)
        vm.snapshots[pb]=Snapshot(sessions:[row("same","同步交付清单",14,.waiting),row("B-2","项目周报",78,.completed),
            row("B-3","核对交付附件",140,.stopped),row("B-4","更新部署文档",336,.failed)],
            accessible:true,truncatedFiles:0,scannedFiles:4)
        let ids=["11111111-1111-4111-8111-111111111111","22222222-2222-4222-8222-222222222222","33333333-3333-4333-8333-333333333333"]
        func other(_ source:ConversationSource,_ i:Int,_ title:String,_ minute:Double,_ phase:RunPhase)->ConversationRow {
            .init(id:ids[i],title:title,updated:at(minute),source:source,recordedPhase:phase,phaseDate:at(minute),
                phaseIsHistorical:phase != .unknown)
        }
        monitor.setFixture(.init(mode:.local(phaseIndex:true),rows:[
            other(.codex,0,"验证部署流程",10,.completed),
            other(.codex,1,"整理接口契约",84,.failed),
            other(.codex,2,"修订界面草稿",140,.completed)],syncDate:now),for:.codex)
        if cloudDemo {
            monitor.setFixture(.init(mode:.feed,rows:[
                other(.chatGPT,0,"同步交付清单",12,.unknown),
                other(.chatGPT,2,"复核参考材料",135,.unknown)],syncDate:now),for:.chatGPT)
            monitor.setFixture(.init(mode:.feed,rows:[
                other(.dot,0,"整理会议要点",18,.completed),
                other(.dot,2,"准备复查事项",165,.unknown)],syncDate:now),for:.dot)
        } else {
            monitor.setFixture(.init(mode:.missing),for:.chatGPT)
            monitor.setFixture(.init(mode:.missing),for:.dot)
        }
        return (vm,monitor)
    }

    static func render(_ output:URL)throws {
        _=NSApplication.shared
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("BuddyDesk-fake-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:folder)}
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        for (w,shade,cloud) in [(1120,Shade.light,true),(640,Shade.dark,true),(1120,Shade.light,false)] {
            let h=650
            let (vm,model)=fixtures(home:folder,cloudDemo:cloud)
            vm.setShade(shade)
            let bounds=CGRect(x:0,y:0,width:w,height:h)
            let view=DeskView(vm:vm,monitor:model).frame(width:CGFloat(w),height:CGFloat(h))
            let window=NSWindow(contentRect:bounds,styleMask:.borderless,backing:.buffered,defer:false)
            window.appearance=NSAppearance(named:shade == .dark ? .darkAqua : .aqua)
            let host=NSHostingView(rootView:view)
            host.frame=bounds;window.contentView=host
            host.layoutSubtreeIfNeeded();window.displayIfNeeded()
            guard let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:w,pixelsHigh:h,bitsPerSample:8,
                  samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)
            else{throw CocoaError(.fileWriteUnknown)}
            rep.size=bounds.size;host.cacheDisplay(in:bounds,to:rep)
            guard let png=rep.representation(using:.png,properties:[:]) else{throw CocoaError(.fileWriteUnknown)}
            let file=output.appendingPathComponent("Unified-\(w)-\(shade.rawValue)-\(cloud ? "mixed-synthetic" : "not-connected").png")
            try png.write(to:file)
            print("TIMELINE_UI_FIXTURE \(file.lastPathComponent)")
        }
    }

    static func runFixtureApp() {
        let fm=FileManager.default
        let folder=fm.temporaryDirectory.appendingPathComponent("BuddyDesk-UI-test-\(UUID().uuidString)")
        try! fm.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer{try? fm.removeItem(at:folder)}
        let app=NSApplication.shared
        _=app.setActivationPolicy(.regular)
        let (vm,model)=fixtures(home:folder,cloudDemo:true)
        let window=NSWindow(contentRect:CGRect(x:0,y:0,width:1120,height:670),
            styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        window.title="AgentDesk · 合成验收"
        window.contentView=NSHostingView(rootView:DeskView(vm:vm,monitor:model))
        window.isReleasedWhenClosed=false
        window.center();window.makeKeyAndOrderFront(nil);app.activate(ignoringOtherApps:true)
        print("TIMELINE_FIXTURE_WINDOW");fflush(stdout)
        app.run()
        withExtendedLifetime(window) {}
    }
}
