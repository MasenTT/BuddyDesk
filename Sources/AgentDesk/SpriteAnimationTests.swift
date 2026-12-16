import AppKit
import Darwin
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor enum SpriteAnimationTests {
    static func run(_ output:URL?,interactive:Bool) {
        func png(_ image:CGImage) -> Data {
            let buffer=NSMutableData()
            let dest=CGImageDestinationCreateWithData(buffer as CFMutableData,UTType.png.identifier as CFString,1,nil)!
            CGImageDestinationAddImage(dest,image,nil)
            precondition(CGImageDestinationFinalize(dest))
            return buffer as Data
        }
        func save(_ image:CGImage,_ name:String) {
            guard let output else{return}
            try! FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
            try! png(image).write(to:output.appendingPathComponent(name+".png"))
        }

        let role=GroupArtAllocator.fallback
        let neutral=TaskSprite.cardClip(role,.completed,read:.unverified)!
        let books=TaskSprite.cardClip(role,.completed,read:.seen)!
        let hand=TaskSprite.cardClip(role,.completed,read:.unread)!
        let waiting=TaskSprite.cardClip(role,.unknown,read:.unverified)!
        check(!neutral.loop && png(neutral.frames[neutral.hold])==png(waiting.frames[0]) &&
              png(neutral.frames[neutral.hold]) != png(books.frames[books.hold]) &&
              png(neutral.frames[neutral.hold]) != png(hand.frames[hand.hold]),
              "Unknown read state uses a neutral pose, not the books or raised-hand variants")
        check(TaskSprite.completionPose(.completed,.seen) == .standard &&
              TaskSprite.completionPose(.completed,.unread) == .unread &&
              TaskSprite.completionPose(.running,.unread) == .standard,
              "Read evidence selects only the completed state variants")
        check(Set(neutral.frames.map(png)).count>=3,"Neutral completed preview has multiple visible nod frames")
        let keyframes=TaskSprite.cardClip(role,.running,read:.unverified)!
        check(keyframes.loop && keyframes.frames.count==4 && Set(keyframes.frames.map(png)).count==4 &&
              TaskSprite.hasSideRun(role) && TaskSprite.hasSideRun("cat") && TaskSprite.hasSideRun("capybara"),
              "All chosen source characters have the existing side-facing keyboard cycle")
        check(TaskSprite.cardClip(role,.unknown,read:.unverified)?.loop==false,
              "Unknown task state never runs the keyboard loop")
        check(TaskSprite.windowCanAnimate(ordered:true,minimized:false,appHidden:false,
              occlusionVisible:false,foregroundKeyOnScreen:true) &&
              !TaskSprite.windowCanAnimate(ordered:true,minimized:false,appHidden:false,
              occlusionVisible:false,foregroundKeyOnScreen:false) &&
              !TaskSprite.windowCanAnimate(ordered:true,minimized:true,appHidden:false,
              occlusionVisible:false,foregroundKeyOnScreen:true),
              "A proved foreground on-screen key window can animate without a stale occlusion flag")
        save(neutral.frames[neutral.hold],"completed-reading-unconfirmed")
        save(books.frames[books.hold],"completed-seen-books")
        save(hand.frames[hand.hold],"completed-unread-hand")

        let prefsName="agentdesk.sprite.test."+UUID().uuidString
        let defaults=UserDefaults(suiteName:prefsName)!
        defer{defaults.removePersistentDomain(forName:prefsName)}
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("agentdesk-synthetic-sprite-"+UUID().uuidString)
        let project=DeskModel(home:root,defaults:defaults)
        check(project.spriteMotion,"The new motion preference defaults on for existing installations")
        project.setSpriteMotion(false)
        check(!DeskModel(home:root,defaults:defaults).spriteMotion,
              "Disabling animation is persisted without hiding characters")
        project.setSpriteMotion(true)

        guard interactive else{print("AGENTDESK_SPRITE_CORE_OK");return}
        let app=NSApplication.shared
        _=app.setActivationPolicy(.regular)
        let now=Date()
        let observed=ConversationRow(id:"11111111-1111-4111-8111-111111111111",title:"验收样例 · 运行中",
                      updated:now,source:.codex,recordedPhase:.running,phaseDate:now)
        let native=Session(id:"fixture",workspace:"合成分组",title:"验收样例 · 已完成",time:now,status:.completed,
                           readMark:.seen,artID:role)
        var oneClick=0,doubleClick=0
        let content=VStack(alignment:.leading,spacing:10) {
            Text("AgentDesk · 像素角色合成验收").font(.headline)
            HStack(spacing:10) {
                MonitoredCard(row:observed,phase:observed.phase(at:now))
                    .frame(width:280,height:105)
                ActionSessionCard(card:native,phase:.completed,jumpHelp:"合成定位，不打开真实客户端",
                                  open:{oneClick += 1},chooseArt:{doubleClick += 1})
                    .frame(width:280,height:105)
            }
            Spacer(minLength:0)
        }.padding(15).frame(width:640,height:174,alignment:.topLeading)
            .background(Theme.hex(0xF7F8FA)).environment(\.colorScheme,.light)

        let rect=CGRect(x:0,y:0,width:640,height:174)
        let window=NSWindow(contentRect:rect,styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.title="AgentDesk · 合成动效验收"
        window.level = .floating
        let host=NSHostingView(rootView:content)
        host.frame=rect;window.contentView=host;window.isReleasedWhenClosed=false
        window.center();window.makeKeyAndOrderFront(nil);window.orderFrontRegardless();app.activate(ignoringOtherApps:true)
        defer{window.orderOut(nil)}
        func wait(_ span:TimeInterval) {RunLoop.current.run(until:Date().addingTimeInterval(span))}
        func tree(_ view:NSView)->[NSView] { [view]+view.subviews.flatMap(tree) }
        host.layoutSubtreeIfNeeded();window.displayIfNeeded();wait(0.22)
        let nativeTree=tree(host)
        let animatedViews=nativeTree.compactMap{$0 as? TaskSpriteView}
        guard let running=animatedViews.first(where:{$0.fixtureObservation.phase == .running}),
              let finished=animatedViews.first(where:{$0.fixtureObservation.phase == .completed})
        else{check(false,"Both source card types contain a native sprite view");return}
        check(running.fixtureObservation.clip && finished.fixtureObservation.clip,
              "Codex and WorkBuddy both render a pixel character in the same Mac window")
        check(running.frame.size == NSSize(width:44,height:38) &&
              finished.frame.size == NSSize(width:44,height:38),
              "Sprite sizing is unchanged in the compact Mac window")
        guard let tap=nativeTree.compactMap({$0 as? ArtClickTarget}).first else {
            check(false,"WorkBuddy sprite retains the action hit target");return
        }
        tap.dispatcher.receive(1,interval:0.065)
        tap.dispatcher.receive(2,interval:0.065)
        wait(0.09)
        check(doubleClick==1 && oneClick==0,"WorkBuddy double-click still selects art and suppresses a pending jump")
        tap.dispatcher.receive(1,interval:0.065);wait(0.11)
        check(oneClick==1 && doubleClick==1,"Single click still takes the native session action")

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let deadline=Date().addingTimeInterval(2.5)
            while !running.readyToAnimate && Date()<deadline {wait(0.10)}
            if !running.readyToAnimate {
                print("SPRITE_VISIBILITY visible=\(window.isVisible) key=\(window.isKeyWindow) occlusion-visible=\(window.occlusionState.contains(.visible)) mini=\(window.isMiniaturized) active-space=\(window.isOnActiveSpace) screen-intersects=\(window.screen?.frame.intersects(window.frame) == true) app-hidden=\(app.isHidden) active=\(app.isActive) card-hidden=\(running.isHiddenOrHasHiddenAncestor) visible-rect=\(running.visibleRect.debugDescription) bounds=\(running.bounds.debugDescription) wants=\(running.wantsTicks)")
            }
            check(running.readyToAnimate,"The actual visible window allows the verified running sprite to draw")
            var captured=Set<Int>()
            // Record actual native view frames through several cycles, not a
            // fabricated strip assembled from the fixture assets.
            for _ in 1...12 {
                wait(0.084)
                let frame=running.fixtureObservation.frame
                if captured.insert(frame).inserted,let bitmap=host.bitmapImageRepForCachingDisplay(in:rect) {
                    host.cacheDisplay(in:rect,to:bitmap)
                    if let image=bitmap.cgImage {save(image,"mac-window-codex-running-frame-\(frame)")}
                }
            }
            check(captured.count>=3,"Several different native Codex running frames were drawn over time")
            print("MAC_SPRITE_LIVE_FRAMES count=\(captured.count)")
            finished.setHoverPreview(true)
            var previews=Set<Int>()
            for _ in 1...14 {wait(0.077);previews.insert(finished.fixtureObservation.frame)}
            check(previews.count>=3 && finished.fixtureObservation.frame==books.hold,
                  "WorkBuddy hover previews once, then returns to the known-read hold frame")
            finished.setHoverPreview(false)
            running.setMotionEnabled(false)
            wait(0.08)
            let still=running.fixtureObservation.frame
            wait(0.25)
            check(still==running.fixtureObservation.frame && !running.readyToAnimate,
                  "Motion toggle keeps the visible character but immediately stops frame changes")
            running.setMotionEnabled(true)
            wait(0.1)
            check(running.readyToAnimate,"Turning the preference back on restarts running animation")
            window.orderOut(nil);wait(0.18)
            check(!running.readyToAnimate && !TaskSpriteClock.shared.tickPendingForFixture,
                  "A hidden board pauses frame drawing and the shared display timer")
        } else {
            check(!running.readyToAnimate,"System Reduce Motion keeps the verified running card still")
            print("MAC_SPRITE_LIVE_FRAMES withheld-by-system-reduce-motion")
        }
        print("AGENTDESK_SPRITE_UI_OK")
    }
}
