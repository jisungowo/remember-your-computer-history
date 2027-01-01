import Foundation
import RecorderStore

// Common fixtures also used by the installation checks.
/// Helper
func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: "2026-01-01T\(text)Z")! }
private let click = #"{"id":1,"kind":"mouse.click","timestamp":"2026-01-01T00:00:01Z","app":{"bundleIdentifier":"com.example.A"}}"#
let note = """
    ---
    title: Sample
    description: Sample.
    applications: [com.example.A]
    ---
    ## Memory summary
    The user did it.
    ## Recording summary
    It was done.
    ## Citations
    """

final class Script: @unchecked Sendable {
    var inputs = [String]()
    var during: (@MainActor () -> Void)?
    var failure: Error?
    /// It fails only where the request has this in it.
    var only: String?
    /// How it fails otherwise.
    var other: Error?
}

/// Helper
@discardableResult
func segment(_ run: URL, _ name: String, _ text: String? = nil) throws -> URL {
    let folder = run.appendingPathComponent("segments/" + name)
    try Live.Run.made(in: run)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // In the first minute of its window.
    let row = click.replacingOccurrences(of: "2026-01-01T00:00", with: name.prefix(13) + ":" + name.dropFirst(14).prefix(2))
    try PrivateFile.create(Data(((text ?? row) + "\n").utf8), at: folder.appendingPathComponent("events.jsonl"))
    return folder
}

/// Helper
@MainActor
func pipeline(_ root: URL, _ script: Script) -> Summaries {
    Summaries(live: root.appendingPathComponent("Live"), memory: root.appendingPathComponent("Memory"),
              instructions: { ("Write.", "test") },
              choice: (saved: { true }, save: { _ in })) { _, input in
        script.inputs.append(input)
        await script.during?()
        if let failure = script.failure { throw failure }
        return Writing.Answer(text: note, model: "test")
    }
}
