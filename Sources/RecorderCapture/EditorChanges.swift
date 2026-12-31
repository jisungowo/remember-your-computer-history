import ApplicationServices
import AppKit
import CryptoKit
import Foundation
import RecorderStore

/// A replacement confined to an observed range cannot change the bytes
/// on either side. Do not infer an actor or recover any missing text.
func preservesSurroundings(_ old: String, _ range: NSRange, _ new: String) -> Bool {
    guard let indices = Range(range, in: old) else { return false }
    let prefix = old[..<indices.lowerBound].utf8, suffix = old[indices.upperBound...].utf8
    return new.utf8.count >= prefix.count + suffix.count &&
        new.utf8.starts(with: prefix) && new.utf8.suffix(suffix.count).elementsEqual(suffix)
}

/// Evidence about a visible editor, never a claim about raw input, the
/// actor, or application acceptance. Ranges use the NEW value's UTF-16.
struct VisibleEdit {
    enum Source: String { case axMarkedText, axValueDelta }
    let source: Source
    let range: NSRange
    let text: String
    let keyActivity: Bool
    /// The same change in the text as it is stored.
    let stored: EditorDelta

    init?(before: String?, selection: NSRange?, after: String, marked: NSRange?, keyActivity: Bool) {
        self.keyActivity = keyActivity
        if let marked, marked.length > 0, marked.location >= 0,
           marked.location <= after.utf16.count, marked.length <= after.utf16.count - marked.location,
           let indices = Range(marked, in: after) {
            source = .axMarkedText
            range = marked
            text = String(after[indices])
            // The whole mark, not what it adds, at its place in the stored text.
            let kept = Redaction.clean(after, range: marked)
            stored = EditorDelta(oldRange: NSRange(location: kept?.location ?? marked.location, length: marked.length),
                                 insertedText: kept?.text ?? Redaction.secret)
        } else if keyActivity, let before, !sameText(before, after) {
            if let selection, !preservesSurroundings(before, selection, after) { return nil }
            let delta = editorDelta(from: before, to: after)
            source = .axValueDelta
            range = NSRange(location: delta.oldRange.location, length: delta.insertedUTF16Length)
            text = delta.insertedText
            stored = storedDelta(from: before, to: after)
        } else { return nil }
    }
}

/// Main-loop state for one continuously focused AX editor. A pending burst
/// may hold the last verified marked state and a terminal observation.
@MainActor
final class EditorChanges {
    enum Phase { case evidence, settled }

    private var editable = false
    private var previous: SHA256.Digest?
    // Only with both opt-ins. Retain at most the current comparison and
    // the one it displaced until the value is reviewed or focus ends.
    private(set) var previousValue: String?
    private var previousSelection: NSRange?
    private var beforeSelection: (String, NSRange?)?
    private var interrupted = false
    private var advanced = false
    private var preparation: Timer?
    private(set) var pending: Timer?
    private(set) var ownWindow: NSWindow?
    private(set) var focus: AXUIElement?
    private(set) var evidence: Snapshot?
    private(set) var preedit: (frame: Snapshot, at: Moment, refreshed: Bool)?

    var hasBaseline: Bool { previous != nil }

    func tracks(_ element: AXUIElement) -> Bool { element == focus && editable }

    /// Only a verified focus/window/foreground edge may finish a pending
    /// burst before reset. Pause, stop and permission loss always discard it.
    func reset(interrupted: Bool = false) {
        self.interrupted = interrupted
        cancelPending()
        focus = nil
        editable = false
        previous = nil
        forgetInput()
    }

    func forgetInput() {
        previousValue = nil
        previousSelection = nil
        beforeSelection = nil
        preedit = nil
        advanced = false
        evidence?.edit = nil
    }

    private func cancelPending(continuing: Bool = false) {
        if !continuing {
            preedit = nil
            advanced = false
        }
        preparation?.invalidate()
        preparation = nil
        pending?.invalidate()
        pending = nil
        evidence = nil
        ownWindow = nil
    }

    /// Only re-prime silently after an interruption. A routine focus poll
    /// can see edited text before the corresponding notice is dispatched.
    func track(_ node: SystemNode?) throws -> Bool {
        guard focus != node?.key else { return false }
        let recovering = interrupted
        reset()
        guard let node else { return false }
        editable = try node.isEditableText()
        focus = node.key
        return editable && recovering
    }

