import AppKit
import Carbon.HIToolbox

/// Which character each layer reports for punctuation keys. Letters, digits
/// and everything typed after them are never printed.
///
///     open -n -g -W --stdout REPORT "Mac History.app" --args --check-keys BUNDLE_ID
/// Mechanism: a look at real windows, run by hand.
@MainActor
func keyCheck(_ bundle: String) {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { print("not running"); return }
    final class Lines { var all: [String] = [] }
    final class Box { let name: String; let lines: Lines; init(_ n: String, _ l: Lines) { name = n; lines = l } }
    let lines = Lines(), session = Box("session", lines), own = Box("pid", lines)
    let callback: CGEventTapCallBack = { _, type, event, info in
        guard type == .keyDown, let info else { return Unmanaged.passUnretained(event) }
        let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
        var length = 0
        var units = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &units)
        let raw = String(utf16CodeUnits: units, count: min(length, 8))
        guard !raw.isEmpty, !raw.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            return Unmanaged.passUnretained(event)
        }
        let hex = { (text: String) in text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ") }
        box.lines.all.append("\(box.name) code \(event.getIntegerValueField(.keyboardEventKeycode)) raw \(hex(raw))")
        return Unmanaged.passUnretained(event)
    }
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
    var sources: [(String, CFMachPort)] = []
    if let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                       eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(session).toOpaque()) { sources.append(("session", port)) }
    if let port = CGEvent.tapCreateForPid(pid: app.processIdentifier, place: .tailAppendEventTap, options: .listenOnly,
                                         eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(own).toOpaque()) { sources.append(("pid", port)) }
    print("taps", sources.map(\.0))
    var begun = 0
    for (_, port) in sources { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes) }
    let layout = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
    print("layout", Unmanaged<CFString>.fromOpaque(TISGetInputSourceProperty(layout, kTISPropertyInputSourceID)).takeUnretainedValue())
    let end = Date().addingTimeInterval(40)
    while Date() < end {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        for line in lines.all.dropFirst(begun) { print(line) }
        begun = lines.all.count
    }
    let after = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
    withExtendedLifetime((session, own)) {}
    print("layout", Unmanaged<CFString>.fromOpaque(TISGetInputSourceProperty(after, kTISPropertyInputSourceID)).takeUnretainedValue())
}
