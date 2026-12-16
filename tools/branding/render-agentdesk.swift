import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Rebuild from the project's root with:
// swift tools/branding/render-agentdesk.swift /tmp/AgentDeskIcon
// iconutil -c icns /tmp/AgentDeskIcon/AgentDesk.iconset -o Resources/AgentDesk.icns
// cp /tmp/AgentDeskIcon/AgentDesk.png Resources/Brand/AgentDesk.png
guard CommandLine.arguments.count == 2 else { fatalError("usage: render-agentdesk.swift output-directory") }
let output = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
let iconset = output.appendingPathComponent("AgentDesk.iconset",isDirectory:true)
try FileManager.default.createDirectory(at:iconset,withIntermediateDirectories:true)
let space = CGColorSpace(name:CGColorSpace.sRGB)!

func color(_ n:UInt32, _ a:CGFloat=1) -> CGColor {
    CGColor(red:CGFloat((n>>16)&255)/255,green:CGFloat((n>>8)&255)/255,blue:CGFloat(n&255)/255,alpha:a)
}
func icon(_ pixels:Int) -> CGImage {
    let ctx=CGContext(data:nil,width:pixels,height:pixels,bitsPerComponent:8,bytesPerRow:0,space:space,
         bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale=CGFloat(pixels)/1024
    ctx.translateBy(x:0,y:CGFloat(pixels))
    ctx.scaleBy(x:scale,y:-scale)
    ctx.setAllowsAntialiasing(true)
    func tile(_ x:CGFloat,_ y:CGFloat,_ width:CGFloat,_ height:CGFloat,_ radius:CGFloat) -> CGPath {
        CGPath(roundedRect:CGRect(x:x,y:y,width:width,height:height),cornerWidth:radius,cornerHeight:radius,transform:nil)
    }
    ctx.addPath(tile(101,126,822,817,184))
    ctx.setFillColor(color(0x090F21,0.22))
    ctx.fillPath()
    ctx.saveGState()
    ctx.addPath(tile(99,98,826,826,184));ctx.clip()
    let gradient=CGGradient(colorsSpace:space,colors:[color(0x284F80),color(0x183255),color(0x101B34)] as CFArray,
        locations:[0,0.46,1])!
    ctx.drawLinearGradient(gradient,start:CGPoint(x:99,y:98),end:CGPoint(x:925,y:924),options:[])
    let highlight=CGGradient(colorsSpace:space,colors:[color(0x63B5FF,0.22),color(0x63B5FF,0)] as CFArray,
        locations:[0,1])!
    let top=CGPoint(x:314,y:313)
    ctx.drawRadialGradient(highlight,startCenter:top,startRadius:0,endCenter:top,endRadius:611,
                           options:[.drawsAfterEndLocation])
    ctx.restoreGState()

    ctx.addPath(tile(107,106,810,810,176))
    ctx.setStrokeColor(color(0xB2DEFF,0.24));ctx.setLineWidth(6);ctx.strokePath()
    ctx.setLineCap(.round)
    func line(_ x:CGFloat,_ y:CGFloat,_ endX:CGFloat,_ endY:CGFloat,_ width:CGFloat,_ pigment:UInt32) {
        ctx.move(to:CGPoint(x:x,y:y));ctx.addLine(to:CGPoint(x:endX,y:endY))
        ctx.setLineWidth(width);ctx.setStrokeColor(color(pigment));ctx.strokePath()
    }
    line(332,357,332,677,33,0x628BB2)
    let rows:[(y:CGFloat,end:CGFloat,color:UInt32)]=[(357,712,0xE8F6FF),(517,652,0x69E2CB),(677,733,0xA5B9FF)]
    for row in rows {
        line(439,row.y,row.end,row.y,60,row.color)
        ctx.setFillColor(color(row.color))
        ctx.fillEllipse(in:CGRect(x:289,y:row.y-43,width:86,height:86))
    }
    return ctx.makeImage()!
}
func png(_ size:Int,_ at:URL) {
    guard let destination=CGImageDestinationCreateWithURL(at as CFURL,UTType.png.identifier as CFString,1,nil)
    else { fatalError("could not create PNG") }
    CGImageDestinationAddImage(destination,icon(size),nil)
    precondition(CGImageDestinationFinalize(destination),"could not save PNG")
}
for edge in [16,32,128,256,512] {
    for scale in [1,2] {
        png(edge*scale,iconset.appendingPathComponent("icon_\(edge)x\(edge)\(scale==2 ? "@2x" : "").png"))
    }
}
png(1024,output.appendingPathComponent("AgentDesk.png"))
png(64,output.appendingPathComponent("AgentDesk-64.png"))
