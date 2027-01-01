import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Identity of a single verified foreground focus. Replacing this object
/// invalidates queued commands, including a quick pause and resume.
@MainActor
final class KeyboardScope {
    let app: AppInfo
    let focus: AXUIElement
    let revision: UInt
    let ownWindow: NSWindow?
    var remove: (@Sendable () -> Void)?
    var popup = Set<AnyHashable>()
    var dismissing: KeyboardCommand?
    // Only this scope retains an early frame while focus notifications
    // catch up. Retiring the scope also discards any pending frames.
    var pending = [ObjectIdentifier: (frame: Snapshot, action: Activity)]()
    // No count, key, layout or text for ordinary activity. An overlap can
    // qualify an AX observation, never attest what caused it.
    private var activityUntil: ContinuousClock.Instant?

    func noteActivity() { activityUntil = .now + .milliseconds(250) }
    // A rapid mark and commit can deliver two value notices on the same
    // turn. Both belong to the same coalescing window, without a key count.
    var recentActivity: Bool { activityUntil.map { .now <= $0 } ?? false }

    init(_ app: AppInfo, focus: AXUIElement, revision: UInt, ownWindow: NSWindow?) {
        self.app = app
        self.focus = focus
        self.revision = revision
        self.ownWindow = ownWindow
    }

    deinit { remove?() }
}

/// A command has no printable-input case. Neither the event nor a key code
/// is retained. Visible edits come from the approved AX editor.
final class KeyboardCommand {
    let name: String
    let modifiers: [CaptureAction.Modifier]
    var popupRetries = 0
    let facts: EventFacts
    var stamp: UInt64 { facts.stamp }

    init?(_ event: CGEvent, allowCharacterEquivalent: Bool = true) {
        let flags = event.flags
        facts = EventFacts(event)
        switch Int(event.getIntegerValueField(.keyboardEventKeycode)) {
        case kVK_Return: name = "return"
        case kVK_Escape: name = "escape"
        case kVK_Tab: name = "tab"
        case kVK_LeftArrow: name = "left_arrow"
        case kVK_RightArrow: name = "right_arrow"
        case kVK_DownArrow: name = "down_arrow"
        case kVK_UpArrow: name = "up_arrow"
        default:
            // Command-letter equivalents use the active layout. Never ask
            // for the text of an ordinary typing or composition event.
            guard allowCharacterEquivalent, flags.contains(.maskCommand),
                  let chord = NSEvent(cgEvent: event)?.charactersIgnoringModifiers,
                  chord.utf8.count == 1, let byte = chord.utf8.first,
                  (65...90).contains(byte) || (97...122).contains(byte) else { return nil }
            name = flags.contains(.maskShift) ? chord.uppercased() : chord.lowercased()
        }
        modifiers = CaptureAction.modifiers(flags) +
            (name.hasSuffix("_arrow") && flags.contains(.maskSecondaryFn) ? [.function] : [])
    }

    @MainActor
    func action(focus: SystemNode, wasNonempty: Bool, hasEditorContext: Bool) throws -> Activity {
        // Receiver accepted and rejected the same Return. The label follows
        // the focused control, with no inference about application delivery.
        if name == "return", modifiers.isEmpty {
            switch try focus.editableTextRole() {
            case kAXTextFieldRole where try focus.markedRange() == nil: return .submit(wasNonempty: wasNonempty)
            case kAXTextAreaRole: return .shortcut(name, modifiers, includeAX: false)
            default: if try focus.submitsOnReturn() { return .submit(wasNonempty: false) }
            }
        }
        // Keep tree-free navigation for an observed editor with an
        // interaction base. Activation alone says nothing about the page
        // at the first Tab, or the controls around a non-editor target.
        let navigation = name.hasSuffix("_arrow") || (name == "tab" && modifiers.isEmpty && hasEditorContext)
        return .shortcut(name, modifiers, includeAX: !navigation)
    }
}

extension CaptureAction {
    static func modifiers(_ flags: CGEventFlags) -> [Modifier] {
        var result: [Modifier] = []
        if flags.contains(.maskCommand) { result.append(.command) }
        if flags.contains(.maskControl) { result.append(.control) }
        if flags.contains(.maskAlternate) { result.append(.option) }
        if flags.contains(.maskShift) { result.append(.shift) }
        return result
    }
}
