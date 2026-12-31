import AppKit
import SwiftUI

// 以原来的起点计算位移。拖动只让相邻行让位，松开时一次提交。
struct DesktopPageOrder: View {
    @ObservedObject var store: DesktopStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var moving: Page?
    @State private var offset: CGFloat = 0
    @State private var target = 0
    private let height: CGFloat = SettingsSize.row
    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration:0.14) }

    var body: some View {
        FlatSection {
            HStack {
                Text(Words.toolbar.toolbarTabs).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if store.pages != Page.standard {
                    Button(Words.toolbar.restoreDefaultLayout) {
                        withAnimation(motion) { store.editPages(Page.standard) }
                    }.buttonStyle(.link).font(.callout).disabled(moving != nil)
                }
            }.padding(.horizontal,Look.inset).frame(height:16).padding(.bottom,Look.related)
            VStack(spacing:0) {
                ZStack(alignment:.top) {
                    ForEach(store.pages,id:\.self) { page in
                        active(page)
                    }
                }.frame(height:height * CGFloat(store.pages.count),alignment:.top)
                ForEach(store.otherPages,id:\.self) { page in
                    Line()
                    HStack(spacing:0) {
                        title(page).padding(.leading,32).foregroundStyle(.secondary)
                        visibility(page,false)
                    }.frame(height:height)
                }
            }.background(RoundedRectangle(cornerRadius:9).fill(Color.primary.opacity(0.045)))
        }
    }

    private func title(_ page:Page) -> some View {
        HStack(spacing:9) {
            Image(systemName:page.symbol).foregroundStyle(.secondary).frame(width:17).accessibilityHidden(true)
            Text(page.label).lineLimit(1)
            Spacer(minLength:0)
        }
    }

    private func rowY(_ page:Page, _ index:Int) -> CGFloat {
        let base=CGFloat(index)*height
        guard let moving, let source=store.pages.firstIndex(of:moving) else {return base}
        if moving==page {return base+offset}
        if source<index && index<=target {return base-height}
        if target<=index && index<source {return base+height}
        return base
    }
    private func drag(_ page:Page, _ dy:CGFloat) {
        guard let index=store.pages.firstIndex(of:page) else {return}
        let last=store.pages.count-1
        if moving == nil {target=index; moving=page}
        guard moving == page else {return}
        offset=min(CGFloat(last-index)*height,max(-CGFloat(index)*height,dy))
        let position=CGFloat(index)+offset/height
        // 中线附近留两点缓冲，手稍微抖动时相邻两项不会反复交换。
        if abs(position-CGFloat(target)) > 0.55 {
            let destination=Int(position.rounded())
            withAnimation(motion) {target=destination}
        }
    }
    private func end(_ page:Page, commit:Bool) {
        guard moving==page else {return}
        withAnimation(motion) {
            if commit, let from=store.pages.firstIndex(of:page), from != target,
               store.pages.indices.contains(target) {
                var order=store.pages
                order.remove(at:from)
                order.insert(page,at:target)
                store.editPages(order)
            }
            moving=nil
            offset=0
        }
    }

    private func active(_ page:Page) -> some View {
        let index=store.pages.firstIndex(of:page) ?? 0
        let lifted=moving == page
        return HStack(spacing:0) {
            HStack(spacing:0) {
                Path { dots in
                    for y in [0,5,10] {
                        for x in [0,5] { dots.addEllipse(in:CGRect(x:CGFloat(x),y:CGFloat(y),width:2.5,height:2.5)) }
                    }
                }
                .fill(lifted ? Color.accentColor : Color.secondary.opacity(0.72))
                .frame(width:8,height:13).frame(width:32)
                .opacity(store.pages.count>1 ? 1:0).accessibilityHidden(true)
                title(page)
            }
            .frame(height:height)
            .overlay {
                if store.pages.count > 1 {
                    DesktopGrabSurface(onDrag:{drag(page,$0)}, onEnd:{end(page,commit:$0)})
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children:.combine)
            .accessibilityValue(Text("\(index+1) / \(store.pages.count)"))
            .accessibilityAdjustableAction { direction in
                withAnimation(motion) { store.movePage(page,direction == .increment ? 1 : -1) }
            }
            visibility(page,true)
        }
        .frame(height:height)
        .background {
            if lifted {
                RoundedRectangle(cornerRadius:8)
                    .fill(Color(nsColor:.controlBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius:8).stroke(Color.accentColor.opacity(0.40),lineWidth:1))
                    .shadow(color:.black.opacity(0.14),radius:5,y:2)
            }
        }
        .overlay(alignment:.bottom) {
            if moving == nil && index < store.pages.count-1 { Line() }
        }
        .offset(y:rowY(page,index))
        .transaction { if lifted { $0.animation=nil } }
        .zIndex(lifted ? 1:0)
    }

    private func visibility(_ page:Page,_ on:Bool)->some View {
        Toggle(page.label,isOn:Binding(get:{on},set:{ _ in withAnimation(motion) {store.togglePage(page)} }))
            .toggleStyle(.switch).controlSize(.small).labelsHidden()
            .disabled(on && store.pages.count==1).padding(.trailing,Look.inset)
    }
}

// 只跟踪当前窗口里按下的鼠标。使用窗口坐标，移动中的行不会改变拖动原点。
private struct DesktopGrabSurface: NSViewRepresentable {
    let onDrag: (CGFloat)->Void
    let onEnd: (Bool)->Void
    func makeNSView(context:Context) -> Grip { Grip() }
    func updateNSView(_ grip:Grip,context:Context) {grip.drag=onDrag; grip.end=onEnd}
    static func dismantleNSView(_ grip:Grip,coordinator:()) {grip.finish(false,notify:false)}

    final class Grip:NSView {
        var drag: (CGFloat)->Void = {_ in}
        var end: (Bool)->Void = {_ in}
        private var origin:CGFloat?
        private var tracking=false
        private var escape:Any?
        override var mouseDownCanMoveWindow: Bool {false}
        override func acceptsFirstMouse(for event:NSEvent?) -> Bool {true}
        override func resetCursorRects() {addCursorRect(bounds,cursor:.openHand)}
        override func mouseDown(with event:NSEvent) {
            origin=event.locationInWindow.y
        }
        override func mouseDragged(with event:NSEvent) {
            guard let origin else {return}
            let distance=origin-event.locationInWindow.y
            if !tracking {
                guard abs(distance)>=2 else {return}
                tracking=true
                NSCursor.closedHand.push()
                escape=NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] key in
                    guard let self, self.tracking, key.window === self.window else {return key}
                    if key.keyCode==53 {self.finish(false)}
                    return nil
                }
                NotificationCenter.default.addObserver(self,selector:#selector(interrupted),
                    name:NSWindow.didResignKeyNotification,object:window)
            }
            drag(distance)
        }
        override func mouseUp(with event:NSEvent) {
            if let origin, tracking {drag(origin-event.locationInWindow.y)}
            finish(true)
        }
        @objc private func interrupted() {finish(false)}
        func finish(_ commit:Bool,notify:Bool=true) {
            origin=nil
            guard tracking else {return}
            tracking=false
            if let escape {NSEvent.removeMonitor(escape);self.escape=nil}
            NotificationCenter.default.removeObserver(self,name:NSWindow.didResignKeyNotification,object:nil)
            NSCursor.pop()
            if notify {end(commit)}
        }
    }
}
