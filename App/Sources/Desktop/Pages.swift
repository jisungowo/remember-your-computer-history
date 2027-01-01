import SwiftUI

// MARK: 共用的零件

enum Look {
    // 文字角色与间距共用，行高仍由系统控件和实际内容决定。
    static let related: CGFloat = 4, compact: CGFloat = 6, inset: CGFloat = 10
    static let edge: CGFloat = 12, section: CGFloat = 16, time: CGFloat = 36
    static let width: CGFloat = 604
    static let summaryLines = 4
    static let readingTitle = Font.system(size:18,weight:.semibold)
    static let rowTitle = Font.system(size:14,weight:.semibold)
    static let startTime = Font.system(size:12.5,weight:.medium)
    static let endTime = Font.system(size:11)
    static let timeInk = Color.primary.opacity(0.82)
    static let meta = Font.system(size:12)
    static let body = Font.system(size:13)
    static let prose = Color.primary.opacity(0.74)
}

struct Icon: View {
    let app: String; var size: CGFloat = 16
    var body: some View {
        let name = App.name(app)
        Image(nsImage: App.icon(app)).resizable().frame(width: size, height: size).help(name).accessibilityLabel(name)
    }
}
/// 主列表直接使用页面底色。内嵌分组和设置保留浅灰背景。
struct FlatSection<Content:View>:View {
    var title = "", note = ""
    @ViewBuilder let content:Content
    var body:some View {
        VStack(alignment:.leading,spacing:Look.related) {
            if !title.isEmpty {
                HStack(alignment:.firstTextBaseline) {
                    Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }.padding(.horizontal,Look.inset)
            }
            VStack(alignment:.leading,spacing:0) { content }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

struct Box<Content:View>:View {
    var title = "", note = ""
    @ViewBuilder let content:Content
    var body:some View {
        FlatSection(title:title,note:note) {
            VStack(alignment:.leading,spacing:0) { content }.frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.primary.opacity(0.045)).clipShape(RoundedRectangle(cornerRadius:9))
        }
    }
}

struct Line: View { var left: CGFloat = Look.inset; var body: some View { Divider().opacity(0.7).padding(.leading, left) } }
struct More: View {
    let text: String, open: Bool, tap: () -> Void
    var body: some View {
        Button(action: tap) {
            HStack(spacing: 5) { Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(open ? 90 : 0)); Text(text); Spacer() }
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, Look.inset).frame(height: 27).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(text)
    }
}
struct Empty: View {
    let title: String, text: String
    var body: some View {
        VStack(spacing: 5) { Text(title).foregroundStyle(.secondary); if !text.isEmpty { Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) } }
            .padding(.vertical, 60).frame(maxWidth: .infinity)
    }
}
func fill(_ open: Bool, _ over: Bool) -> Color { Color.primary.opacity(open ? 0.045 : over ? 0.035 : 0) }

struct Hover<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var over = false
    var body: some View { content(over).onHover { over = $0 } }
}


