import Foundation

/// One published segment, in physical row order. Only inspect structural keys
/// of the already validated JSON. Never access text, titles, targets or edits.
struct AXReplayCheck {
    private struct Scope: Hashable {
        let pid: Int64
        let window: Int64
    }

    private var seen = Set<Scope>()
    private var bases = Set<Scope>()
    private var firstNotFull = 0
    private var missingBase = 0
    private var missingScope = 0
    private var unsupportedMode = 0

    mutating func observe(_ row: JSON.Object, kind: String) {
        // A new session cannot inherit a base, even within the same segment.
        // Keep "seen" so each pair contributes at most one first-frame finding.
        if kind == "session.started" || kind == "session.ended" { bases.removeAll() }
        guard let ax = row["ax"], !(ax is NSNull) else { return }
        guard let app = row["app"] as? JSON.Object, let pid = JSON.integer(app["processIdentifier"]),
              let window = row["window"] as? JSON.Object, let id = JSON.integer(window["windowID"]) else {
            // An unscoped frame cannot be safely assigned to any chain.
            missingScope += 1
            bases.removeAll()
            return
        }
        let scope = Scope(pid: pid, window: id)
        let mode = (ax as? JSON.Object)?["mode"] as? String
        if seen.insert(scope).inserted && mode != "fullTree" { firstNotFull += 1 }
        switch mode {
        case "fullTree":
            bases.insert(scope)
        case "diffFromPrevious", "rowEdits":
            // Every diff, including no_change, needs a preceding base. An
            // orphan diff cannot bootstrap the next diff for the same pair.
            if !bases.contains(scope) { missingBase += 1 }
        default:
            unsupportedMode += 1
            bases.remove(scope)
        }
    }

    func findings(in segment: String) -> [String] {
        let counts = [("first_not_fullTree", firstNotFull), ("diff_missing_base", missingBase),
                      ("missing_scope", missingScope), ("unsupported_mode", unsupportedMode)]
        return counts.compactMap { category, count in
            count > 0 ? "\(segment): AX \(category)=\(count)" : nil
        }
    }
}
