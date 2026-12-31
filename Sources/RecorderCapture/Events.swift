import Foundation
import RecorderStore

private typealias Body = [String: JSONValue]

private extension Dictionary where Key == String, Value == String {
    /// An empty name says nothing. An empty field does.
    var json: JSONValue { .object(written.mapValues(JSONValue.string)) }
}

extension Snapshot {
    /// The row number is a preorder slot, not an OS element handle. Insertion
    /// in the middle updates shifted rows so replay equals a fresh full tree.
    private func ax(since previous: [String]?) -> JSONValue {
        func full() -> JSONValue {
            return .object(["mode": .string("fullTree"), "text": .string(rows.joined(separator: "\n"))])
        }
        guard let previous else { return full() }
        var removal: String?
        if previous.count > rows.count {
            let last = previous.count - 1
            let span = last == rows.count ? "\(last)" : "\(rows.count)-\(last)"
            removal = "Removed element IDs: \(span)"
        }
        // A front insertion can renumber nearly every row. If the edit
        // markers cost more than the rows saved, send a self-contained
        // frame instead. Count JSON LF as two bytes in either form.
        var changed: [Int] = []
        let compareCost = previous.count != rows.count
        let removalCost = removal.map { $0.utf8.count + 2 } ?? 0
        var saved = 0
        for (id, row) in rows.enumerated() {
            if id < previous.count && row.utf8.elementsEqual(previous[id].utf8) {
                let remaining = rows.count + removalCost - saved
                if compareCost && remaining >= 0 {
                    saved += TreeBudget.encodedBytes(row, upTo: remaining) + 2
                }
                continue
            }
            if TreeRow.needsFullTree(row) { return full() }
            changed.append(id)
        }
        if compareCost, !changed.isEmpty, changed.count + removalCost >= saved { return full() }
        var edits = removal.map { [$0] } ?? []
        for id in changed {
            edits.append((id >= previous.count ? "+" : "~") + rows[id])
        }
        return .object(["mode": .string("diffFromPrevious"),
                        "text": .string(edits.isEmpty ? "no_change" : edits.joined(separator: "\n"))])
    }

    func event(_ event: Activity, app: AppInfo, windowID: Int64,
               previousRows: [String]?, previousNodes: [String: [Int64]]? = nil,
               firstCommandTree: Bool = false,
               compact: ((Snapshot) -> [String: JSONValue])? = nil) -> (String, [String: JSONValue]) {
        func window(_ id: Int64, _ title: String?, _ url: String?) -> JSONValue {
            var fields: Body = ["windowID": .int(id)]
            fields["title"] = title.map(JSONValue.string)
            fields["url"] = url.map(JSONValue.string)
            return .object(fields)
        }
        let primary = window(windowID, title, url)
        var body: Body = ["app": app.json, "window": primary]
        body["clues"] = clues?.json
        if event.requestsAX || firstCommandTree {
            // Not even the first row fitted.
            if rows.isEmpty { body["localAXOmission"] = .string("treeLimit") }
            else if let compact { body.merge(compact(self)) { $1 } }
            else {
                let tree = ax(since: previousRows)
                body["ax"] = tree
                var isDiff = false
                if case .object(let fields) = tree { isDiff = fields["mode"] == .string("diffFromPrevious") }
                if isDiff, !nodeIDs.isEmpty, nodeIDs == previousNodes {
                    // The lists can outweigh a small diff. Absent still
                    // means unknown, so state the repetition.
                    body["localAXNodesUnchanged"] = .bool(true)
                } else if !nodeIDs.isEmpty {
                    body["localAXNodes"] = .object(nodeIDs.mapValues { .array($0.map(JSONValue.int)) })
                }
            }
        }
        func endpoint(_ element: Element?, _ owner: JSONValue, application: AppInfo? = nil) -> JSONValue {
            var value: Body = ["app": (application ?? app).json, "window": owner]
            value["element"] = element?.json
            return .object(value)
        }
        func flags(_ modifiers: [CaptureAction.Modifier]) -> JSONValue? {
            modifiers.isEmpty ? nil : .array(modifiers.map { .string($0.rawValue) })
        }

        var payload = Body()
        payload["target"] = target?.json
        switch event {
        case .window:
            return ("window.changed", body)
        case .interfaceSnapshot:
            // An independently observed window state, at startup or
            // after a load. The original gesture has its own AX frame.
            return ("local.interface_snapshot", body)
        case .editorSnapshot:
            // First observed state missing from a previously written tree.
            // No change, keystroke, actor or application receipt is implied.
            body["window"] = window(windowID, title, nil)
            body["clues"] = nil
            body["editor"] = editorFields?.json
            return ("local.editor_snapshot", body)
        case .editorValue:
            // Local observation of a marked or settled value. No assertion
            // about its actor or acceptance and no change to AX replay.
            body["editor"] = editorFields?.json
            if let edit {
                body["edit"] = .object(["source": .string(edit.source.rawValue),
                                         "location": .int(Int64(edit.stored.oldRange.location)),
                                         "length": .int(Int64(edit.stored.insertedUTF16Length)),
                                         "text": .string(edit.stored.insertedText), "keyActivity": .bool(edit.keyActivity)])
                return ("local.editor_edit", body)
            }
            return ("local.editor_value_changed", body)
        case .selection, .observedSelection:
            if let items = selection?.items, !items.isEmpty {
                payload["selectedItems"] = .array(items.map(\.json))
                // Local extension. Zero-based positions in this table at
                // observation time, aligned with the original descriptors.
                if let indices = selection?.rowIndices, indices.count == items.count {
                    payload["localRowIndices"] = .array(indices.map { .int(Int64($0)) })
                }
            }
            if let text = selection?.text, !text.isEmpty { payload["selectedText"] = .string(text) }
            if let range = selection?.range {
                payload["selectedRange"] = .object(["location": .int(Int64(range.location)),
                                                    "length": .int(Int64(range.length))])
            }
            body["selection"] = .object(payload)
            if case let .observedSelection(context) = event {
                body["localContext"] = .string(context)
                return ("local.selection_changed", body)
            }
            return ("selection.changed", body)
        case .shortcut(let key, let modifiers, let includeAX):
            // Native text fields may also use their AX description
            // as a title on these tree-free commands. Preserve a real title.
            if !includeAX, key == "tab" || key == "return",
               var field = target, field["role"] == "AXTextField" || field["role"] == "AXTextArea",
               field["title"] == nil, let label = nonemptyTitle(field["description"]) {
                field["title"] = label
                payload["target"] = field.json
            }
            payload["keyEquivalent"] = .string(key)
            payload["modifiers"] = flags(modifiers)
            body["keyboard"] = .object(payload)
            return ("keyboard.shortcut", body)
        case .submit(let wasNonempty):
            if wasNonempty, var field = target, field["role"] == "AXTextField", field["value"] == "" {
                field["value"] = nil
                payload["target"] = field.json
            }
            payload["keyEquivalent"] = .string("return")
            body["keyboard"] = .object(payload)
            return ("keyboard.submit", body)
        case .textInput(let text):
            payload["text"] = .string(text)
            body["keyboard"] = .object(payload)
            return ("keyboard.text_input", body)
        case .click(let button, _, let modifiers), .contextMenu(let button, let modifiers, _):
            // Observation of this hit, not a claim the click caused a
            // selection. Keep carets too. Never attach the text selection
            // of a table descendant to a promoted row or cell.
            if event.clickCount != nil, let range = selection?.range, let role = target?["role"],
               ["AXTextArea", "AXTextField", "AXComboBox", "AXStaticText"].contains(role) {
                var local: Body = ["selectedRange": .object(["location": .int(Int64(range.location)),
                                                           "length": .int(Int64(range.length))])]
                if let text = selection?.text, !text.isEmpty, let value = target?["value"],
                   NSMaxRange(range) <= value.utf16.count,
                   sameText((value as NSString).substring(with: range), text) {
                    local["selectedText"] = .string(text)
                }
                body["localSelection"] = .object(local)
            }
            payload["button"] = .string(button.rawValue)
            if let count = event.clickCount, count > 1 { payload["clickCount"] = .int(Int64(count)) }
            payload["modifiers"] = flags(modifiers)
            body["mouse"] = .object(payload)
            if case .contextMenu = event { return ("mouse.context_menu", body) }
            return ("mouse.click", body)
        case .drag(let button, let modifiers, let count):
            payload["target"] = nil
            payload["button"] = .string(button.rawValue)
            // A real drag starts with a press. Keep an observed zero
            // or multiple count, but omit the ordinary one-press default.
            if count >= 0 && count != 1 { payload["clickCount"] = .int(Int64(count)) }
            payload["modifiers"] = flags(modifiers)
            payload["origin"] = endpoint(origin, primary)
            payload["destination"] = endpoint(target, drop.map { window($0.number, $0.title, $0.url) } ?? primary,
                                              application: drop?.app)
            body["mouse"] = .object(payload)
            return ("mouse.drag", body)
        }
    }
}

