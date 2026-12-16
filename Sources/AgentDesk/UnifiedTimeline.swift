import Foundation
import SwiftUI

enum TimelineScope: Hashable {
    case all, product(ConversationSource), workBuddyInstance(String)
    func matches(_ item:TimelineItem)->Bool {
        switch self {
        case .all:return true
        case .product(let provider):return provider==item.source
        case .workBuddyInstance(let instance):return item.profile?.id==instance
        }
    }
}

enum TimelineItem: Identifiable {
    case workBuddy(Profile,Session,RunPhase)
    case other(ConversationRow,RunPhase)
    var time:Date {
        switch self {case .workBuddy(_,let session,_):return session.boardTime;case .other(let row,_):return row.updated}
    }
    var phase:RunPhase {
        switch self {case .workBuddy(_,_,let state),.other(_,let state):return state}
    }
    var source:ConversationSource {
        switch self {case .workBuddy:return .workBuddy;case .other(let row,_):return row.source}
    }
    var profile:Profile? {
        if case .workBuddy(let profile,_,_)=self { return profile }
        return nil
    }
    var id:String {
        switch self {
        case .workBuddy(let profile,let session,_):return "workbuddy|\(profile.id)|\(session.id)"
        case .other(let row,_):return row.listKey
        }
    }
}

struct TimelineHour:Identifiable {
    let id:Int
    let items:[TimelineItem]
    var title:String {id==0 ? "0–1 小时前" : "\(id)–\(id+1) 小时前"}
    var range:Bucket {Self.range(id)}
    static func range(_ hour:Int)->Bucket {
        switch hour {
        case 0:return .lastHour
        case 1...2:return .oneToThree
        case 3...4:return .threeToFive
        case 5...11:return .fiveToTwelve
        case 12...23:return .twelveToTwentyFour
        case 24...71:return .oneToThreeDays
        default:return .older
        }
    }

    static func assemble(_ items:[TimelineItem],now:Date)->[Self] {
        var hours:[Int:[TimelineItem]]=[:]
        var unique:[String:TimelineItem]=[:]
        for item in items {
            guard item.time.timeIntervalSince1970.isFinite else{continue}
            if let existing=unique[item.id],existing.time>=item.time {continue}
            unique[item.id]=item
        }
        for card in unique.values {
            let hoursAgo=min(8_765_820,max(0,now.timeIntervalSince(card.time)/3600))
            hours[Int(hoursAgo),default:[]].append(card)
        }
        return hours.keys.sorted().map { hour in
            Self(id:hour,items:hours[hour,default:[]].sorted { a,b in
                a.time==b.time ? a.id<b.id : a.time>b.time
            })
        }
    }

    var cards:[TimelineCard] {
        // Only stack runs from the same instance and the same time-hour.
        // A recurring task in another instance or hour remains independent.
        struct StackKey:Hashable {let instance:String,schedule:String}
        var groups:[StackKey:[Session]]=[:]
        for item in items {
            if case let .workBuddy(p,card,_)=item,let s=card.schedule,s.recurring {
                groups[StackKey(instance:p.id,schedule:s.id),default:[]].append(card)
            }
        }
        var placed=Set<StackKey>()
        let result:[TimelineCard]=items.compactMap { item in
            switch item {
            case .workBuddy(let p,let card,let phase):
                if let s=card.schedule,s.recurring {
                    let key=StackKey(instance:p.id,schedule:s.id)
                    if let cluster=groups[key],cluster.count>1 {
                        guard placed.insert(key).inserted else{return nil}
                        return .scheduled(p,BoardEntry(runs:cluster))
                    }
                }
                return .native(p,card,phase)
            case .other(let row,let phase):return .other(row,phase)
            }
        }
        return result
    }
}

enum TimelineCard:Identifiable {
    case native(Profile,Session,RunPhase)
    case scheduled(Profile,BoardEntry)
    case other(ConversationRow,RunPhase)
    var id:String {
        switch self {
        case .native(let p,let s,_):return TimelineItem.workBuddy(p,s,.unknown).id
        case .scheduled(let p,let group):return "scheduled|\(p.id)|\(group.id)"
        case .other(let row,_):return row.listKey
        }
    }
}

struct TimelineKeyboardOutline:ViewModifier {
    let keyboard:Bool, focused:Bool
    static func shows(keyboard:Bool,focused:Bool)->Bool {keyboard && focused}
    func body(content:Content)->some View {
        content.overlay {
            if Self.shows(keyboard:keyboard,focused:focused) {
                RoundedRectangle(cornerRadius:5)
                    .strokeBorder(Color(nsColor:.keyboardFocusIndicatorColor),lineWidth:1)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }.modifier(QuietGearFocus())
    }
}

struct TimelineSourceStamp:View {
    let label:String
    var body:some View {
        Text(label).font(.system(size:10,weight:.medium)).lineLimit(1)
            .truncationMode(.tail).padding(.horizontal,4).padding(.vertical,2)
            .background(Color.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:3))
            .foregroundStyle(.secondary).help(label)
    }
}

struct TimelineConnections:View {
    @ObservedObject var read:ConversationMonitor
    let workBuddyCount:Int
    @State private var highlighted:ConversationSource?
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Text("数据来源").font(.headline)
            Text("所有接入来源都显示在同一张时间看板。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Label("WorkBuddy",systemImage:ConversationSource.workBuddy.icon)
                Spacer()
                Text(workBuddyCount == 0 ? "未发现实例" : "\(workBuddyCount) 个本机实例")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            ForEach(ConversationSource.gptSources) {source in
                let state=read.status(source)
                Button {
                    highlighted=highlighted==source ? nil : source
                } label: {
                    HStack {
                        Label(source.rawValue,systemImage:source.icon)
                        Spacer()
                        Text(state.badge(for:source)).font(.caption).foregroundStyle(.secondary)
                        Image(systemName:highlighted==source ? "chevron.up" : "chevron.down")
                            .font(.system(size:9,weight:.semibold)).foregroundStyle(.secondary)
                    }.padding(.vertical,3).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityIdentifier("timeline-connect-"+source.id)
                    .accessibilityLabel(source.rawValue+" "+state.badge(for:source))
                if highlighted==source {LocalBridgeMenu(model:read,source:source)}
            }
        }.padding(14).frame(width:314,alignment:.leading)
    }
}
