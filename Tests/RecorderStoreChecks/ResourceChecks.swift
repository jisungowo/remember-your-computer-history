#if DEBUG
import Darwin
import Foundation
@testable import RecorderStore

// Each attempt has its own directory. Never actually fill the machine's disk.
/// Mechanism: the steps of publishing a file.
func resourceChecks() {
    check("16 stage creation refused before first publication leaves an empty, reopenable archive") { root in
        for code in [ENOSPC, EDQUOT, EROFS] {
            let writer = try SegmentStore(root: root)
            writer.testFailure = .createStage
            writer.testErrno = code
            let failure = try writeFailure { try writer.append(kind: "session.started", at: at(0), body: [:]) }
            guard case let .writeFailed(.notWritten, 1, .io(cause)) = failure else { throw CheckFailure(line: #line) }
            try expect(cause == code && entries(root).isEmpty)
            try clean(root)
        }
        let next = try SegmentStore(root: root)
        try expect(!next.containsEvent(id: 1))
        try expect(try next.append(kind: "session.started", at: at(1), body: [:]) == 1)
        try next.close(at: at(2))
    }

    check("16 an interrupted short write resumes at the remaining bytes exactly once") { root in
        let writer = try SegmentStore(root: root)
        writer.testFailure = .write("events.jsonl", after: 13)
        writer.testErrno = EINTR
        try writer.append(kind: "window.changed", at: at(2), body: ["text": .string(marker)])
        try writer.close(at: at(4))
        try expect(rows(root).count == 1 && rows(root)[0]["text"] as? String == marker)
        try clean(root)
    }

    for (code, label) in [(ENOSPC, "ENOSPC"), (EDQUOT, "EDQUOT"), (EROFS, "EROFS")] {
        check("16 \(label) during partial payload, metadata or observation writes preserves the published pair") { root in
            try makeDir(root)
            for name in ["events.jsonl", "metadata.json", "observed-through.json"] {
                try attempt(root.appendingPathComponent(name), code, label, .write(name, after: 7), .notWritten)
            }
        }
        check("16 \(label) at file sync before exchange never publishes the staged bytes") { root in
            try makeDir(root)
            for name in ["events.jsonl", "metadata.json", "observed-through.json"] {
                try attempt(root.appendingPathComponent(name), code, label, .fileSync(name), .notWritten)
            }
        }
        check("16 \(label) at clone or rename is not written and never falls back to unsafe publication") { root in
            try makeDir(root)
            try attempt(root.appendingPathComponent("clone"), code, label, nil, .notWritten, cloneError: code)
            try attempt(root.appendingPathComponent("rename"), code, label, .rename, .notWritten)
        }
        check("16 \(label) at directory sync is uncertain and resolved by the published ID") { root in
            try attempt(root, code, label, .rootSync, .uncertain)
        }
        check("16 \(label) during cleanup is written and recovery does not duplicate it") { root in
            try attempt(root, code, label, .cleanup, .written)
        }
    }

    check("16 quota and read-only failures on suppression and close retain the observed floor") { root in
        let active = try SegmentStore(root: root)
        try active.recordSuppressed(at: at(590))
        active.testErrno = EDQUOT
        active.testFailure = .write("metadata.json", after: 11)
        let suppressed = try writeFailure { try active.recordSuppressed(at: at(599)) }
        try expect(suppressed.writeOutcome == .notWritten && suppressed.eventID == nil)
        let next = try SegmentStore(root: root)
        next.testErrno = EROFS
        next.testFailure = .rename
        let stop = try writeFailure { try next.close(at: at(10)) }
        try expect(stop.writeOutcome == .notWritten && stop.eventID == nil && meta(root)["endedAt"] is NSNull)
        try SegmentStore(root: root).close(at: at(10))
        try expect(meta(root)["suppressedEventCount"] as? Int == 1 &&
                   meta(root)["endedAt"] as? String == "2026-01-01T00:09:50Z")
    }

    check("17 unsupported cloning streams a multi-block prefix across append, suppression and close") { root in
        let writer = try SegmentStore(root: root)
        let body: [String: JSONValue] = ["text": .string(String(repeating: "合成🧪", count: 32_768))]
        try writer.append(kind: "window.changed", at: at(1), body: body)
        let original = try bytes(url(root))
        writer.testCloneError = ENOTSUP
        try writer.append(kind: "window.changed", at: at(2), body: [:])
        let combined = try bytes(url(root))
        try expect(combined.starts(with: original) && rows(root).count == 2)
        writer.testCloneError = EXDEV
        try writer.recordSuppressed(at: at(590))
        writer.testCloneError = ENOSYS
        try writer.close(at: at(2))
        try expect(bytes(url(root)) == combined && meta(root)["suppressedEventCount"] as? Int == 1 &&
                   meta(root)["endedAt"] as? String == "2026-01-01T00:09:50Z")
        try mode(url(root), 0o600)
        try clean(root)
    }

    check("17 ENOSPC in the second copy block leaves the entire original and a private partial stage") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "window.changed", at: at(1), body: ["text": .string(String(repeating: "x", count: 200_000))])
        let original = try bytes(url(root))
        writer.testCloneError = ENOTSUP
        writer.testErrno = ENOSPC
        writer.testFailure = .write("events.jsonl", after: 65_543)
        let failure = try writeFailure { try writer.append(kind: "window.changed", at: at(2), body: [:]) }
        try expect(failure.writeOutcome == .notWritten && failure.eventID == 2)
        guard let stage = try entries(root).first(where: { $0.hasPrefix(".mac-history-update.") }) else {
            throw CheckFailure(line: #line)
        }
        try mode(url(root, stage), 0o600)
        try expect(bytes(url(root, stage)) == original.prefix(65_543) && bytes(url(root)) == original)
        let next = try SegmentStore(root: root)
        try expect(!next.containsEvent(id: 2))
        try expect(try next.append(kind: "window.changed", at: at(2), body: [:]) == 3)
        try next.close(at: at(5))
    }

    check("17 missing atomic swap support is explicitly refused after a successful fallback copy") { root in
        try attempt(root, ENOTSUP, "Atomic directory", .rename, .notWritten, cloneError: ENOTSUP)
    }
}

/// Mechanism: the steps of publishing a file.
private func attempt(_ root: URL, _ code: Int32, _ label: String, _ point: SegmentStore.TestFailure?,
                     _ outcome: StoreWriteOutcome, cloneError: Int32? = nil) throws {
    try seed(root)
    let payload = try bytes(url(root)), header = try bytes(url(root, first, "metadata.json"))
    let writer = try SegmentStore(root: root)
    writer.testFailure = point
    writer.testErrno = code
    writer.testCloneError = cloneError
    let failure = try writeFailure { try writer.append(kind: "window.changed", at: at(12), body: [:]) }
    guard case let .writeFailed(actual, id?, .io(reason)) = failure else { throw CheckFailure(line: #line) }
    try expect(actual == outcome && id == 2 && reason == code && failure.localizedDescription.contains(label))
    try rejects { try writer.recordSuppressed(at: at(20)) }
    guard let stage = try entries(root).first(where: { $0.hasPrefix(".mac-history-update.") }) else {
        throw CheckFailure(line: #line)
    }
    let published = outcome != .notWritten
    if !published {
        try expect(bytes(url(root)) == payload && bytes(url(root, first, "metadata.json")) == header)
        if case let .write(name, after) = point {
            let partial = try bytes(url(root, stage, name))
            if name == "events.jsonl" {
                // A non-cloning volume can fail while still copying the prefix.
                try expect(partial == payload.prefix(after) ||
                           (partial.starts(with: payload) && partial.count == payload.count + after))
            } else {
                try expect(partial.count == after)
            }
        }
        if case let .fileSync(name) = point {
            if name == "events.jsonl" { try expect(rows(root, stage).count == 2) }
            else { _ = try object(bytes(url(root, stage, name))) }
        }
        if point == nil { try expect(entries(root.appendingPathComponent(stage)).isEmpty) }
    }
    let reopened = try SegmentStore(root: root)
    try expect(reopened.containsEvent(id: 2) == published)
    try expect(try reopened.append(kind: "window.changed", at: at(13), body: [:]) == 3)
    try reopened.close(at: at(14))
    let ids = try rows(root).compactMap { $0["id"] as? Int }
    try expect(ids == (published ? [1, 2, 3] : [1, 3]))
    try expect(Set(meta(root).keys) == six && meta(root)["eventCount"] as? Int == ids.count)
    // The retained directory is evidence, not a published row or an extra inconsistency.
    let report = try SegmentVerifier.verify(root: root)
    try expect(report.problems == [stage + ": interrupted update"])
}
#endif