extension AppInfo {
    var json: JSONValue {
        .object(["bundleIdentifier": .string(bundle), "name": .string(name),
                 "processIdentifier": .int(Int64(pid))])
    }
}

/// The source resolves origin and destination to scoped AX nodes. The wire
/// event never needs a reference to a host view or a remote AX element.
enum Activity {
    case window, selection, editorSnapshot, editorValue, interfaceSnapshot
    case submit(wasNonempty: Bool)
    case observedSelection(String)
    case shortcut(String, [CaptureAction.Modifier], includeAX: Bool = true)
    case textInput(String)
    case click(CaptureAction.Button, Int, [CaptureAction.Modifier])
    case contextMenu(CaptureAction.Button, [CaptureAction.Modifier], clickCount: Int? = nil)
    case drag(CaptureAction.Button, [CaptureAction.Modifier], count: Int = 0)

    init(_ action: CaptureAction) {
        switch action {
        case .shortcut(let key, let flags): self = .shortcut(key.rawValue, flags)
        case .submit: self = .submit(wasNonempty: false)
        case .textInput(let text): self = .textInput(text)
        case .click(let button, let count, let flags):
            self = button == .left && flags.contains(.control)
                ? .contextMenu(button, flags, clickCount: count) : .click(button, count, flags)
        case .contextMenu(let button, let flags): self = .contextMenu(button, flags)
        case .drag(_, let button, let flags): self = .drag(button, flags)
        }
    }

    // A completed Control-click keeps the hit's selection and follow-up
    // eligibility. A popup notification alone supplies no release count.
    var clickCount: Int? {
        switch self {
        case .click(_, let count, _): return count
        case .contextMenu(_, _, let count): return count
        default: return nil
        }
    }

    /// Something the user did, not what was seen.
    var isInput: Bool {
        switch self {
        case .window, .selection, .editorSnapshot, .editorValue, .interfaceSnapshot, .observedSelection: return false
        default: return true
        }
    }

    var requestsAX: Bool {
        switch self {
        case .selection, .observedSelection, .textInput, .editorSnapshot, .editorValue: return false
        case .shortcut(_, _, let include): return include
        default: return true
        }
    }
}
