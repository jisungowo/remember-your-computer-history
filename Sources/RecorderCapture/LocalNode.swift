import AppKit
import Foundation

/// AppKit accessibility for an explicitly supplied window. No workspace, monitors,
/// accessibility permissions, key-window lookup or app activation on this path.
@MainActor
struct LocalNode: CaptureNode {
    let allowed: () -> Bool
    private func read<T>(_ value: @autoclosure () -> T) throws -> T {
        guard allowed() else { throw ReadFailure.privacy }
        let result = value()
        guard allowed() else { throw ReadFailure.privacy }
        return result
    }
    let element: NSAccessibilityProtocol
    let window: NSWindow

    var key: ObjectIdentifier { ObjectIdentifier(element as AnyObject) }

    static func observation(allowed: @escaping () -> Bool, window: NSWindow, target: NSView?,
                            action: CaptureAction?) throws -> Observation<Self> {
        // A hidden NSSecureTextField can disappear from accessibilityChildren.
        // Check the local hierarchy by type only, without reading control values.
        func checkControls() throws {
            guard let content = window.contentView else { throw ReadFailure.unavailable }
            var views = [content]
            while let view = views.popLast() {
                if view is NSSecureTextField || (view as? NSControl)?.cell is NSSecureTextFieldCell {
                    throw ReadFailure.privacy
                }
                views.append(contentsOf: view.subviews)
            }
        }

        func node(_ view: NSView) throws -> Self {
            guard view.window === window, !(view is NSSecureTextField) else { throw ReadFailure.privacy }
            if let cell = (view as? NSControl)?.cell {
                return Self(allowed: allowed, element: cell, window: window)
            }
            return Self(allowed: allowed, element: view, window: window)
        }

        try checkControls()
        var origin: LocalNode?
        if case let .drag(view, _, _) = action { origin = try node(view) }
        guard allowed() else { throw ReadFailure.privacy }
        let title = window.title
        guard allowed() else { throw ReadFailure.privacy }
        let accessibilityTitle = window.accessibilityTitle()
        guard allowed() else { throw ReadFailure.privacy }
        let focus = target ?? window.firstResponder as? NSView
        if origin != nil && target == nil { throw ReadFailure.privacy }
        if case .textInput = action {
            if let editor = focus as? NSTextView {
                guard editor.isEditable, !editor.hasMarkedText() else { throw ReadFailure.privacy }
            } else if let field = focus as? NSTextField, field.isEditable {
                if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() {
                    throw ReadFailure.privacy
                }
            } else { throw ReadFailure.privacy }
        }
        let root = Self(allowed: allowed, element: window, window: window)
        return Observation(key: .local(window), title: title, accessibilityTitle: accessibilityTitle, root: root,
                           target: try focus.map(node), origin: origin) {
            try checkControls()
            return allowed() && sameText(window.title, title) && allowed() && sameText(window.accessibilityTitle(), accessibilityTitle) &&
                (focus == nil || focus?.window === window) &&
                (!window.isVisible || NSApp.isActive)
        }
    }

    private func children(_ values: [Any]?) -> [Self] {
        // Some title-bar proxies do not implement NSAccessibilityProtocol.
        (values ?? []).compactMap { child in
            (child as? NSAccessibilityProtocol).map { Self(allowed: allowed, element: $0, window: window) }
        }
    }

    func structure(readEnabled: Bool) throws -> (role: String, subrole: String?, children: [Self], enabled: Bool?) {
        if element is NSSecureTextField || element is NSSecureTextFieldCell {
            throw ReadFailure.privacy
        }
        if let owner = try read(element.accessibilityWindow()) as? NSWindow, owner !== window {
            throw ReadFailure.privacy
        }
        let role = try read(element.accessibilityRole())
        // Unlike the system attribute, the AppKit getter has no "absent"
        // result. Do not turn its default on a container into control state.
        let control = element is NSControl || element is NSCell || element is NSMenuItem ||
            role == .button || role == .menuItem || role == .checkBox || role == .radioButton
        return (role?.rawValue ?? "AXUnknown", try read(element.accessibilitySubrole())?.rawValue,
                children(try read(element.accessibilityChildren())), readEnabled && control ? try read(element.isAccessibilityEnabled()) : nil)
    }

