import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记录项
@MainActor
func clickRangeChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let original = "📌12张"
        let ranges = [NSRange(location: 3, length: 1), NSRange(location: 2, length: 2),
                      NSRange(location: 0, length: 5), NSRange(location: 2, length: 0),
                      NSRange(location: 3, length: 0)]
        let window = item.window, view = item.text
        defer { app.fixtureHit = nil }
        for mode in ["mouse", "appkit", "readonly", "metadata"] {
            let content = mode != "metadata"
            view.isEditable = mode != "readonly"
            app.fixtureHit = view
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: content, recordActions: true)
                let session = CaptureSession(configuration: config, sink: store,
                                             source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false)
                })
                view.string = original
                view.setSelectedRange(NSRange(location: 5, length: 0))
                try session.start(pollingInterval: nil)
                if mode != "appkit" { try session.captureOwnAX(window: window) }
                let tap = mode == "appkit" ? nil : try session.watchOwnMouse(window: window)
                @MainActor func sample() throws {
                    if let tap {
                        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                            tap.event(type, try mouseValue(type))
                        }
                        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    } else {
                        try session.capture(window: window, target: view, action: .click())
                    }
                }
                for range in ranges {
                    view.string = original
                    view.setSelectedRange(range)
                    let focus = try ownElement(kAXFocusedUIElementAttribute)
                    var raw: CFTypeRef?, live = CFRange()
                    guard AXUIElementCopyAttributeValue(focus, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
                          let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
                          AXValueGetValue(raw as! AXValue, .cfRange, &live),
                          range == NSRange(location: live.location, length: live.length) else {
                        throw Failed(label: "fixture does not expose its exact UTF-16 range")
                    }
                    try sample()
                    if mode != "readonly" {
                        view.string = range.length == 0 ? "📌112张" : "📌18张"
                        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
                        try sample()
                    }
                }
                if tap != nil {
                    app.fixtureHit = item.button.cell
                    view.setSelectedRange(ranges[0])
                    try sample()
                }
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let clicks = rows.filter { $0["kind"] as? String == "mouse.click" }
            let observed = clicks.compactMap { ($0["localSelection"] as? [String: Any])?["selectedRange"] as? [String: Int] }
            print("RANGE \(mode) clicks=\(clicks.count) retained=\(observed.count)")
            let stride = mode == "readonly" ? 1 : 2
            try check("\(mode) each target owns the observed range with no new selection events",
                      observed.count == 5 * stride && clicks.count == observed.count + (mode == "appkit" ? 0 : 1) &&
                      !rows.contains { ($0["kind"] as? String)?.contains("selection") == true } &&
                      clicks.allSatisfy { $0["selection"] == nil && ($0["mouse"] as? [String:Any])?["localSelection"] == nil } &&
                      (mode == "appkit" || clicks.last?["localSelection"] == nil))
            for (index, range) in ranges.enumerated() {
                let i = index * stride
                let selection = clicks[i]["localSelection"] as? [String: Any]
                let text = (selection?["selectedText"] as? String)
                let target = (clicks[i]["mouse"] as? [String:Any])?["target"] as? [String:Any]
                try check("\(mode) verified range \(range) remains with its pre-edit target",
                          observed[i] == ["location": range.location, "length": range.length] &&
                          text == (content && range.length > 0 ? (original as NSString).substring(with: range) : nil) &&
                          target?["role"] as? String == kAXTextAreaRole &&
                          (target?["value"] as? String) == (content ? original : nil))
            }
            if !content {
                let all = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
                try check("metadata mode records ranges without text", !all.contains("📌") && !all.contains("selectedText"))
            }
        }
    }
    // Change only the real hidden view after the selection response.
    // Return every AX slot unmodified, including the original UTF-16 units.
    try withHiddenWindow(app) { item in
        var matched = 0
        for click in [false, true] {
            for (initial, next) in [("📌abcXY", "📌abcXY"), ("📌abcXY", "📌abc12"),
                                    ("📌abc12", "📌abcXY"), ("📌abcXY", "📌abc")] {
                item.text.string = initial
                item.text.setSelectedRange(NSRange(location: 5, length: 2))
                var rewritten = false, together = false
                let events = try storedEvents { store in
                    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                    let session = CaptureSession(configuration: config, sink: store,
                                                 source: .inProcess(bundleIdentifier: bundle))
                    session.ownAXBatch = { names, fields in
                        if !rewritten, let i = names.firstIndex(of: kAXSelectedTextAttribute),
                           fields[i] as? String == String(initial.suffix(2)) {
                            rewritten = true
                            together = names.contains(kAXValueAttribute)
                            item.text.string = next
                        }
                        return fields
                    }
                    try session.start(at: epoch, pollingInterval: nil)
                    try session.captureOwnAX(window: item.window, action: click ? .click() : nil, at: epoch)
                    try session.captureOwnAX(window: item.window, action: .click(), at: epoch)
                    try session.stop(at: epoch)
                    return epoch
                }.flatMap(\.events)
                let selected = events.first { $0["kind"] as? String == (click ? "mouse.click" : "selection.changed") }
                let selection = selected?[click ? "localSelection" : "selection"] as? [String: Any]
                let target = (selected?[click ? "mouse" : "selection"] as? [String: Any])?["target"] as? [String: Any]
                let last = (events.dropLast().last?["mouse"] as? [String: Any])?["target"] as? [String: Any]
                let exact = rewritten && target?["value"] as? String == initial && last?["value"] as? String == next &&
                    selection?["selectedRange"] as? [String: Int] == ["location": 5, "length": 2] &&
                    selection?["selectedText"] as? String == String(initial.suffix(2))
                print("VERSION click=\(click) rewritten=\(rewritten) sameBatch=\(together) exact=\(exact)")
                if exact { matched += 1 }
            }
        }
        try check("selection and click preserve the observed version and a later edit independently", matched == 8)
    }
}
