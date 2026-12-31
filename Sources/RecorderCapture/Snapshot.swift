import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import RecorderStore

enum ReadFailure: Error, Equatable {
    /// `beyond`: past what is read of one window at a time. `noWindow`: the
    /// application answers, and has none that could be read.
    case privacy, denied, unavailable, unstable, beyond, noWindow
    case changedTitle(String?)
}

// Swift String equality folds canonical equivalents. A recording must
// distinguish their actual encodings, including nil versus an empty value.
func sameText(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs, let rhs else { return lhs == nil && rhs == nil }
    return lhs.utf8.elementsEqual(rhs.utf8)
}

extension Set where Element == String {
    func containsBundle(_ bundle: String) -> Bool {
        guard let index = firstIndex(of: bundle) else { return false }
        return sameText(self[index], bundle)
    }
}

struct AppInfo: Equatable {
    let bundle: String
    let name: String
    let pid: pid_t
    /// Applications whose views may never be read inside this one's window.
    /// Without a set, one unreadable or foreign part withholds the window.
    var tolerating: Set<String>?
    /// A panel or menu of the system or of a menu bar application. It takes
    /// input while another application stays in front.
    var surface = false
    /// Frames are read along with the content of each control.
    var placed = false

    init(bundle: String, name: String, pid: pid_t, in scope: CaptureConfiguration? = nil) {
        self.bundle = bundle
        self.name = name
        self.pid = pid
        if let scope, scope.skipsUnreadableParts { tolerating = scope.excludedBundleIdentifiers }
        placed = scope?.marksShown == true
    }

    /// A process that draws part of this application's window, such as the
    /// save panel or a settings pane.
    func admits(_ other: pid_t) -> Bool {
        guard let tolerating, other > 0, other != getpid() else { return false }
        return NSRunningApplication(processIdentifier: other)?.bundleIdentifier.map(tolerating.containsBundle) != true
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && sameText(lhs.bundle, rhs.bundle)
    }
    var attached: Bool { isDock || isInputMethod }
    var isDock: Bool { bundle == "com.apple.dock" }
    /// Save panels, settings panes and previews take the clicks and keys
    /// inside another application's window in a process of their own.
    var drawsForOthers: Bool {
        bundle.hasPrefix("com.apple.") &&
            ["PanelService", "ViewService", "UIService", ".extension"].contains(where: bundle.hasSuffix)
    }
    /// macOS requires this part in the identifier of every input method.
    var isInputMethod: Bool { bundle.contains(".inputmethod.") }
}

// Opaque source identity is independent of the public window number.
enum WindowKey: Equatable {
    case local(NSWindow)
    case system(AXUIElement)
}

/// Counts what made a whole frame ineligible: a password control, or the page
/// of a site that is left out. Other privacy vetoes also cover a page or focus
/// that merely changed during a read.
@MainActor
enum Refusals {
    nonisolated(unsafe) static var count: UInt = 0
    /// Of these, the ones for the site of a page or for a private window.
    nonisolated(unsafe) static var places: UInt = 0
}

/// The same AX response can supply both the target's tree row and its
/// selection. Keep it only for the duration of this observation.
struct TextSample<Node> {
    let fields: Element
    let help: String?
    let selection: (range: NSRange?, text: String?, items: [Node]?)
}

@MainActor
/// `perhaps`: a password is being typed, and nobody says where.
enum Hiding { case no, perhaps, yes }

protocol CaptureNode {
    associatedtype Key: Hashable
    var key: Key { get }
    var nearDeadline: Bool { get }
    /// Whether a part that cannot be read is left out on its own.
    var skipsUnreadable: Bool { get }
    func structure(readEnabled: Bool) throws -> (role: String, subrole: String?, children: [Self], enabled: Bool?)
    /// The same, but a password field is reported instead of refused.
    func structure(readEnabled: Bool, allowPassword: Bool) throws -> (role: String, subrole: String?, children: [Self], enabled: Bool?)
    /// Whether the value of this control is left out like that of a password
    /// field, though it does not say that it is one.
    func hiding(role: String) -> Hiding
    func keepHidden()
    /// What names a password field. Must never ask for its value or selection.
    func passwordLabel() throws -> Element
    func content(includeHelp: Bool) throws -> (Element, String?)
    func hasMenuItem(named name: String) throws -> Bool
    func selection(content: Bool) throws -> (range: NSRange?, text: String?, items: [Self]?)
    func textSample(includeHelp: Bool) throws -> TextSample<Self>?
    func rowIndices(for items: [Self]) throws -> [Int]?
    func tableState() throws -> (visible: [Self], selected: [Self])
    func windowURL() throws -> URL?
    /// What the window reports, in order. A nil address could not be read.
    func windowAddresses() throws -> [(name: String, url: URL?)]
    func windowIdentifier() throws -> String?
    /// Read along with the content, where it was asked for.
    var placement: CGRect? { get }
    func webPage(includeAddress: Bool) throws -> WebPage
    func content(includeHelp: Bool, webRole: String?) throws -> (Element, String?, URL?)
    /// Another control of the same window, by its key.
    func other(_ key: AnyHashable) -> Self?
    /// What it is and what contains it, without its children.
    func above() throws -> (role: String, subrole: String?, parent: Self?)
}

/// The pages of a window, as a walk through all of it found them.
struct WindowLayout {
    let areas: [AnyHashable], primary: Set<AnyHashable>
}

