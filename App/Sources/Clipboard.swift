import AppKit
import CryptoKit
import Foundation
import RecorderCapture
import RecorderStore
import struct os.OSAllocatedUnfairLock

/// One row per observed clipboard change, whatever wrote it. Rows are never
/// merged here. Formats and marks are kept as the writer gave them. What a
/// change was, such as a copy or a tool putting old content back, is for a
/// reader to work out from `marks`, `digest`, `change` and the time.
enum Clipboard {
    static let limit = 16384
    private static let typeLimit = 24, pathLimit = 20
    /// How password managers mark what is a secret as a whole.
    private static let hidden = ["concealed", "1password", "keepass", "password", "bitwarden", "keychain", "confidential"]
    /// Formats that say something about the change instead of holding it.
    private static let notes = ["org.nspasteboard.", "com.apple.is-remote-clipboard"]
    static let writer = "org.nspasteboard.source", page = "org.chromium.source-url"

    private static func isHidden(_ types: [String]) -> Bool {
        types.contains { type in hidden.contains(where: type.lowercased().contains) }
    }

    /// Copy the formats and their values together. Parsing and masking
    /// this value never consults a pasteboard or the current application.
    struct Contents: Sendable {
        let types: [String]
        let listed: Int
        let files: [URL]
        let text: String?
        let name, address: String
        // nil means a marked representation could not be checked.
        let concealed: [String]?
    }

    /// A writer can repeat a protected value in a format name or source.
    /// Check each text representation even when the file list takes precedence.
    private static func protectedValues(_ items: [NSPasteboardItem], types: [String], files: [URL], text: String?) -> [String]? {
        guard isHidden(types) else { return [] }
        var values = Set<String>()
        func add(_ raw: String) {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { values.insert(value) }
        }
        if let text { add(text) }
        // Check the raw file representation too. A malformed value may
        // be absent from the parsed URLs but echoed by the writer.
        for type in [NSPasteboard.PasteboardType.string, .fileURL] {
            let offering = items.filter { $0.types.contains(type) }
            if offering.isEmpty && types.contains(type.rawValue) { return nil }
            for item in offering {
                guard let value = item.string(forType: type) else { return nil }
                add(value)
            }
        }
        for file in files {
            add(file.path)
            add(file.absoluteString)
        }
        return Array(values)
    }

    static func read(_ board: NSPasteboard) -> Contents? {
        let types = (board.types ?? []).map(\.rawValue)
        guard !types.isEmpty else { return nil }
        let holdsFiles = types.contains(NSPasteboard.PasteboardType.fileURL.rawValue)
        // The option does not keep everything else out.
        let items = board.pasteboardItems ?? []
        let listed = items.filter { $0.types.contains(.fileURL) }.count
        let files = holdsFiles ? (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).filter(\.isFileURL) : []
        let text = files.isEmpty ? board.string(forType: .string) : nil
        // Whoever writes can claim both of these.
        let name = board.string(forType: .init(writer)) ?? "", address = board.string(forType: .init(page)) ?? ""
        let concealed = protectedValues(items, types: types, files: files, text: text)
        return Contents(types: types, listed: listed, files: files, text: text, name: name, address: address,
                        concealed: concealed)
    }

    static func row(_ board: NSPasteboard) -> (body: [String: Any], missing: [MissingPart]) {
        row(read(board))
    }

