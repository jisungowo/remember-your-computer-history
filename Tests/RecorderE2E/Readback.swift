import Foundation

struct Failure: Error { let description: String }

/// Helper
func check(_ result: Bool, _ description: String) throws {
    guard result else { throw Failure(description: description) }
    print("PASS \(description)")
}

// Independently decode the fields under test, in physical line order. SegmentVerifier
// also checks archive invariants but cannot know the intended controls or edits.
struct Event: Decodable {
    struct App: Decodable {
        let bundleIdentifier, name: String
        let processIdentifier: Int32
    }
    struct Window: Decodable {
        let windowID: Int64
        let title, url: String?
    }
    struct AX: Decodable { let mode, text: String }
    struct Selection: Decodable {
        struct Range: Decodable { let location, length: Int }
        let target: Element
        let selectedText: String?
        let selectedRange: Range?
    }
    struct Element: Decodable { let value, role: String? }
    struct Keyboard: Decodable {
        let keyEquivalent, text: String?
        let target: Element?
    }
    struct Mouse: Decodable {
        struct Endpoint: Decodable { let element: Element? }
        let origin, destination: Endpoint?
        let target: Element?
        let button: String?
        let clickCount: Int?
        let modifiers: [String]?
    }
    let id: Int64
    let kind, timestamp: String
    let app: App?
    let window: Window?
    let ax: AX?
    let selection: Selection?
    let keyboard: Keyboard?
    let mouse: Mouse?
}

struct Readback {
    struct Metadata: Decodable {
        let eventCount, suppressedEventCount: Int
        let startedAt: String
        let endedAt: String?
    }
    let metadataBytes, eventBytes: Data
    let metadata: Metadata
    let events: [Event]

    init(_ root: URL, _ segment: String) throws {
        let dir = root.appendingPathComponent(segment)
        metadataBytes = try Data(contentsOf: dir.appendingPathComponent("metadata.json"))
        eventBytes = try Data(contentsOf: dir.appendingPathComponent("events.jsonl"))
        let decoder = JSONDecoder()
        metadata = try decoder.decode(Metadata.self, from: metadataBytes)
        events = try eventBytes.split(separator: 0x0a).map { try decoder.decode(Event.self, from: $0) }
    }
}

// Optional decoding alone cannot distinguish absent keys from explicit null.
// Walk the serialized objects, including drag endpoints and nested selections.
private typealias Object = [String: Any]

/// Helper
private func validFields(_ value: Any) -> Bool {
    if let list = value as? [Any] { return !list.isEmpty && list.allSatisfy(validFields) }
    guard let object = value as? Object else { return true }
    if let field = object["secureInput"] {
        guard let flag = field as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else {
            return false
        }
    }
    if let field = object["clickCount"] {
        guard let count = field as? NSNumber, CFGetTypeID(count) != CFBooleanGetTypeID(), count.intValue != 1 else {
            return false
        }
    }
    return object.values.allSatisfy(validFields)
}

/// Spec: product.md 承诺和目标
func checkShapes(_ segments: Readback...) throws {
    let rows = segments.flatMap(\.events)
    let objects = try segments.flatMap { segment in
        try segment.eventBytes.split(separator: 0x0a).map { line -> Object in
            guard let object = try JSONSerialization.jsonObject(with: line) as? Object else {
                throw Failure(description: "expected event object")
            }
            return object
        }
    }
    try check(objects.allSatisfy(validFields), "no empty arrays, secureInput only if true and clickCount never 1, including nested objects")
    try check(rows.filter { $0.kind == "window.changed" || $0.kind == "local.interface_snapshot" }.allSatisfy {
        ($0.window?.windowID ?? 0) > 0 && $0.ax?.mode == "fullTree" &&
            $0.ax?.text.hasPrefix("0 ") == true && $0.ax?.text.contains("\n\t1 ") == true
    }, "each observed window or switch carries a full tree including children")
    try check(zip(rows, objects).allSatisfy { row, object in
        switch row.kind {
        case "app.activated", "app.deactivated":
            guard let app = object["app"] as? Object else { return false }
            return Set(object.keys) == ["id", "kind", "timestamp", "app", "observed", "missing"] &&
                Set(app.keys) == ["name", "bundleIdentifier", "processIdentifier"]
        case "selection.changed", "keyboard.text_input": return object["ax"] == nil
        case "mouse.click":
            guard let mouse = object["mouse"] as? Object else { return false }
            return mouse["clickCount"] == nil || (row.mouse?.clickCount ?? 0) > 1
        case "mouse.drag":
            guard let mouse = object["mouse"] as? Object else { return false }
            return mouse["target"] == nil && row.mouse?.clickCount == 0
        default: return true
        }
    }, "event-specific omissions match the stored JSON keys")
}
