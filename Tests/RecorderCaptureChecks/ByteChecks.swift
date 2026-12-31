import AppKit
import RecorderCapture
import RecorderStore

/// Helper
private func bytesEqual(_ actual: Any?, _ expected: String) -> Bool {
    (actual as? String)?.utf8.elementsEqual(expected.utf8) == true
}

private final class LabelledEditor: NSTextView {
    var label = ""
    override func accessibilityTitle() -> String? { label }
}

/// Spec: architecture.md 承诺
/// Spec: capture.md 记录项
@MainActor
func byteChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let field = LabelledEditor(frame: NSRect(x: 0, y: 140, width: 320, height: 50))
        item.window.contentView?.addSubview(field)
        for (label, a, b) in [("Latin", "\u{E9}", "e\u{301}"), ("Hangul", "한", "\u{1112}\u{1161}\u{11AB}")] {
            field.label = a
            field.string = a
            let records = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                try session.start(at: epoch, pollingInterval: nil)
                try session.capture(window: item.window, target: field, at: epoch)
                field.string = b
                try session.capture(window: item.window, target: field, action: .click(), at: epoch)
                try session.capture(window: item.window, target: field, action: .click(), at: epoch)
                try session.stop(at: epoch)
                return epoch
            }.flatMap(\.events)
            let frames = records.compactMap { $0["ax"] as? [String: String] }
            let mouse = records.first { $0["kind"] as? String == "mouse.click" }?["mouse"] as? [String: Any]
            let target = mouse?["target"] as? [String: String]
            try check("\(label) stored action retains the original title and byte-distinct value",
                      a == b && !a.utf8.elementsEqual(b.utf8) && bytesEqual(target?["title"], a) &&
                      bytesEqual(target?["value"], b))
            let pattern = Data((" " + a + ", Value: " + b).utf8)
            try check("\(label) first action preserves both encodings, byte-identical repeat is no_change",
                      frames.count == 3 && frames[1]["mode"] == "fullTree" &&
                      frames[1]["text"].map { Data($0.utf8).range(of: pattern) != nil } == true &&
                      frames[2]["text"] == "no_change")
        }
        field.removeFromSuperview()
        for (label, a, b) in [("Angstrom", "\u{00C5}", "\u{212B}"),
                              ("marks", "x\u{301}\u{323}", "x\u{323}\u{301}")] {
            let view = item.text
            view.string = a
            view.setSelectedRange(NSRange(location: 0, length: 0))
            var samples = 0
            let records = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                try session.start(pollingInterval: nil)
                try session.captureOwnAX(window: item.window)
                try session.watchOwnAXChanges(window: item.window, sampled: { _ in samples += 1 })
                for value in [a, b, b] {
                    view.setSelectedRange(NSRange(location: 0, length: 0))
                    view.string = value
                    view.setSelectedRange(NSRange(location: 0, length: value.utf16.count))
                    RunLoop.main.run(until: Date().addingTimeInterval(0.45))
                }
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let payloads = records.compactMap { $0["selection"] as? [String: Any] }
            try check("\(label) real AX notices for equal ranges retain two raw selections and omit the repeat",
                      a == b && !a.utf8.elementsEqual(b.utf8) && a.utf16.count == b.utf16.count &&
                      samples >= 3 && payloads.count == 2 && zip(payloads, [a, b]).allSatisfy { payload, expected in
                          bytesEqual(payload["selectedText"], expected) &&
                              bytesEqual((payload["target"] as? [String: String])?["value"], expected)
                      })
        }
        try editorByteChecks(item)
    }
}

/// Spec: architecture.md 承诺
/// Mechanism: evidence that a later value replaces before the burst settles.
@MainActor
private func editorByteChecks(_ item: Fixture) throws {
    let view = item.text, first = "\u{00C5}", second = "\u{212B}"
    view.string = "initial"
    view.setSelectedRange(NSRange(location: 0, length: 0))
    let sink = Sink(), session = local(sink, actions: false)
    var mismatch = false, prepared = 0, injected = 0
    session.ownAXBatch = { names, values in
        guard mismatch, let slot = names.firstIndex(of: kAXValueAttribute),
              bytesEqual(values[slot], first) else { return values }
        var result = values
        result[slot] = second as NSString
        injected += 1
        return result
    }
    try session.start(pollingInterval: nil)
    try session.captureOwnAX(window: item.window)
    try session.watchOwnAXChanges(window: item.window, evidenceSampled: { _ in
        prepared += 1
        mismatch = prepared == 1
    })
    for value in [first, first, second] {
        view.insertText(value, replacementRange: NSRange(location: 0, length: view.string.utf16.count))
        RunLoop.main.run(until: Date().addingTimeInterval(1.25))
        if prepared == 1 {
            try check("byte-distinct replacement between evidence and settlement invalidates the edit",
                      injected == 1 && sink.events.count == 2)
            mismatch = false
        }
    }
    let values = sink.events.compactMap { $0.body["editor"]?["value"]?.text }
    try check("stable canonical equivalents are separate confirmed editor versions",
              prepared == 3 && values.count == 2 && bytesEqual(values[0], first) && bytesEqual(values[1], second))
    try session.stop()
}