extension CaptureNode {
    var nearDeadline: Bool { false }
    var skipsUnreadable: Bool { false }
    func hiding(role: String) -> Hiding { .no }
    func keepHidden() {}
    func structure(readEnabled: Bool, allowPassword: Bool) throws -> (role: String, subrole: String?, children: [Self], enabled: Bool?) {
        try structure(readEnabled: readEnabled)
    }
    func passwordLabel() throws -> Element { throw ReadFailure.privacy }
    func other(_ key: AnyHashable) -> Self? { nil }
    func above() throws -> (role: String, subrole: String?, parent: Self?) { throw ReadFailure.unavailable }
    func windowIdentifier() throws -> String? { nil }
    var placement: CGRect? { nil }
    func textSample(includeHelp: Bool) throws -> TextSample<Self>? { nil }
    func content(includeHelp: Bool, webRole: String?) throws -> (Element, String?, URL?) {
        let (fields, help) = try content(includeHelp: includeHelp)
        return (fields, help, webRole == nil ? nil : try windowURL())
    }
    func webPage(includeAddress: Bool) throws -> WebPage {
        WebPage(title: nil, label: nil, location: includeAddress ? try windowURL() : nil)
    }
    func hasMenuItem(named name: String) throws -> Bool { false }
    func tableState() throws -> (visible: [Self], selected: [Self]) { ([], []) }
}

struct Observation<Node: CaptureNode> {
    let key: WindowKey
    let title: String?
    var accessibilityTitle: String? = nil
    let root: Node
    let target: Node?
    let origin: Node?
    var focused: Node? = nil
    // Read at the press, for a control the click itself removed.
    var removedTarget: Element? = nil
    // Read at the press as well, whether or not the control is still there.
    var pressed: Element? = nil
    var drop: (root: Node, title: String?, number: Int64, app: AppInfo)? = nil
    // A password is being typed, or could be. No key is recorded.
    var guarded = false
    var preflight: (@MainActor () throws -> Void)? = nil
    var bounds: (@MainActor () throws -> CGRect?)? = nil
    let stillCurrent: @MainActor () throws -> Bool
}

typealias Element = [String: String]

extension Element {
    var written: Self {
        let editable = ["AXTextField", "AXTextArea", "AXComboBox"].contains(self["role"] ?? "")
        return filter { !$0.value.isEmpty || ($0.key == "value" && editable) }
    }
}

private func sameFields(_ lhs: Element, _ rhs: Element) -> Bool {
    lhs.count == rhs.count && lhs.allSatisfy { sameText($0.value, rhs[$0.key]) }
}

func nonemptyTitle(_ value: String?) -> String? {
    guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return value
}

func normalizedTitle(_ title: String) -> String {
    title.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                  locale: Locale(identifier: "en_US_POSIX"))
}

struct Selection: Equatable {
    let range: NSRange?
    let text: String?
    let items: [Element]
    var rowIndices: [Int]? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.range == rhs.range && lhs.rowIndices == rhs.rowIndices && sameText(lhs.text, rhs.text) &&
            lhs.items.elementsEqual(rhs.items, by: sameFields)
    }

    var nonempty: Bool {
        (range?.length ?? 0) > 0 || !(text ?? "").isEmpty || !items.isEmpty
    }
}