struct MainView: View {
    @Bindable var store: DesktopStore
    private var key: String { "\(store.page)/\(store.day)/\(store.scale)/\(store.rangeLabel)/\(store.rangeTitle)/\(store.query)/\(store.reader?.id ?? "")" }
    var body: some View {
        VStack(spacing: 0) {
            if store.finding || !store.query.isEmpty { searchHead }
            if store.query.isEmpty {
                if let back = store.history.last { backHead(back) }
                else if !store.pages.contains(store.page) {
                    Text(store.page.label).font(Look.rowTitle).frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.leading,Look.edge + 4).padding(.top,8)
                }
                if store.page != .ai && store.reader == nil { TimeHead(store: store); Divider() }
            }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing:0) {
                        Color.clear.frame(height:0).id("top").background(PageScrollMark(store:store))
                        VStack(alignment: .leading, spacing: Look.section) {
                        if !store.query.isEmpty { SearchResults(store: store) }
                        else if let note = store.reader { ReaderView(store:store, note:note) }
                        else {
                            switch store.page {
                            case .summary: SummaryBlock(store: store)
                            case .stats: StatsPage(store: store)
                            case .clips: ClipsBlock(store: store)
                            case .raw: RawBlock(store: store)
                            case .ai: IdeasBlock(store: store)
                            }
                        }
                    }.padding(.horizontal,Look.edge).padding(.vertical,Look.inset).frame(maxWidth:Look.width).frame(maxWidth: .infinity)
                    }.coordinateSpace(.named("page"))
                }
                .onChange(of:key) { _, _ in scroll.scrollTo("top", anchor:.top) }
                .onChange(of:store.scrollTick) { _, tick in
                    let id = store.scrollID
                    let date = id.hasPrefix("day") && store.page == .summary
                    // 跨多天的懒加载列表，先让目标分组参与布局，再按实际高度对齐。
                    for delay in date ? [0.025,0.11] : [0.055] {
                        DispatchQueue.main.asyncAfter(deadline:.now() + delay) {
                            guard tick == store.scrollTick else { return }
                            scroll.scrollTo(id, anchor: date || id == "top" || id.hasPrefix("para") ? .top : (store.target == id || store.records.selection == id || !store.query.isEmpty ? UnitPoint(x:0.5, y:0.25) : nil))
                        }
                    }
                }
            }.background(Color(nsColor: .textBackgroundColor))
            Divider()
            RecordingBar(store:store)
        }.frame(minWidth: 440, minHeight: 360)
            .environment(\.locale,interfaceLocale)
            .id(store.language)
            .sheet(item:$store.dialog) { dialog in
                switch dialog {
                case .backfill: DesktopBackfill(live:store.live).environment(\.locale,interfaceLocale)
                case .preferences: PreferencesView(store:store).environment(\.locale,interfaceLocale).id(store.language)
                }
            }
    }
    private var searchHead: some View {
        VStack(spacing:0) {
            HStack(spacing:6) {
                FindField(store:store,query:store.query,hint:store.page.searchHint ?? Words.mainUI.searchSummariesClipboardAndRecords).frame(maxWidth:.infinity)
                Button(Words.mainUI.done) { store.closeSearch() }.buttonStyle(.link).font(.callout).help(Words.mainUI.closeSearchEsc)
            }.padding(.horizontal,14).frame(height:40)
            Divider()
        }
    }
    @ViewBuilder private func backHead(_ previous: Location) -> some View {
        HStack {
            Button { store.back() } label: {
                Label(Words.mainUI.backTo + previous.label, systemImage:"chevron.left").labelStyle(.titleAndIcon)
            }.buttonStyle(.link).help(Words.mainUI.backEsc)
            if !store.term.isEmpty { Text("“\(store.term)”").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            Spacer()
            if !store.pages.contains(store.page), store.reader == nil { Text(store.page.label).fontWeight(.medium) }
            if let note = store.reader {
                let sections = store.reading.document?.sections ?? []
                Menu {
                    Button(Words.mainUI.backToTop) { store.readerSection = ""; store.scrollTo("top") }
                    Divider()
                    ForEach(sections.filter { !$0.compact && !$0.title.isEmpty }) { p in
                        Button(p.title) { store.goTo(p) }
                    }
                    Divider()
                    ForEach(sections.filter(\.compact)) { p in
                        Button(p.title) { store.goTo(p) }
                    }
                } label: { Label(Words.mainUI.contents,systemImage:"list.bullet") }
                    .menuStyle(.borderlessButton).fixedSize().help(Words.mainUI.jumpToASection)
                Menu {
                    Button(Words.mainUI.viewRecords) { store.evidence(note) }
                    Divider()
                    Button(L("打开原文件","Open Original File")) { NSWorkspace.shared.open(note.url) }
                    Button(Words.mainUI.copySummary) { store.copy(note.title + "\n\n" + note.body) }
                    Button(Words.mainUI.copyFilePath) { store.copy(note.url.path) }
                } label: { Image(systemName:"ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(Words.mainUI.more).accessibilityLabel(Words.mainUI.more)
            }
        }.font(.callout).padding(.horizontal, Look.edge + 4).frame(height:33)
        if store.reader != nil { Divider() }
    }
}
// 工具栏留给常用页面。搜索框另占一行，窄窗口仍能看清输入和候选词。
private struct FindField:NSViewRepresentable {
    let store: DesktopStore
    let query:String, hint:String
    func makeNSView(context:Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = hint
        field.delegate = store.shell
        field.maximumRecents = 0
        field.sendsSearchStringImmediately = true
        field.setContentHuggingPriority(.defaultLow,for:.horizontal)
        field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        store.shell?.search = field
        if store.finding {
            DispatchQueue.main.async { [weak field] in
                guard let field else { return }
                field.window?.makeFirstResponder(field)
            }
        }
        return field
    }
    func updateNSView(_ field:NSSearchField,context:Context) {
        if field.placeholderString != hint { field.placeholderString = hint }
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
        if field.stringValue.trimmingCharacters(in:.whitespaces) != query { field.stringValue = query }
    }
}
