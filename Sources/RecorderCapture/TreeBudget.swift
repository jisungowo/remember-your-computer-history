import Foundation
import RecorderStore

/// Count the flat frame in the store's JSON wire format. Depth costs two
/// bytes per tab, independent of JSON object nesting. Leave space for an
/// operation per row, escaped line breaks and a removal range in a diff.
struct TreeBudget {
    static let slots = 100_000  // ax_decode.decode and parse_ranges
    private(set) var remaining = 16 * 1024 * 1024 - 64
    var fits: Bool { remaining >= 0 }

    /// Do this during the mandatory structural pass, before allocating
    /// indentation (quadratic for a chain) or requesting optional content.
    mutating func reserveRow(depth: Int) {
        if fits { remaining -= 2 * depth + 3 }
    }

    mutating func charge(_ string: String) {
        guard fits else { return }
        remaining -= Self.encodedBytes(string, upTo: remaining)
    }

    // Both the frame budget and the full/diff comparison need only know
    // when their threshold has been exceeded. Avoid scanning a huge value
    // once its unescaped length alone settles the decision.
    static func encodedBytes(_ string: String, upTo limit: Int) -> Int {
        var count = string.utf8.count
        guard count <= limit else { return count }
        // JSONSerialization uses the two-byte forms for these controls.
        // Tree prose is already literal, including embedded tabs and LF.
        for byte in string.utf8 {
            switch byte {
            case 8, 9, 10, 12, 13, 34, 92: count += 1
            case 0...31: count += 5
            default: break
            }
            if count > limit { break }
        }
        return count
    }

    mutating func chargeBytes(_ count: Int) { remaining -= count }
    mutating func reject() { remaining = -1 }
}

/// A field may literally contain ", Value: " or another separator. Keep
/// the prose searchable. Only an ambiguous row needs a field directory,
/// before the role so a title cannot supply a counterfeit directory.
/// Locations and lengths are UTF-8 bytes relative to the role.
struct TreeRow {
    private var body: String
    private let role: String
    private var fields: [(key: String, prefix: String, text: String)] = []
    private var needsDirectory = false

    init(_ role: String, budget: inout TreeBudget) {
        self.role = role
        body = role
        budget.charge(role)
    }

    mutating func append(_ key: String, _ prefix: String, _ field: String?, budget: inout TreeBudget) {
        guard budget.fits, let field, !field.isEmpty else { return }
        guard field.utf8.count <= budget.remaining else { budget.reject(); return }
        budget.charge(prefix)
        budget.charge(field)
        guard budget.fits else { return }
        let guarded = Self.protectLines(field)
        let value = guarded ?? field
        if guarded != nil || (key == "t" && fields.first?.key == "w") ||
            (key == "a" && field.hasPrefix("[fields ")) ||
            field.hasSuffix(" selected") || (field.utf8.contains(44) &&
            ["Description", "Value", "Placeholder", "Identifier", "URL", "Help"].contains(where: {
                (field as NSString).range(of: ", \($0):", options: .literal).location != NSNotFound
            })) {
            needsDirectory = true
        }
        if let guarded { budget.chargeBytes(guarded.utf8.count - field.utf8.count) }
        guard budget.fits else { return }
        body += prefix + value
        fields.append((key, prefix, field))
    }

    func finish(budget: inout TreeBudget) -> String {
        guard needsDirectory else { return body }
        // Masked before the lengths are noted, so both stay true on disk.
        var row = role, entries: [String] = []
        for (key, prefix, field) in fields {
            let clean = Redaction.clean(field), guarded = Self.protectLines(clean), value = guarded ?? clean
            row += prefix
            entries.append("\(key)\(guarded == nil ? "" : "!")\(row.utf8.count)+\(value.utf8.count)")
            row += value
        }
        budget.chargeBytes(row.utf8.count - body.utf8.count)
        let directory = "[fields " + entries.joined(separator: " ") + "] "
        budget.charge(directory)
        return directory + row
    }

    /// The pinned decoder splits on LF only. Full frames recognize
    /// tabs, a canonical 1–9 digit slot and a space. Guard those lines
    /// even when they first appear in a diff, for stable row comparison.
    private static func protectLines(_ field: String) -> String? {
        guard field.utf8.contains(10) else { return nil }
        let bytes = Array(field.utf8)
        func header(_ start: Int) -> Bool {
            var i = start
            while i < bytes.count && bytes[i] == 9 { i += 1 }
            let digits = i
            while i < bytes.count && i - digits < 9 && (48...57).contains(bytes[i]) { i += 1 }
            // A following field or selection suffix can supply the space.
            return i > digits && (i == bytes.count || bytes[i] == 32) &&
                (i == digits + 1 || bytes[digits] != 48)
        }
        guard bytes.indices.contains(where: { bytes[$0] == 10 && header($0 + 1) }) else { return nil }
        // In a guarded field, remove one space after each LF followed by
        // a space to invert this operation. A literal indented line and a
        // guarded header can therefore never collapse to the same bytes.
        var result = [UInt8]()
        result.reserveCapacity(bytes.count)
        for i in bytes.indices {
            result.append(bytes[i])
            if bytes[i] == 10, i + 1 < bytes.count, bytes[i + 1] == 32 || header(i + 1) { result.append(32) }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// Edit-shaped continuations can be carried literally by a full
    /// frame, but a diff would interpret them as extra operations.
    static func needsFullTree(_ row: String) -> Bool {
        // LF in a CRLF is not a Swift Character boundary. Match the
        // reader's code units even there, and before a combining mark.
        row.utf8.contains(10) &&
            (row as NSString).range(of: #"\n[+~]\t*(?:0|[1-9][0-9]{0,8}) "#,
                                    options: .regularExpression).location != NSNotFound
    }
}
