import Foundation
import RecorderStore

/// One stored row, whichever file it is in, and what can be asked of it.
/// Every version so far is read. The texts were chosen by others and are
/// only ever given out as such.
struct Record {
    let line: Data
    let body: [String: Any]
    let kind: String
    let seen: Seen

    /// Nil for a line that is not a row with a kind and a time, or whose
    /// structure is not the recorder's.
    init?(_ line: Data, seen: Seen? = nil) {
        guard let body = Records.row(line), Self.isSound(body), let kind = body["kind"] as? String, let seen = seen ?? Seen(line) else { return nil }
        (self.line, self.body, self.kind, self.seen) = (line, body, kind, seen)
    }

    private func part(_ name: String, of value: [String: Any]? = nil) -> [String: Any] { Self.part(name, of: value ?? body) }
    private static func part(_ name: String, of value: [String: Any]) -> [String: Any] { value[name] as? [String: Any] ?? [:] }
    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), !CFNumberIsFloatType(number) else { return nil }
        return number.int64Value
    }

    /// Orders the rows of a session. Older rows have none.
    var tick: Int64? { Self.integer(part("observed")["tick"]).flatMap { $0 >= 0 && $0 < 1 << 53 ? $0 : nil } }
    var isMarker: Bool { kind.hasPrefix("session.") }
    var isClip: Bool { kind.hasPrefix("clipboard.") }
    var isSystem: Bool { kind.hasPrefix("system.") }
    /// Of a clipboard row, the application that was in front.
    var app: String? { (isClip ? body["foreground"] : part("app")["bundleIdentifier"]) as? String }

    // MARK: Its structure

    /// What stands outside of texts. A row in which any of it is something
    /// else, such as a sentence in the place of a name, is a damaged one.
    private indirect enum Shape: Sendable {
        case name, app, whole, number, truth, among(Set<String>), list(Shape), fields([String: Shape])

        private static func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte & 0xDF) && byte < 128 }

        func fits(_ value: Any) -> Bool {
            switch self {
            // Without a space or any other sign, so that no sentence passes for one.
            case .name: return (value as? String).map { (1...64).contains($0.utf8.count) && $0.utf8.allSatisfy { Self.isLetter($0) || $0 == 46 || $0 == 95 } } == true
            case .app: return (value as? String).map { (1...255).contains($0.utf8.count) && $0.utf8.allSatisfy { Self.isLetter($0) || (45...46).contains($0) || $0 == 95 || (48...57).contains($0) } } == true
            case .whole: return Record.integer(value) != nil
            case .number: return Sent.number(value) != nil || value is NSNull
            case .truth: return Sent.truth(value) != nil
            case .among(let known): return (value as? String).map(known.contains) == true
            case .list(let item): return (value as? [Any]).map { $0.count <= 100 && $0.allSatisfy(item.fits) } == true
            case .fields(let known): return (value as? [String: Any])?.allSatisfy { known[$0.key]?.fits($0.value) == true } == true
            }
        }
    }
    private static let missing = Shape.list(.fields(["part": .name, "reason": .among(["off", "noPermission", "readFailed", "overLimit", "excluded", "unknown"]), "count": .whole, "length": .whole]))
    private static let answers = Shape.among(["yes", "no", "unknown"]), readings = Shape.fields(["any": .number, "key": .number, "click": .number, "move": .number, "scroll": .number])
    /// By the place in the row, with the fields that are given out of it.
    private static let shapes: [(place: String?, fields: [String: Shape])] = [
        (nil, ["kind": .name, "missing": missing, "input": .fields(["sourceProcess": .whole, "sourceState": .whole, "targetProcess": .whole])]),
        ("app", ["bundleIdentifier": .app]), ("observed", ["route": .name]), ("clues", ["urlFrom": .name, "unknown": .list(.name)]), ("mouse", ["button": .name]), ("ax", ["mode": .name]),
        ("returned", ["tick": .number, "count": .whole]), ("edit", ["source": .name]), ("scroll", ["direction": .among(["up", "down", "left", "right"]), "points": .fields(["x": .number, "y": .number]), "events": .whole])
    ]
    private static let clipShape: [String: Shape] = ["foreground": .app, "digest": .app, "change": .whole, "missed": .whole, "count": .whole, "truncated": .truth, "bytes": .whole]
    private static let systemShape: [String: Shape] = ["idle": .fields(["hid": readings, "session": readings]), "change": .name,
                                                       "state": .fields(["locked": answers, "displayAsleep": answers, "asleep": answers, "userAway": answers])]

    private static func isSound(_ body: [String: Any]) -> Bool {
        func fits(_ fields: [String: Shape], _ value: [String: Any]) -> Bool { fields.allSatisfy { name, shape in value[name].map { $0 is NSNull || shape.fits($0) } ?? true } }
        guard shapes.allSatisfy({ place, fields in fits(fields, place.map { part($0, of: body) } ?? body) }), let kind = body["kind"] as? String else { return false }
        return (!kind.hasPrefix("clipboard.") || fits(clipShape, body)) && (!kind.hasPrefix("system.") || fits(systemShape, body))
    }

    // MARK: What it was

    static let actions = ["copy", "cut", "paste", "input", "return", "submit", "escape", "shortcut", "click", "context_menu", "drag", "scroll",
                          "selection", "editor", "snapshot", "window", "activate", "deactivate", "clipboard", "system", "other"]
    /// What can be asked for: these words, or a kind as the files have it.
    static let names = actions + kinds.keys.sorted() + ["keyboard.shortcut", "clipboard.text", "clipboard.files", "clipboard.other", "clipboard.empty", "system.idle", "system.state"]
    func isAsked(_ name: String?) -> Bool { name == nil || name == action || name == kind }
    private static let kinds = [
        "keyboard.text_input": "input", "keyboard.submit": "submit", "local.interface_snapshot": "snapshot", "local.editor_snapshot": "editor",
        "local.editor_value_changed": "editor", "local.editor_edit": "editor", "local.selection_changed": "selection", "selection.changed": "selection",
        "app.activated": "activate", "app.deactivated": "deactivate", "local.front_ended": "deactivate", "window.changed": "window", "local.interface_returned": "snapshot",
        "mouse.click": "click", "mouse.drag": "drag", "mouse.scroll": "scroll", "mouse.context_menu": "context_menu"
    ]

    /// A copy is the command, not a change of the clipboard, which has rows of its own.
    var action: String {
        if isClip { return "clipboard" }
        if isSystem { return "system" }
        guard kind == "keyboard.shortcut" else { return Self.kinds[kind] ?? "other" }
        let keyboard = part("keyboard"), key = keyboard["keyEquivalent"] as? String ?? "", modifiers = keyboard["modifiers"] as? [String]
        if modifiers == ["command"] { return ["c": "copy", "x": "cut", "v": "paste"][key.lowercased()] ?? "shortcut" }
        return ["return", "escape"].contains(key) && (modifiers?.isEmpty ?? (keyboard["modifiers"] == nil)) ? key : "shortcut"
    }

    /// The keys together, such as `command+c`.
    var command: String? {
        guard kind == "keyboard.shortcut" || kind == "keyboard.submit", let key = part("keyboard")["keyEquivalent"] as? String else { return nil }
        return ((part("keyboard")["modifiers"] as? [String] ?? []) + [key]).joined(separator: "+")
    }

    /// Rows with the same one can be told as one, see `Query.folded`.
    var fold: Int? {
        if isClip { return (body["digest"] as? String).flatMap { $0.isEmpty ? nil : [kind, $0].hashValue } }
        guard action == "shortcut", let command else { return nil }
        return [command, app ?? "", "\(Self.integer(part("window")["windowID"]) ?? 0)", part("window")["title"] as? String ?? ""].hashValue
    }

    /// Whether the session said that it records such a row at all. One that
    /// was off and left rows all the same contradicts itself.
    func isCovered(_ run: Live.Run) -> Bool {
        if isClip { return run.textClipboard != false }
        if kind == "keyboard.text_input" { return run.keyboardText != false }
        if kind.hasPrefix("keyboard."), run.keyboardCommands == false { return false }
        return run.content || (action != "editor" && ["ax", "editor", "edit"].allSatisfy { body[$0] == nil })
    }

    /// Password fields and secure input. They are not written, and what is
    /// there all the same is not given out.
    var isProtected: Bool { Self.isProtected(body) }
    static func isProtected(_ body: [String: Any]) -> Bool {
        func part(_ name: String, of value: [String: Any]? = nil) -> [String: Any] { Self.part(name, of: value ?? body) }
        func secure(_ element: [String: Any]) -> Bool { (element["subrole"] as? String)?.lowercased().contains("secure") == true }
        /// That it was clicked is no secret. What it held is, wherever it stands.
        func told(_ element: [String: Any]) -> Bool { secure(element) && element["value"] != nil }
        func input(_ app: [String: Any]) -> Bool { app["secureInput"] as? Bool == true }
        if input(part("app")) || secure(part("editor")) || (part("selection")["selectedItems"] as? [[String: Any]])?.contains(where: secure) == true || ["keyboard", "selection"].contains(where: { secure(part("target", of: part($0))) }) || told(part("target", of: part("mouse"))) { return true }
        return ["origin", "destination"].contains { let end = part($0, of: part("mouse")); return input(part("app", of: end)) || told(part("element", of: end)) }
    }

    // MARK: What it says

    static let fields = ["title", "url", "screen", "selected", "selected_items", "input", "committed", "command", "editor", "edit", "button", "clipboard", "app", "click_selected",
                         "click_value", "selection_target", "origin_title", "origin_control", "destination_title", "destination_control",
                         "document", "window_identifier"]
    /// Rebuilt from the rows before, so only when one row is read.
    static let rebuilt = ["full_screen", "on_screen"]
    private static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXStaticText"]

    /// The whole tree, or only what changed since the one before.
    private var screen: String? {
        let tree = part("ax")
        // How such a difference says that there was none.
        if tree["mode"] as? String == "diffFromPrevious", tree["text"] as? String == "no_change" { return nil }
        guard tree["mode"] as? String == "rowEdits" else { return tree["text"] as? String }
        return (tree["edits"] as? [Any] ?? []).flatMap { ($0 as? [String: Any])?["rows"] as? [String] ?? [] }.joined(separator: "\n")
    }

    /// Named and in order. Never masked here.
    var texts: [(name: String, text: String)] {
        var out = [(name: String, text: String)]()
        /// An empty one is kept only where it says that something was cleared.
        func add(_ name: String, _ value: Any?, empty: Bool = false) {
            if let text = value as? String, empty || !text.isEmpty { out.append((name, text)) }
        }
        if isClip {
            let paths = body["paths"] as? [Any]
            add("clipboard", body["text"] ?? paths.map { $0.compactMap { $0 as? String }.joined(separator: "\n") })
            add("url", body["url"])
            return out
        }
        let selection = part("selection"), window = part("window"), mouse = part("mouse"), clues = part("clues")
        add("title", window["title"])
        add("url", window["url"])
        add("screen", screen)
        add("selected", selection["selectedText"])
        add("selected_items", (selection["selectedItems"] as? [[String: Any]])?.compactMap { item in
            ["title", "value", "description"].lazy.compactMap { item[$0] as? String }.first { !$0.isEmpty }
        }.joined(separator: "\n"))
        if kind == "keyboard.text_input" { for (name, key) in [("input", "text"), ("committed", "committed")] { add(name, part("keyboard")[key]) } }
        add("command", command)
        if let editor = editor {
            add("editor", editor, empty: true)
            if kind == "local.editor_edit" { add("edit", part("edit")["text"], empty: true) }
        }
        if kind == "mouse.click" {
            let hit = part("target", of: mouse)
            add("button", hit["title"])
            if !part("localSelection").isEmpty, Self.textRoles.contains(hit["role"] as? String ?? "") {
                add("click_selected", part("localSelection")["selectedText"])
                add("click_value", hit["value"], empty: true)
            }
        }
        add("app", part("app")["name"])
        if action == "selection" { add("selection_target", part("target", of: selection)["value"], empty: true) }
        if kind == "mouse.drag" {
            for side in ["origin", "destination"] {
                let end = part(side, of: mouse)
                guard (Self.integer(part("app", of: end)["processIdentifier"]) ?? 0) > 0, (Self.integer(part("window", of: end)["windowID"]) ?? 0) > 0 else { continue }
                add(side + "_title", part("window", of: end)["title"])
                add(side + "_control", part("element", of: end)["title"])
            }
        }
        add("document", clues["document"])
        add("window_identifier", clues["windowIdentifier"])
        return out
    }

    /// A value that was seen in a text field. Empty is a value.
    private var editor: String? {
        let editor = part("editor")
        guard action == "editor", ["AXTextArea", "AXTextField"].contains(editor["role"] as? String ?? "") else { return nil }
        return editor["value"] as? String
    }

    /// What was operated on, in a word.
    var target: String {
        let element: [String: Any] = ["mouse", "keyboard", "selection"].map { part("target", of: part($0)) }.first { !$0.isEmpty } ?? [:]
        return element["title"] as? String ?? element["role"] as? String ?? ""
    }
    var direction: String? { part("scroll")["direction"] as? String }

    /// What a row of this kind does not prove.
    private var unverified: [String] {
        switch kind {
        case "keyboard.shortcut", "keyboard.submit": return ["application_received", "action_succeeded"]
        case "keyboard.text_input": return ["final_text", "submission"]
        case "local.editor_snapshot": return ["same_editor", "continuous_focus", "author", "submission", "value_changed"]
        case "local.editor_value_changed": return ["same_editor", "continuous_focus", "author", "submission"]
        case "local.editor_edit": return ["same_editor", "continuous_focus", "author", "submission", "input_method"]
        case "mouse.scroll": return ["read", "author"]
        case "mouse.click":
            let read = part("localSelection")["selectedRange"] != nil && Self.textRoles.contains(part("target", of: part("mouse"))["role"] as? String ?? "")
            return !read ? [] : ["selection_cause", "same_version", "focused_target"]
        case "selection.changed", "local.selection_changed":
            let selection = part("selection"), items = selection["selectedItems"] as? [[String: Any]]
            var out = [String]()
            if let items {
                let table = (selection["localRowIndices"] as? [Any])?.count == items.count && !items.isEmpty
                if table || items.contains(where: { $0["identifier"] is String }) { out.append("same_underlying_object_across_selections") }
            } else if (selection["selectedText"] as? String ?? "").isEmpty { out.append("selection_cleared") }
            return out + (kind.hasPrefix("local.") ? ["selection_cause"] : [])
        case _ where isClip: return ["who_copied", "pasted"]
        case _ where isSystem: return ["presence"]
        default: return []
        }
    }

    /// Marks with a published meaning. Any other can be any text.
    private static let marks: Set<String> = ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType", "org.nspasteboard.AutoGeneratedType",
                                             "org.nspasteboard.source", "com.apple.is-remote-clipboard"]

    /// Names, reasons and numbers that the recorder or the system wrote. No text of others.
    var facts: [String: Any] {
        var out: [String: Any] = ["action": action, "kind": kind]
        func take(_ names: [String], from fields: [String: Any]) { for name in names { out[name] = fields[name] } }
        if !unverified.isEmpty { out["unverified"] = unverified }
        out["tick"] = tick
        take(["route"], from: part("observed"))
        take(["missing", "input"], from: body)
        if let from = part("clues")["urlFrom"] { out["url_from"] = from }
        if let unknown = part("clues")["unknown"] { out["source_unknown"] = unknown }
        if ["click", "context_menu"].contains(action) { out["mouse_button"] = part("mouse")["button"] }
        if let mode = part("ax")["mode"] as? String { out["screen_mode"] = mode }
        if ["local.interface_returned", "local.interface_snapshot"].contains(kind) { take(["returned"], from: body) }
        if kind == "local.editor_edit" { out["edit_source"] = part("edit")["source"] }
        if kind == "mouse.scroll" { out["scroll"] = part("scroll").filter { ["direction", "points", "events"].contains($0.key) } }
        if isClip {
            take(["digest", "change", "missed", "count", "truncated", "bytes"], from: body)
            let known = (body["marks"] as? [String] ?? []).filter(Self.marks.contains)
            if !known.isEmpty { out["marks"] = known }
        }
        if isSystem { take(["idle", "state", "change"], from: body) }
        return out
    }

    /// What the writer of a clipboard change says about itself.
    var claims: [String: Any] {
        guard isClip else { return [:] }
        var out = [String: Any]()
        out["writer"] = (body["writer"] as? String).map { String($0.prefix(200)) }
        if let marks = body["marks"] as? [String], !marks.isEmpty { out["marks"] = marks.prefix(24).map { String($0.prefix(120)) } }
        return out
    }

    /// The rows of a tree that were confirmed to be on the screen. Nothing is claimed about the others.
    func shown(of rows: [String]) -> String? {
        guard let marks = body["shown"] as? [String: Any] else { return nil }
        var out = [String]()
        for span in marks["rows"] as? [[Int]] ?? [] {
            guard span.count == 2, span[0] >= 0, span[1] >= 0, span[0] + span[1] <= rows.count else { return nil }
            out += rows[span[0]..<(span[0] + span[1])].map { String($0.drop { $0 == "\t" }) }
        }
        return out.joined(separator: "\n")
    }

    // MARK: What it is called

    /// The digest names a row. One that a deletion before it made whole keeps
    /// its name, as long as it says what it said then.
    static func name(_ line: Data) -> String {
        let head = Data(#","was":""#.utf8), length = head.count + 64 + 1 + 64 + 3
        guard line.count > length else { return Records.digest(line) }
        let tail = line.suffix(length)
        if tail.starts(with: head), tail.suffix(3) == Data("\"}\n".utf8) {
            let names = String(decoding: tail.dropFirst(head.count).dropLast(3), as: UTF8.self).split(separator: ":")
            if names.count == 2, Records.digest(line.dropLast(length) + Data("}".utf8)) == names[1] { return String(names[0]) }
        }
        return Records.digest(line)
    }
}