struct Snapshot {
    /// Equality of published screen data only. Never compare raw page
    /// identities here: a masked query must not generate an event. Lengths
    /// separate fields and multiline rows without copying the entire tree.
    var screenDigest: SHA256.Digest { screenDigest(replacing: nil) }
    // Only a successfully published focused editor may contribute an
    // alternate comparison. Its label, Help, position and state still count.
    // This projection is never written or used as a replay base.
    var focusedEditor: AnyHashable? = nil
    var projection: (index: Int, row: String)?
    var withheldSlot: Int? = nil
    func screenDigest(replacing alternate: (index: Int, row: String)?) -> SHA256.Digest {
        var hash = SHA256()
        func number(_ value: Int64) {
            withUnsafeBytes(of: value.bigEndian) { hash.update(bufferPointer: $0) }
        }
        func text(_ value: String?) {
            guard var value else { number(-1); return }
            number(Int64(value.utf8.count))
            value.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        text(title)
        text(url)
        number(Int64(rows.count))
        for (i, row) in rows.enumerated() {
            if let alternate, i == alternate.index { text(alternate.row) }
            else { text(row) }
        }
        for name in nodeIDs.keys.sorted() {
            guard let ids = nodeIDs[name] else { continue }
            text(name)
            number(Int64(ids.count))
            ids.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }
        if let shown { shown.rows.forEach { number(Int64($0)) } }
        return hash.finalize()
    }

    struct DropWindow {
        let app: AppInfo
        let number: Int64
        let title: String?
        let url: String?
    }
    var title: String?
    let url: String?
    // A complete tree always has a root. Empty means there is no AX base.
    var rows: [String]
    var target: Element?
    var selection: Selection?
    var origin: Element?
    // Transient only. Neither a URL nor a reused AX handle alone proves
    // the same document is still present.
    struct Document: Equatable {
        let areas: [AnyHashable]
        let digest: SHA256.Digest?
        var singleAddress: SHA256.Digest?
        private(set) var heading: SHA256.Digest?

        mutating func rememberHeading(of page: WebPage) {
            if let text = nonemptyTitle(page.title) ?? nonemptyTitle(page.label) {
                heading = SHA256.hash(data: Data(text.utf8))
            }
        }

        func mirrors(_ title: String?) -> Bool {
            guard singleAddress != nil, let heading, let text = nonemptyTitle(title) else { return false }
            return heading == SHA256.hash(data: Data(text.utf8))
        }

        // A different public heading may arrive with asynchronously
        // loaded text. Only allow this on the existing post-click read,
        // for the same live AX area and the same complete HTTP(S) URL.
        func follows(_ prior: Self) -> Bool {
            areas == prior.areas && (digest == prior.digest ||
                (singleAddress != nil && singleAddress == prior.singleAddress))
        }
    }
    var document = Document(areas: [], digest: nil)
    /// The pages that the website rules go by, without the frames in them.
    var pages: [AnyHashable] = []
    // Slots in this complete frame, including unchanged rows. Never AX
    // object identities. No entry means unknown, not an enabled control.
    var nodeIDs: [String: [Int64]] = [:]
    // A mouse target can differ from focus. Reuse the value already read for
    // a published tree or target without another AX request.
    var focusedValue: String? = nil
    // A window can be complete as an AX read before its text controls
    // have been attached. Only count values actually rendered in the tree.
    var renderedEditors = Set<AnyHashable>()
    var selectedState: SelectionHint?
    var edit: VisibleEdit? = nil
    var drop: DropWindow? = nil
    // AX identities only. Neither these nor the selected-state handles
    // are part of an event or a replay checksum.
    var popup = Set<AnyHashable>()

    /// Nil if nothing could be confirmed.
    var shown: ShownRows?
    /// Known gaps in the tree.
    var missing: [MissingPart] = []
    /// Nil where only an editor was read.
    var clues: SourceClues?
    /// While it was being read.
    var read: ClosedRange<Moment>?
    /// Only where all of the window was walked through.
    var layout: WindowLayout?
    var editorFields: Element? {
        target?.filter { ["role", "subrole", "identifier", "value"].contains($0.key) }
    }

    func confirmsEditor(_ prior: Snapshot) -> Bool {
        guard let target = editorFields, let previous = prior.editorFields else { return false }
        // Both window titles have passed the session's privacy policy. A
        // public rename cannot change the identity of the tracked editor.
        return document == prior.document && sameFields(target, previous)
    }

    /// Nil means the descriptors cannot be compared. False means the same
    /// editor's unmarked context changed too. Neither result authorizes
    /// substituting the older value for a command's actual target.
    func preservesMarkedContext(of prior: Snapshot) -> Bool? {
        guard let mark = prior.edit, mark.source == .axMarkedText, document == prior.document, sameText(title, prior.title),
              let target, let original = prior.target,
              let before = original["value"], let after = target["value"],
              sameFields(target.filter { $0.key != "value" }, original.filter { $0.key != "value" })
        else { return nil }
        return preservesSurroundings(before, mark.range, after)
    }
}

/// Excludes values. A collapsed caret is relevant only on an explicit
/// selection notice adjacent to a verified navigation command.
struct SelectionHint: Equatable {
    let target: AnyHashable
    let range: NSRange?
    let items: [AnyHashable]
}

enum SnapshotScope {
    case tree, selection, editor
}

@MainActor
extension Observation {
    func selectionHint(includeCaret: Bool = false) throws -> SelectionHint? {
        guard let target else { return nil }
        let selected = try target.selection(content: false)
        let range = selected.range.flatMap { ($0.length > 0 || includeCaret) && $0.location != NSNotFound ? $0 : nil }
        let items = selected.items ?? []
        guard range != nil || !items.isEmpty else { return nil }
        return SelectionHint(target: target.key, range: range, items: items.map { AnyHashable($0.key) })
    }