    func content(includeHelp: Bool) throws -> (Element, String?) {
        var fields = Element()
        fields["title"] = try read(element.accessibilityTitle())
        fields["description"] = try read(element.accessibilityLabel())
        fields["value"] = stringValue(try read(element.accessibilityValue()))
        fields["identifier"] = try read(element.accessibilityIdentifier())
        fields["placeholder"] = try read(element.accessibilityPlaceholderValue())
        // AppKit can vend the cell in AXChildren but put an explicit
        // label and identifier only on its owning control.
        if let cell = element as? NSCell, let view = cell.controlView as? NSControl,
           view.window === window, view.cell === cell {
            if nonemptyTitle(fields["identifier"]) == nil, let id = nonemptyTitle(try read(view.accessibilityIdentifier())) {
                fields["identifier"] = id
            }
            if nonemptyTitle(fields["description"]) == nil, let label = nonemptyTitle(try read(view.accessibilityLabel())) {
                fields["description"] = label
            }
        }
        return (fields, includeHelp ? try read(element.accessibilityHelp()) : nil)
    }

    func hasMenuItem(named name: String) throws -> Bool {
        guard let bar = try read(NSApp.accessibilityMenuBar()) as? NSAccessibilityProtocol,
              try read(bar.accessibilityRole()) == .menuBar else { return false }
        for case let item as NSAccessibilityProtocol in try read(bar.accessibilityChildren()) ?? [] {
            if try read(item.accessibilityRole()) == .menuBarItem, try read(item.accessibilityParent()) as AnyObject? === bar,
               sameText(try read(item.accessibilityTitle()), name) { return true }
        }
        return false
    }

    func selection(content: Bool) throws -> (range: NSRange?, text: String?, items: [Self]?) {
        let role = try read(element.accessibilityRole())
        let textual = role == .textArea || role == .textField || role == .comboBox
        let items = try read(element.accessibilitySelectedChildren()) ?? read(element.accessibilitySelectedRows())
        return (textual ? try read(element.accessibilitySelectedTextRange()) : nil,
                textual && content ? try read(element.accessibilitySelectedText()) : nil,
                items.map(children))
    }

    func tableState() throws -> (visible: [Self], selected: [Self]) {
        (children(try read(element.accessibilityVisibleRows())),
         children(try read(element.accessibilitySelectedRows())) + children(try read(element.accessibilitySelectedCells())))
    }

    func rowIndices(for items: [Self]) throws -> [Int]? {
        // Some AppKit row proxies do not implement NSAccessibilityProtocol.
        // Never force-cast those or synthesize a selected-item descriptor.
        guard let rows = try read(element.accessibilityRows()) else { return nil }
        let indices = try items.map { try read($0.element.accessibilityIndex()) }
        guard Set(indices).count == indices.count else { return nil }
        for (i, item) in zip(indices, items) {
            guard rows.indices.contains(i), try read(item.element.accessibilityWindow()) as? NSWindow === window,
                  rows[i] as AnyObject === item.element as AnyObject else { return nil }
        }
        guard let selected = try read(element.accessibilitySelectedRows()), selected.count == items.count,
              children(selected).map(\.key) == items.map(\.key) else { return nil }
        return indices
    }

    func windowURL() throws -> URL? {
        try read(element.accessibilityURL()) ?? (element is NSWindow ? read(window.representedURL) : nil)
    }

    func windowAddresses() throws -> [(name: String, url: URL?)] {
        let own = try read(element.accessibilityURL()), file = element is NSWindow ? try read(window.representedURL) : nil
        return [(kAXURLAttribute, own), (kAXDocumentAttribute, file)].compactMap { name, url in url.map { (name, $0) } }
    }

    func windowIdentifier() throws -> String? { try read(element.accessibilityIdentifier()) }

    func webPage(includeAddress: Bool) throws -> WebPage {
        guard try read(element.accessibilityRole())?.rawValue == "AXWebArea",
              try read(element.accessibilityWindow()) as? NSWindow === window,
              let parent = try read(element.accessibilityParent()) as? NSAccessibilityProtocol,
              try read(parent.accessibilityChildren())?.contains(where: { ($0 as AnyObject) === (element as AnyObject) }) == true
        else { throw ReadFailure.privacy }
        return WebPage(title: try read(element.accessibilityTitle()), label: try read(element.accessibilityLabel()),
                       location: includeAddress ? try read(element.accessibilityURL()) : nil)
    }
}