    /// An emptied clipboard is a change too. A secret is masked as a whole,
    /// whatever it looks like, and its files are only counted.
    static func row(_ contents: Contents?) -> (body: [String: Any], missing: [MissingPart]) {
        guard let contents else { return (["kind": "clipboard.empty"], []) }
        let (types, listed, files) = (contents.types, contents.listed, contents.files)
        let hidden = isHidden(types), holdsFiles = types.contains(NSPasteboard.PasteboardType.fileURL.rawValue)
        let text = contents.text.map { hidden && !$0.isEmpty ? Redaction.secret : $0 }
        let (name, address) = (contents.name, contents.address)
        var body: [String: Any], missing: [MissingPart] = []
        /// Masks, keeps what fits, and says how long it was.
        func cut(_ text: String, _ limit: Int, _ part: String) -> String {
            let protected = contents.concealed?.contains { text.contains($0) } ?? true
            let clean = protected ? Redaction.secret : Redaction.clean(text)
            guard clean.utf8.count > limit else { return clean }
            missing.append(MissingPart(part, .overLimit, length: text.count))
            return shortened(clean, limit)
        }
        if hidden, !files.isEmpty {
            body = ["kind": "clipboard.files", "count": max(files.count, listed)]
            missing.append(MissingPart("paths", .excluded, count: files.count))
        } else if !files.isEmpty {
            // Of what is kept, so that it says nothing about what is not.
            body = ["kind": "clipboard.files", "count": max(files.count, listed), "digest": fingerprint(files.map { Redaction.clean($0.path) }.joined(separator: "\n")),
                    "paths": files.prefix(pathLimit).map { cut($0.path, 1024, "paths") }]
            if files.count > pathLimit { missing.append(MissingPart("paths", .overLimit, count: files.count - pathLimit)) }
        } else if let text, !text.isEmpty {
            let clean = Redaction.clean(text)
            body = ["kind": "clipboard.text", "text": shortened(clean, limit), "digest": fingerprint(clean)]
            if clean.utf8.count > limit {
                body["truncated"] = true
                body["bytes"] = text.utf8.count
                missing.append(MissingPart("text", .overLimit, length: text.count))
            }
        } else {
            body = ["kind": "clipboard.other"]
            // Nothing but the formats of these is ever read.
            if text == nil, types.contains(NSPasteboard.PasteboardType.string.rawValue) { missing.append(MissingPart("text", .readFailed)) }
        }
        if holdsFiles, files.isEmpty || files.count < listed {
            missing.append(MissingPart("paths", .readFailed, count: max(listed, files.count + 1) - files.count))
        }
        // The name of a format can be any text at all.
        func list(_ names: [String], _ part: String) -> [String] {
            if names.count > typeLimit { missing.append(MissingPart(part, .overLimit, count: names.count - typeLimit)) }
            return names.prefix(typeLimit).map { cut($0, 120, part) }
        }
        body["types"] = list(types, "types")
        let marks = types.filter { type in notes.contains(where: type.hasPrefix) }
        if !marks.isEmpty { body["marks"] = list(marks, "marks") }
        if !name.isEmpty { body["writer"] = cut(name, 255, "writer") }
        // An address can hold the secret in any spelling.
        if hidden, !address.isEmpty { missing.append(MissingPart("url", .excluded)) }
        else if !address.isEmpty { body["url"] = cut(address, 2048, "url") }
        return (body, missing)
    }

    struct Change: Sendable {
        let contents: Contents?
        let foreground: String?
        let seen: Moment
        let count, done: Int

        // Count and mask the *whole* text, even when only its prefix is
        // saved. Small copies and concealed values stay on the direct path.
        var largeText: Bool {
            guard let contents, let text = contents.text else { return false }
            return text.utf16.count > Clipboard.limit && !isHidden(contents.types)
        }

        func encoded() -> Data? {
            let (body, missing) = Clipboard.row(contents)
            var row = body, facts = RecordFacts(.clipboard, seen)
            facts.missing = missing
            if let foreground { row["foreground"] = foreground } else { facts.missing.append(MissingPart("foreground", .unknown)) }
            row.merge(facts.fields.mapValues(\.plain)) { own, _ in own }
            row["timestamp"] = ISO8601DateFormatter().string(from: seen.date)
            row["change"] = count
            if count - done > 1 { row["missed"] = count - done - 1 }
            return try? JSONSerialization.data(withJSONObject: row)
        }
    }

    /// One immutable input. A caller can collect it synchronously at a
    /// session boundary. The worker never calls the main thread or writes.
    @MainActor final class Preparation {
        let date: Date
        let count: Int
        private let result = OSAllocatedUnfairLock<Data?>(initialState: nil)
        private let work: DispatchWorkItem

        init(_ change: Change) {
            date = change.seen.date
            count = change.count
            work = DispatchWorkItem(qos: .userInitiated) { [result] in
                let data = change.encoded()
                result.withLock { $0 = data }
            }
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        }

        func whenReady(_ collect: @escaping @MainActor @Sendable () -> Void) {
            work.notify(queue: .main) { collect() }
        }

        func collect() -> Data? {
            work.wait()
            return result.withLock { $0 }
        }
    }

    private static func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func shortened(_ text: String, _ limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var end = text.utf8.index(text.startIndex, offsetBy: limit)
        while end.samePosition(in: text) == nil { end = text.utf8.index(before: end) }
        return String(text[..<end])
    }
}