    /// Index only structural attributes first. Even an unfocused secure sibling
    /// invalidates the entire observation before asking for any control values.
    func snapshot(labelsPasswordFields: Bool = false, untitledPages: Bool = false, content: Bool,
                  scope: SnapshotScope, includeRows: Bool = false, pairSelection: Bool = false,
                  rowHit: Bool = false, applicationName: String? = nil,
                  rejected: ((AnyHashable, String, Bool) -> Bool)? = nil,
                  sameDocument: ((Snapshot.Document) -> Bool)? = nil,
                  websites: WebsiteScope? = nil, privateTitle: ((String) -> Bool)? = nil,
                  dropWebsites: WebsiteScope? = nil, privateDropTitle: ((String) -> Bool)? = nil,
                  displays: (() -> [CGRect]?)? = nil, layout: WindowLayout? = nil) throws -> Snapshot {
        let began = Moment.now
        // A missing title is omitted. A named window in structure-only mode
        // keeps the existing redacted placeholder.
        func reported(_ value: String?) -> String? { nonemptyTitle(value).map { content ? $0 : "" } }
        var structures = [Node.Key: (element: Element, dropping: Bool)]()
        var tableChildren = [Node.Key: [Node]]()
        var tables: [Node] = []
        var nodes: [(Node, Int, Bool?)] = []
        var menuNodes = Set<Node.Key>()
        var areas: [(node: Node, dropping: Bool, primary: Bool)] = []
        var links = Set<Node.Key>()
        var renderTree = scope == .tree
        var budget = TreeBudget()
        var treeNodes = 0, truncated = false, unread: [MissingPart.Reason: Int] = [:]
        var passwords = Set<Node.Key>(), doubtful: [Node] = [], marked = false
        func inspect(_ node: Node, inTree: Bool, dropping: Bool, rendering: Bool) throws -> (Element, [Node], Bool?) {
            let labelled = labelsPasswordFields && inTree && !dropping
            let (role, subrole, found, enabled) = try node.structure(readEnabled: rendering, allowPassword: labelled)
            let password = role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole 
            marked = marked || password
            let hiding = password || !labelled ? .no : node.hiding(role: role)
            if hiding == .perhaps { doubtful.append(node) }
            if hiding != .no { passwords.insert(node.key) }
            if password, !labelled { Refusals.count &+= 1 }
            if password, labelled { passwords.insert(node.key) }
            // Whatever the field contains belongs to its value.
            let children = password || hiding != .no ? [] : found
            guard !password || labelled,
                  role != "AXWebArea" || untitledPages || (dropping ? nonemptyTitle(drop?.title) != nil :
                      nonemptyTitle(title) != nil && (accessibilityTitle == nil || nonemptyTitle(accessibilityTitle) != nil)) else {
                throw ReadFailure.privacy
            }
            var element = ["role": role]
            if let subrole { element["subrole"] = subrole }
            guard element.values.allSatisfy({ value in
                value.hasPrefix("AX") && value.utf8.count <= 128 &&
                value.utf8.allSatisfy { $0 > 32 && $0 < 127 }
            }) else { throw ReadFailure.unavailable }
            // AXEnabled and AXValue are independent (e.g. an unchecked
            // checkbox can become disabled). Retain every explicit state.
            return (element, children, enabled)
        }

        func skips(_ node: Node, _ failure: ReadFailure) -> Bool {
            guard node.skipsUnreadable, !node.nearDeadline else { return false }
            switch failure {
            case .unavailable, .unstable, .beyond, .noWindow: return true
            default: return false
            }
        }

        // Rendering limits never shorten the privacy scan. Use a stack so
        // deeply nested AX graphs do not consume the call stack.
        func walk(_ start: Node, inTree: Bool = false, dropping: Bool = false) throws {
            var pending = [(start, 0, false)]
            while let (node, depth, inPage) = pending.popLast() {
                if let seen = structures[node.key] {
                    guard seen.dropping == dropping else { throw ReadFailure.privacy }
                    continue
                }
                let (element, children, enabled): (Element, [Node], Bool?)
                do { (element, children, enabled) = try inspect(node, inTree: inTree, dropping: dropping, rendering: inTree && renderTree && !truncated) }
                catch let failure as ReadFailure {
                    // Placeholders and controls that just closed. A privacy
                    // veto or a spent time budget still ends the whole read.
                    guard inTree, node.key != root.key, skips(node, failure) else { throw failure }
                    unread[failure == .beyond ? .overLimit : .readFailed, default: 0] += 1
                    continue
                }
                structures[node.key] = (element, dropping)
                let area = element["role"] == "AXWebArea"
                if area {
                    // Detached selection and focus handles cannot authorize
                    // a document missing from the actual window hierarchy.
                    guard inTree || dropping else { throw ReadFailure.privacy }
                    areas.append((node, dropping, !inPage))
                }
                if content && renderTree && inTree && inPage && element["role"] == "AXLink" { links.insert(node.key) }
                if scope != .editor {
                    switch element["role"] {
                    case kAXTableRole:
                        tables.append(node)
                        tableChildren[node.key] = children
                    case kAXMenuRole where inTree && renderTree:
                        menuNodes.insert(node.key)
                        menuNodes.formUnion(children.map(\.key))
                    case kAXRowRole, kAXCellRole: tableChildren[node.key] = children
                    default: break
                    }
                }
                if inTree && renderTree {
                    // The rows up to the limit stay. The scan itself goes on.
                    treeNodes += 1
                    var next = budget
                    next.reserveRow(depth: depth)
                    if truncated || nodes.count == TreeBudget.slots || !next.fits { truncated = true } else {
                        budget = next
                        nodes.append((node, depth, enabled))
                    }
                }
                for child in children.reversed() { pending.append((child, depth + 1, inPage || area)) }
            }
        }

        /// One control and what contains it, where the pages of the window are
        /// known. The rules are the same: no password field, and every page
        /// is asked for its address again. False where that is not enough.
        func walkUp(_ layout: WindowLayout) -> Bool {
            guard scope != .tree, labelsPasswordFields, untitledPages, drop == nil, origin == nil, !rowHit else { return false }
            do {
                structures[root.key] = (try inspect(root, inTree: true, dropping: false, rendering: false).0, false)
                for key in layout.areas {
                    guard let node = root.other(key), case let (role, subrole, _) = try node.above(), role == "AXWebArea" else { return false }
                    var element = ["role": role]
                    element["subrole"] = subrole
                    structures[node.key] = (element, false)
                    areas.append((node, false, layout.primary.contains(key)))
                }
                guard let target, target.key != root.key else { return true }
                var node = target
                for step in 0..<128 {
                    let (role, subrole, parent) = try node.above()
                    guard role != kAXSecureTextFieldSubrole, subrole != kAXSecureTextFieldSubrole, node.hiding(role: role) == .no,
                          role != "AXWebArea" || layout.areas.contains(AnyHashable(node.key)), let parent else { return false }
                    if step == 0 {
                        guard ![kAXTableRole, kAXRowRole, kAXCellRole, kAXOutlineRole, kAXListRole, kAXMenuRole, kAXMenuItemRole, kAXBrowserRole].contains(role) else { return false }
                        if structures[node.key] == nil { structures[node.key] = (try inspect(node, inTree: true, dropping: false, rendering: false).0, false) }
                    }
                    if parent.key == root.key { return true }
                    node = parent
                }
                return false
            } catch { return false }
        }
        let whole = layout.map { !walkUp($0) } ?? true
        if whole {
            structures.removeAll()
            areas.removeAll()
            passwords.removeAll()
            doubtful.removeAll()
            marked = false
            try walk(root, inTree: true)
        }
        // Both privacy passes precede any value read. Only the primary
        // window contributes rows to its replay scope.
        if let drop { try walk(drop.root, dropping: true) }
        // One that says so itself explains the secure input. Else it can be
        // any of these, and the value stays when the focus has left.
        for node in doubtful { if marked { passwords.remove(node.key) } else { node.keepHidden() } }
        // AX may vend a selected row, focus or hit outside AXChildren. Check
        // its descendants for secure controls without inventing extra tree rows.
        // Focus or an action in a password field withholds the frame. So does
        // a control outside the tree, which could be a part of that field.
        func away(from node: Node?) throws {
            guard !passwords.isEmpty, let node else { return }
            guard !passwords.contains(node.key), structures[node.key] != nil else {
                Refusals.count &+= 1
                throw ReadFailure.privacy
            }
        }
        for node in [target, origin, focused] { try away(from: node) }
        if let target { try walk(target, dropping: drop != nil) }
        if let origin { try walk(origin) }
        let areaKeys = areas.map { AnyHashable($0.node.key) }
        if scope == .editor && !content {
            // Focus has left. The current hierarchy is evidence about
            // security and membership only. Never fetch a new document
            // label, address, selection or value for a previous editor.
            guard let target, target.key == focused?.key else { throw ReadFailure.privacy }
            return Snapshot(title: nil, url: nil, rows: [], target: structures[target.key]?.element,
                            selection: nil, origin: nil, document: .init(areas: areaKeys, digest: nil))
        }
        // The primary document must come from the window hierarchy. Never
        // promote a nested frame, an off-tree target or an outbound link.
        let includeAddress = content || sameDocument != nil || websites != nil || dropWebsites != nil
        let reportedTitle = reported(title)
        let dropTitle = reported(drop?.title)
        let primary = areas.filter { $0.primary && !$0.dropping }
        let secondary = areas.filter { $0.primary && $0.dropping }
        if websites?.requiresPage == true && primary.isEmpty || dropWebsites?.requiresPage == true && secondary.isEmpty {
            throw ReadFailure.privacy
        }
        var pages = [Node.Key: WebPage]()
        for area in areas {
            let page = try area.node.webPage(includeAddress: includeAddress)
            // A frame inside a page has no address of its own in the rules.
            if let websites = area.dropping ? dropWebsites : websites, websites.requiresPage {
                guard websites.permits(page.location) else { throw ReadFailure.privacy }
            }
            for field in [page.title, page.label].compactMap({ nonemptyTitle($0) }) {
                // A document's own title can be prose. The surrounding
                // window has independently passed its stricter mode check.
                let veto = area.dropping ? privateDropTitle : privateTitle
                if veto?(field) ?? normalizedTitle(field).contains("privat") { throw ReadFailure.privacy }
            }
            pages[area.node.key] = page
        }
        let primaryKeys = primary.map(\.node.key), secondaryKeys = secondary.map(\.node.key)
        // A missing web area URL does not imply that the window has no
        // document. Check the native address before reading any values.
        // Do not promote it to the URL of an attached web area.
        func nativeAddresses(_ node: Node, _ rule: WebsiteScope?, _ shown: [Node.Key], display: Bool) throws -> [(name: String, url: URL?)] {
            guard let rule, rule.policy != nil else { return display ? try node.windowAddresses() : [] }
            let values = try node.windowAddresses(), found = shown.compactMap { pages[$0]?.location }
            guard found.isEmpty ? rule.permits(page: nil, window: values.map(\.url)) : found.allSatisfy(rule.permits) else {
                Refusals.count &+= 1
                Refusals.places &+= 1
                throw ReadFailure.privacy
            }
            return values
        }
        let addresses = try nativeAddresses(root, websites, primaryKeys,
            display: (content || sameDocument != nil) && primary.isEmpty && scope != .editor)
        let native = addresses.first.flatMap(\.url)
        let dropAddresses = try drop.map {
            try nativeAddresses($0.root, dropWebsites, secondaryKeys, display: content && secondary.isEmpty)
        } ?? []
        func address(_ roots: [Node.Key], fallback: URL?) -> String? {
            guard content else { return nil }
            if roots.isEmpty { return WebPage.address(fallback) }
            guard roots.count == 1 else { return nil }
            return WebPage.address(pages[roots[0]]?.location)
        }
        let url = address(primaryKeys, fallback: native)
        let digest = includeAddress ? WebPage.identity(areas.compactMap { pages[$0.node.key] }, native: addresses.compactMap(\.url)) : nil
        var document = Snapshot.Document(areas: areaKeys, digest: digest)
        if areas.count == 1, let first = primary.first, let page = pages[first.node.key], let location = page.location,
           WebPage.host(location) != nil {
            document.singleAddress = SHA256.hash(data: Data(location.absoluteString.utf8))
            document.rememberHeading(of: page)
        }
        if sameDocument?(document) == false { throw ReadFailure.unstable }
        func confirmPages() throws {
            if websites?.policy != nil || (sameDocument != nil && areas.isEmpty),
               try root.windowAddresses().map(\.url?.absoluteString) != addresses.map(\.url?.absoluteString) {
                throw ReadFailure.unstable
            }
            if dropWebsites?.policy != nil, let drop,
               try drop.root.windowAddresses().map(\.url?.absoluteString) != dropAddresses.map(\.url?.absoluteString) {
                throw ReadFailure.unstable
            }
            for area in areas {
                guard try area.node.webPage(includeAddress: includeAddress) == pages[area.node.key] else {
                    throw ReadFailure.unstable
                }
            }
        }
        let textTarget = target.flatMap { structures[$0.key]?.element["role"] }.map {
            [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, kAXStaticTextRole].contains($0)
        } == true
        let sample = content && (pairSelection || rowHit) && textTarget && drop == nil && scope != .editor
            ? try target?.textSample(includeHelp: renderTree) : nil
        let selected = try sample?.selection ?? (drop == nil ? target?.selection(content: content && scope != .editor) : nil)
        var selectedRange = selected?.range.flatMap { range -> NSRange? in
            guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
                  range.length <= Int.max - range.location else { return nil }
            return range
        }
        let selectedItems = selected?.items ?? []
        for item in selectedItems { try away(from: item); try walk(item) }

        // One point-in-time value for both the AX row and any event payload.
        var described = Set<Node.Key>()
        var withheld = Set<Node.Key>()
        var selectedText = selected?.text
        func readContent(_ node: Node, forTree: Bool) throws -> (element: Element, help: String?, location: URL?) {
            guard var element = structures[node.key]?.element else { throw ReadFailure.unavailable }
            var help: String?
            var location: URL?
            if content, described.insert(node.key).inserted {
                var fields = Element()
                let web = pages[node.key] != nil || links.contains(node.key)
                if passwords.contains(node.key) {
                    fields = try node.passwordLabel()
                } else if node.key == target?.key, let sample {
                    fields = sample.fields
                    help = sample.help
                } else {
                    do { (fields, help, location) = try node.content(includeHelp: forTree, webRole: web ? element["role"] : nil) }
                    catch let failure as ReadFailure {
                        guard node.key != root.key, node.key != target?.key, node.key != focused?.key, pages[node.key] == nil,
                              skips(node, failure) else { throw failure }
                        unread[failure == .beyond ? .overLimit : .readFailed, default: 0] += 1
                    }
                }
                element.merge(fields) { old, _ in old }
                if sameText(help, fields["description"]) { help = nil }
                // A batch is not a transaction. Refuse a contradictory
                // UTF-16 projection without discarding the action or value.
                if textTarget, node.key == target?.key, let range = selectedRange, let value = fields["value"],
                   NSMaxRange(range) > value.utf16.count ||
                    (selected?.text.map { !sameText((value as NSString).substring(with: range), $0) } == true) {
                    selectedRange = nil
                    selectedText = nil
                }
                if let page = pages[node.key],
                   WebPage(title: fields["title"], label: fields["description"], location: location) != page {
                    throw ReadFailure.unstable
                }
                // The content batch can see a different title even when the
                // checks before and after traversal agree. Never publish it.
                if node.key == root.key {
                    let expected: String?
                    switch key {
                    case .local: expected = accessibilityTitle
                    case .system: expected = title
                    }
                    if !sameText(element["title"], expected) {
                        if case .system = key { throw ReadFailure.changedTitle(element["title"]) }
                        throw ReadFailure.privacy
                    }
                }
                if let drop, node.key == drop.root.key, !sameText(element["title"], drop.title) { throw ReadFailure.privacy }
                // Only an independently read, privacy-filtered field is
                // compared. Never serialize the rejected text in a tree,
                // action target, selection, or pending editor baseline.
                if let value = element["value"], rejected?(node.key, value, node.key == focused?.key) == true {
                    withheld.insert(node.key)
                    element["value"] = nil
                    for name in ["title", "description", "placeholder", "identifier"] where sameText(element[name], value) {
                        element[name] = nil
                    }
                    if sameText(help, value) { help = nil }
                    if node.key == target?.key {
                        selectedText = nil
                        selectedRange = nil
                    }
                }
                structures[node.key]?.element = element
            }
            return (element, help, location)
        }

        func describe(_ node: Node) throws -> Element {
            try readContent(node, forTree: false).element
        }

        if scope == .editor {
            // Preserve the structural privacy pass above, including secure
            // siblings. Only the verified focused editor contributes content.
            guard let target, target.key == focused?.key else { throw ReadFailure.privacy }
            // Traversing a large tree can outlast the focus that started it.
            if content, try !stillCurrent() { throw ReadFailure.privacy }
            let editor = try describe(target)
            try confirmPages()
            return Snapshot(title: reportedTitle, url: url, rows: [], target: editor,
                            selection: nil, origin: nil, document: document, focusedValue: editor["value"], read: began...(.now),
                            layout: whole && drop == nil ? WindowLayout(areas: areaKeys, primary: Set(primaryKeys.map { AnyHashable($0) })) : nil)
        }

        // Use only the already validated row → cell → static-text edges.
        // A cell's own button or editor stays an independent target.
        func labels(_ row: Node) -> [Node] {
            (tableChildren[row.key] ?? []).filter { structures[$0.key]?.element["role"] == kAXCellRole }
                .flatMap { tableChildren[$0.key] ?? [] }.filter { structures[$0.key]?.element["role"] == kAXStaticTextRole }
        }
        var hits: [Node] = [], selectedKeys = Set<Node.Key>(), visible: [Node] = []
        var selectedState: SelectionHint?
        for table in tables where renderTree || table.key == target?.key || rowHit {
            let rows = (tableChildren[table.key] ?? []).filter {
                let fields = structures[$0.key]?.element
                return fields?["role"] == kAXRowRole && fields?["subrole"] == kAXTableRowSubrole
            }
            if rowHit, let target {
                let matching = rows.filter { $0.key == target.key || labels($0).contains(where: { $0.key == target.key }) }
                if table.key == focused?.key, table.key == target.key || matching.count == 1,
                   let items = try table.selection(content: false).items {
                    selectedState = SelectionHint(target: table.key, range: nil, items: items.map { AnyHashable($0.key) })
                }
                hits += matching
            }
            let tableTitle = content && table.key == target?.key && scope == .selection
            guard renderTree || tableTitle else { continue }
            let state = try table.tableState()
            var keys = Set(rows.map(\.key))
            if tableTitle, state.visible.allSatisfy({ keys.contains($0.key) }) { visible = state.visible }
            if renderTree, !state.selected.isEmpty {
                for row in rows { keys.formUnion((tableChildren[row.key] ?? []).map(\.key)) }
                selectedKeys.formUnion(state.selected.map(\.key).filter { keys.contains($0) })
            }
        }
        func descriptor(_ node: Node) throws -> Element {
            var fields = try describe(node)
            guard content, nonemptyTitle(fields["title"]) == nil else { return fields }
            let rows: [Node]
            switch fields["role"] {
            case kAXTableRole: rows = visible
            case kAXRowRole: rows = [node]
            default: return fields
            }
            var values: [String] = []
            for row in rows {
                for label in labels(row) {
                    let text = try describe(label)
                    if let value = nonemptyTitle(text["value"]) ?? nonemptyTitle(text["title"]) { values.append(value) }
                }
            }
            if !values.isEmpty { fields["title"] = values.joined(separator: " ") }
            return fields
        }

        // The old reader understands only complete frames or treeLimit
        // without ax. Always verify the root title even on an omission.
        if scope == .tree && !renderTree { _ = try describe(root) }
        var rows: [String] = []
        var renderedEditors = Set<AnyHashable>()
        var projection: (index: Int, row: String)?, withheldSlot: Int?
        var nodeIDs: [String: [Int64]] = [:]
        // Optional Help must not consume space needed by a later window row.
        // Keep only already-filtered variants, bounded by the same wire budget.
        var helpRows: [(slot: Int, row: String, cost: Int)] = []
        var pendingHelpBytes = 0
        func omitHelp(at index: Int) {
            nodeIDs["helpOmitted", default: []].append(Int64(index))
            // A comparison projection containing omitted text must never
            // influence whether a later observation is considered unchanged.
            if projection?.index == index { projection = nil }
        }
        let seen = nodes.isEmpty ? nil : displays?()
        var shown = seen.map(ShownRows.init)
        for (index, (node, depth, enabled)) in nodes.enumerated() {
            if index > 0 && content && node.nearDeadline {
                if node.skipsUnreadable { SlowReads.expired = true; throw ReadFailure.unavailable }
                break
            }
            let (element, help, location) = try readContent(node, forTree: true)
            shown?.visit(index, depth: depth, element: element, frame: node.placement)
            let rowURL = WebPage.address(location)
            // "(disabled)" can also be literal title text. A localized
            // group name alone cannot distinguish an AXVideo container.
            if let enabled { nodeIDs[enabled ? "enabled" : "disabled", default: []].append(Int64(index)) }
            if element["subrole"] == "AXVideo" { nodeIDs["AXVideo", default: []].append(Int64(index)) }
            budget.charge("\(index) ")
            let prefix = String(repeating: "\t", count: depth) + "\(index) "
            func render(_ fields: Element, hiding: Bool, help: String?, using budget: inout TreeBudget) throws -> String {
                var row = try treeBody(fields, budget: &budget, windowTitle: index == 0 ? reportedTitle : nil,
                                       disabled: enabled == false)
                row.append("u", ", URL: ", rowURL, budget: &budget)
                row.append("h", ", Help: ", help, budget: &budget)
                var body = row.finish(budget: &budget)
                if hiding {
                    let marker = " (editor value withheld)"
                    budget.charge(marker)
                    body += marker
                }
                if selectedKeys.contains(node.key), fields["role"] == kAXRowRole || fields["role"] == kAXCellRole {
                    budget.charge(" selected")
                    body += " selected"
                }
                return prefix + body
            }
            if element["value"] != nil, element["role"] == kAXTextFieldRole || element["role"] == kAXTextAreaRole {
                renderedEditors.insert(node.key)
                if node.key == focused?.key {
                    var copy = element, scratch = budget
                    copy["value"] = nil
                    let alternate = try render(copy, hiding: true, help: help, using: &scratch)
                    if scratch.fits { projection = (index, alternate) }
                }
            }
            let hiding = withheld.contains(node.key)
            if hiding { withheldSlot = index }
            var detailed = budget, attempt = budget
            var rendered = try render(element, hiding: hiding, help: nil, using: &attempt)
            if !attempt.fits {
                // One huge text must not take the controls after it along.
                attempt = budget
                rendered = try render(element.filter { $0.key == "role" || $0.key == "subrole" }, hiding: hiding, help: nil, using: &attempt)
                guard attempt.fits else { break }
                unread[.overLimit, default: 0] += 1
                renderedEditors.remove(node.key)
                if projection?.index == index { projection = nil }
                budget = attempt
                rows.append(rendered)
                continue
            }
            budget = attempt
            rows.append(rendered)
            if let help, !help.isEmpty {
                let available = budget.remaining - pendingHelpBytes
                if help.utf8.count <= available {
                    detailed.chargeBytes(pendingHelpBytes)
                    let row = try render(element, hiding: hiding, help: help, using: &detailed)
                    if detailed.fits {
                        let extra = available - detailed.remaining
                        helpRows.append((index, row, extra))
                        pendingHelpBytes += extra
                        continue
                    }
                }
                omitHelp(at: index)
            }
        }
        // Another window can have come forward meanwhile.
        if shown != nil, displays?() != seen { shown = nil }
        truncated = truncated || (renderTree && rows.count < nodes.count)
        if truncated { nodeIDs = nodeIDs.mapValues { $0.filter { $0 < rows.count } }.filter { !$0.value.isEmpty } }
        if !rows.isEmpty {
            for variant in helpRows {
                if variant.cost <= budget.remaining {
                    rows[variant.slot] = variant.row
                    budget.chargeBytes(variant.cost)
                } else {
                    omitHelp(at: variant.slot)
                }
            }
            nodeIDs["helpOmitted"]?.sort()
        }
        // Separate application root, never a window child or popup. An
        // optional pair must not displace any already verified window row.
        if content, !rows.isEmpty, rows.count + 2 <= TreeBudget.slots, !root.nearDeadline,
           let name = nonemptyTitle(applicationName), name.utf8.count <= budget.remaining,
           try root.hasMenuItem(named: name) {
            budget.reserveRow(depth: 0)
            budget.reserveRow(depth: 1)
            budget.charge("\(rows.count) \(rows.count + 1) ")
            let bar = try treeBody(["role": kAXMenuBarRole], budget: &budget, windowTitle: nil).finish(budget: &budget)
            var menu = TreeRow("", budget: &budget)
            menu.append("a", "", name, budget: &budget)
            let entry = "\t\(rows.count + 1) " + menu.finish(budget: &budget)
            if budget.fits {
                rows.append("\(rows.count) " + bar)
                rows.append(entry)
            }
        }

        let eventTarget = hits.count == 1 ? hits.first : target
        let targetFields = try eventTarget.map { origin == nil ? try descriptor($0) : try describe($0) }
        let originFields = try origin.map(describe)
        var selection: Selection?
        if let selected {
            let items = try selectedItems.map(descriptor)
            if selectedRange != nil || selectedText != nil || selected.items != nil {
                if let whole = target.flatMap({ structures[$0.key]?.element["value"] }) {
                    selectedText = selectedText.map { Redaction.clean($0, in: whole, at: selectedRange) }
                }
                selection = Selection(range: selectedRange, text: content ? selectedText : nil, items: items)
                if includeRows, !items.isEmpty, let target, structures[target.key]?.element["role"] == kAXTableRole,
                   items.allSatisfy({ $0["role"] == kAXRowRole && $0["subrole"] == kAXTableRowSubrole }) {
                    selection?.rowIndices = try target.rowIndices(for: selectedItems)
                }
            }
        }
        if !rowHit || targetFields?["role"] == kAXListRole, let target, target.key == focused?.key, let selection {
            selectedState = SelectionHint(target: target.key, range: selection.range,
                                          items: selectedItems.map { AnyHashable($0.key) })
        }
        let focusedValue = focused.flatMap { node -> String? in
            // A value visited only in a discarded row is not published
            // evidence and must not consume a pending editor notification.
            guard !rows.isEmpty || node.key == target?.key || node.key == origin?.key else { return nil }
            return structures[node.key]?.element["value"]
        }
        var missing = unread.sorted { $0.key.rawValue < $1.key.rawValue }.map { MissingPart("controls", $0.key, count: $0.value) }
        if truncated { missing.append(MissingPart("interface", .overLimit, count: treeNodes - rows.count)) }
        if guarded { missing.append(MissingPart("keyboard", .excluded)) }
        var clues: SourceClues?
        if content {
            clues = try primary.isEmpty ? SourceClues(addresses: addresses, identifier: root.windowIdentifier())
                : SourceClues(page: primary.count == 1 ? pages[primaryKeys[0]]?.location : nil)
        }
        let destination = drop.map {
            Snapshot.DropWindow(app: $0.app, number: $0.number, title: dropTitle, url: address(secondaryKeys, fallback: dropAddresses.first.flatMap(\.url)))
        }
        let popup = menuNodes.compactMap { key -> AnyHashable? in
            guard let role = structures[key]?.element["role"],
                  role == kAXMenuRole || role == kAXMenuItemRole else { return nil }
            return AnyHashable(key)
        }
        try confirmPages()
        return Snapshot(focusedEditor: focused.map { AnyHashable($0.key) }, projection: projection,
                        withheldSlot: withheldSlot, title: reportedTitle, url: url, rows: rows,
                        target: targetFields, selection: selection, origin: originFields, document: document, pages: primaryKeys.map { AnyHashable($0) },
                        nodeIDs: rows.isEmpty ? [:] : nodeIDs,
                        focusedValue: focusedValue, renderedEditors: rows.isEmpty ? [] : renderedEditors,
                        selectedState: hits.count <= 1 ? selectedState : nil, drop: destination,
                        popup: Set(popup), shown: rows.isEmpty ? nil : shown, missing: missing, clues: clues, read: began...(.now),
                        layout: whole && drop == nil ? WindowLayout(areas: areaKeys, primary: Set(primaryKeys.map { AnyHashable($0) })) : nil)
    }
}

/// Only tree prose uses localized role names. JSON descriptors keep the raw
/// AX role and subrole. Ask AppKit for the name so that structural-only mode
/// never has to trust arbitrary user text in an application's role label.
private func treeBody(_ element: Element, budget: inout TreeBudget, windowTitle: String?, disabled: Bool = false) throws -> TreeRow {
    guard let raw = element["role"] else { throw ReadFailure.unavailable }
    let role = NSAccessibility.Role(rawValue: raw)
    let subrole = element["subrole"].map { NSAccessibility.Subrole(rawValue: $0) }
    let name = role.description(with: subrole) ?? role.description(with: nil) ?? "container"
    var body = name.hasPrefix("AX") || role == .unknown ? "container" : name
    if raw == "AXWebArea" { body = "HTML content" }
    if disabled { body += " (disabled)" }
    var row = TreeRow(body, budget: &budget)
    // The same words can move between title and value, or an empty
    // control can acquire the exact text of its placeholder. Keep the
    // observed field boundaries in the row used for both diff and replay.
    let title = element["title"], value = element["value"]
    row.append("w", " ", windowTitle, budget: &budget)
    if !sameText(windowTitle, title) { row.append("t", " ", title, budget: &budget) }
    let description = element["description"]
    if !sameText(description, title) && !sameText(description, value) {
        row.append("d", ", Description: ", description, budget: &budget)
    }
    if role != .staticText || !sameText(value, title) { row.append("v", ", Value: ", value, budget: &budget) }
    if !sameText(element["placeholder"], value) {
        row.append("p", ", Placeholder: ", element["placeholder"], budget: &budget)
    }
    row.append("i", ", Identifier: ", element["identifier"], budget: &budget)
    return row
}

func stringValue(_ value: Any?) -> String? {
    switch value {
    case let text as String: return text
    case let text as NSAttributedString: return text.string
    case let number as NSNumber: return number.stringValue
    default: return nil
    }
}
