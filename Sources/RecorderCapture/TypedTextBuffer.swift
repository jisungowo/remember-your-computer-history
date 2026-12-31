import Foundation

/// Accumulates characters typed into a scoped foreground control and returns
/// one confirmed fragment at a boundary. Pure value logic with no event or AX
/// dependency, so coalescing and the size cap can be checked without a live
/// tap. It retains no key code, layout or timing, only inserted characters.
package struct TypedTextBuffer {
    /// Flush once a run reaches this many UTF-8 bytes so a single event stays
    /// bounded; a longer burst becomes several fragments.
    package static let byteLimit = 4096

    package private(set) var text = ""
    package init() {}
    package var isEmpty: Bool { text.isEmpty }

    /// Append visible typed text. Returns true when the run has reached the
    /// byte limit and should be flushed now.
    package mutating func append(_ fragment: String) -> Bool {
        text += fragment
        return text.utf8.count >= Self.byteLimit
    }

    /// Remove and return the pending fragment, or nil when empty.
    package mutating func take() -> String? {
        guard !text.isEmpty else { return nil }
        defer { text = "" }
        return text
    }
}

/// Printable-text decision for a key-down event, kept apart from AppKit so the
/// control-character filter is independently testable.
package enum TypedText {
    /// Keep only genuinely inserted text: reject empty input and any string
    /// holding a control, delete or non-printable scalar, including the
    /// private-use codes AppKit reports for arrows and the function keys.
    package static func visible(_ characters: String?) -> String? {
        guard let characters, !characters.isEmpty else { return nil }
        for scalar in characters.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return nil }
            if (0xF700...0xF8FF).contains(scalar.value) { return nil }
        }
        return characters
    }
}
