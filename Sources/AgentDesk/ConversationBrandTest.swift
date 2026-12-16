import AppKit
import Foundation

@MainActor enum AgentDeskBrandTest {
    static func run() {
        let bundle=Bundle.main
        check(bundle.object(forInfoDictionaryKey:"CFBundleName") as? String == "AgentDesk"
              && bundle.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String == "AgentDesk",
              "Finder display name and macOS product name are AgentDesk")
        check(bundle.bundleURL.lastPathComponent=="AgentDesk.app"
              && bundle.executableURL?.lastPathComponent=="AgentDesk",
              "AgentDesk bundle and actual executable use the new name")
        check(bundle.bundleIdentifier=="local.buddydesk.board","Preserve established preference domain and app identity")
        let home=URL(fileURLWithPath:NSHomeDirectory(),isDirectory:true)
        let appSupport=home.appendingPathComponent("Library/Application Support/BuddyDesk")
        check(ConversationSource.chatGPT.feed(in:home).deletingLastPathComponent().standardizedFileURL.path
            == appSupport.appendingPathComponent("Feeds").standardizedFileURL.path
              && LocalConversationBridgeConfig.root(home).standardizedFileURL.path
            == appSupport.appendingPathComponent("Bridge").standardizedFileURL.path,
            "Preexisting private snapshot and pairing locations remain unchanged")
        check(DeskModel.showScheduledKey=="showScheduledSessions"
              && DeskModel.countScheduledUnreadKey=="countScheduledInUnread.v1"
              && WorkBuddySource.key=="workBuddySourceFolders.v1",
              "Source bindings and display defaults keep the same keys")
        check(LocalConversationWire.header=="BUDDYDESK/1 ",
              "Preexisting local producers keep the same wire protocol identifier")
        let glyph=AgentDeskIcon.menuGlyph()
        check(glyph.isTemplate && glyph.size==NSSize(width:17,height:17),"Menu bar glyph is a 17-point macOS template")
        let image=AgentDeskIcon.image(size:128)
        check((bundle.object(forInfoDictionaryKey:"CFBundleIconFile") as? String)=="AgentDesk.icns"
              && bundle.url(forResource:"AgentDesk",withExtension:"icns") != nil
              && image?.size == NSSize(width:128,height:128) && image?.isTemplate==false,
              "Color AgentDesk icon loads for the dock, window, and Finder")
        print("AGENTDESK_BRAND_OK")
    }
}
