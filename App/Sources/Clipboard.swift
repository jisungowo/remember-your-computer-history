import AppKit
import CryptoKit
import Foundation
import RecorderCapture
import RecorderStore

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

    /// An emptied clipboard is a change too. A secret is masked as a whole,
    /// whatever it looks like, and its files are only counted.
    static func row(_ board: NSPasteboard) -> (body: [String: Any], missing: [MissingPart]) {
        let types = (board.types ?? []).map(\.rawValue)
        guard !types.isEmpty else { return (["kind": "clipboard.empty"], []) }
        let hidden = isHidden(types), holdsFiles = types.contains(NSPasteboard.PasteboardType.fileURL.rawValue)
        // The option does not keep everything else out.
        let listed = (board.pasteboardItems ?? []).filter { $0.types.contains(.fileURL) }.count
        let files = holdsFiles ? (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).filter(\.isFileURL) : []
        let whole = files.isEmpty ? board.string(forType: .string) : nil
        let text = whole.map { hidden && !$0.isEmpty ? Redaction.secret : $0 }
        // The same secret must not come in under another name.
        let secret = hidden ? (whole ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        // Whoever writes can claim both of these.
        let name = board.string(forType: .init(writer)) ?? "", address = board.string(forType: .init(page)) ?? ""
        var body: [String: Any], missing: [MissingPart] = []
        /// Masks, keeps what fits, and says how long it was.
        func cut(_ text: String, _ limit: Int, _ part: String) -> String {
            let clean = secret.isEmpty || !text.contains(secret) ? Redaction.clean(text) : Redaction.secret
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