    func remember(_ value: String?, keepValue: Bool) {
        guard editable, let value else { return }
        previous = SHA256.hash(data: Data(value.utf8))
        beforeSelection = nil
        if !keepValue || !sameText(value, previousValue) { previousSelection = nil }
        previousValue = keepValue ? value : nil
    }

    /// A verified, nonempty selection can be newer than the last settled
    /// editor. Use it for the next comparison only. The digest still tracks
    /// the independent value stream, including a pending programmatic edit.
    func observeSelection(_ frame: Snapshot) {
        guard editable, let focus, frame.selectedState?.target == AnyHashable(focus),
              let range = frame.selection?.range, let value = frame.focusedValue else { return }
        // Moving the caret in unchanged text ends the constraint. The
        // collapse that accompanies a replacement is already its result.
        if sameText(previousValue, value) { previousSelection = nil }
        guard range.length > 0, let indices = Range(range, in: value),
              let selected = frame.selection?.text, value[indices].utf8.elementsEqual(selected.utf8)
        else { return }
        if let previousValue, !sameText(previousValue, value) {
            beforeSelection = (previousValue, previousSelection)
        }
        previousValue = value
        previousSelection = range
    }

    func visibleEdit(after value: String, marked: NSRange?, keyActivity: Bool) -> VisibleEdit? {
        // The host may select the result before its value notice is read.
        // Compare against the displaced version in that case. Otherwise
        // a real preselection (such as the next form's default) wins.
        let base = sameText(previousValue, value) ? beforeSelection : previousValue.map { ($0, previousSelection) }
        return VisibleEdit(before: base?.0, selection: base?.1, after: value,
                           marked: marked, keyActivity: keyActivity)
    }

    func retain(_ frame: Snapshot, at time: Moment, for notice: Timer) {
        guard pending === notice else { return }
        evidence = frame
        if frame.edit?.source == .axMarkedText {
            preedit = (frame, time, preedit != nil)
        } else if let prior = preedit {
            // A rewrite outside the marked range does not explain the
            // final value. The earlier mark is still a separate observation
            // of this editor, subject to the same final scope review.
            let preserved = frame.preservesMarkedContext(of: prior.frame)
            if preserved != true { evidence?.edit = nil }
            if preserved == nil { preedit = nil }
            else { preedit?.refreshed = true }
        }
    }

    /// A marking session can be shorter than the usual coalescing interval.
    /// Advance an already scheduled evidence read. Never create an edit,
    /// shorten the settlement interval, or read an inactive editor.
    func markingBegan(_ element: AXUIElement) {
        if tracks(element) { preparation?.fire() }
    }

    func differs(_ value: String?) -> Bool {
        guard let value else { return false }
        // A genuine AXValueChanged may precede the first focus snapshot.
        // In that case this value is evidence, not a silent initial sample.
        guard let previous else { return pending != nil }
        return previous != SHA256.hash(data: Data(value.utf8))
    }

    /// Measure quiet time from the last matching notification. A new
    /// notification during an AX read also invalidates the in-flight sample.
    func notice(_ element: AXUIElement, ownWindow: NSWindow?, active: Bool,
                sample: @escaping (Timer, Phase) -> Void) {
        guard tracks(element) else { return }
        // A notice can repeat the same terminal value. Only an actual
        // observation can invalidate the prior mark in this burst.
        cancelPending(continuing: true)
        self.ownWindow = ownWindow
        let now = Date()
        let timer = Timer(fire: now.addingTimeInterval(1), interval: 0, repeats: false) { [weak self] fired in
            MainActor.assumeIsolated {
                guard let self, self.pending === fired else { return }
                sample(fired, .settled)
                if self.pending === fired { self.cancelPending() }
            }
        }
        // The marking notification is optional. Advance the first overlapping
        // AX change and one refresh of an actual mark, never every update.
        // This changes only the evidence read, not the settlement deadline.
        let early = (active && !advanced) || preedit?.refreshed == false
        let when = early ? now : now.addingTimeInterval(0.07)
        let prepare = Timer(fire: when, interval: 0, repeats: false) { [weak self] fired in
            MainActor.assumeIsolated {
                guard let self, self.preparation === fired, let timer = self.pending else { return }
                self.preparation = nil
                if active { self.advanced = true }
                sample(timer, .evidence)
            }
        }
        pending = timer
        preparation = prepare
        RunLoop.main.add(prepare, forMode: .common)
        RunLoop.main.add(timer, forMode: .common)
    }

    deinit {
        preparation?.invalidate()
        pending?.invalidate()
    }
}
