import CryptoKit
import Foundation

/// The address of a document comes from the web area itself. A link is
/// never evidence of the current site and is never followed.
struct WebPage: Equatable {
    let title: String?
    let label: String?
    let location: URL?

    static func == (lhs: Self, rhs: Self) -> Bool {
        sameText(lhs.title, rhs.title) && sameText(lhs.label, rhs.label) &&
            sameText(lhs.location?.absoluteString, rhs.location?.absoluteString)
    }

    /// Transient only. In particular, do not compare the redacted strings
    /// or store a fingerprint of credentials anywhere in the archive.
    static func identity(_ areas: [Self], native: [URL]) -> SHA256.Digest? {
        var hash = SHA256()
        if areas.isEmpty {
            guard !native.isEmpty else { return nil }
            // AXDocument may change while AXURL remains constant. Only
            // the primary URL is displayed. Both guard a delayed read.
            for address in native {
                let bytes = address.absoluteString.utf8
                hash.update(data: Data("\(bytes.count):".utf8))
                hash.update(data: Data(bytes))
            }
            return hash.finalize()
        }
        for page in areas {
            for field in [page.location?.absoluteString, page.title, page.label] {
                let value = field.map { String($0.utf8.count) + ":" + $0 } ?? "-"
                hash.update(data: Data(value.utf8))
            }
        }
        return hash.finalize()
    }

    static func host(_ location: URL?) -> String? {
        guard let location, ["http", "https"].contains(location.scheme?.lowercased()),
              let host = location.host?.lowercased(), !host.isEmpty,
              location.user == nil, location.password == nil else { return nil }
        return host
    }

    /// The site an address of any kind names, for the rules alone. A page can
    /// be wrapped in one of a few known ways, as in blob:https://… An address
    /// anywhere else is part of the content.
    static func site(_ address: URL) -> String? {
        if let host = address.host?.lowercased(), !host.isEmpty { return host }
        var inner: String?
        switch address.scheme?.lowercased() {
        case "blob", "filesystem", "view-source", "feed":
            inner = address.absoluteString.split(separator: ":", maxSplits: 1).last.map(String.init)
        case "about" where address.absoluteString.lowercased().hasPrefix("about:reader?"):
            // The reader of Firefox.
            inner = URLComponents(string: address.absoluteString)?.queryItems?.first { $0.name == "url" }?.value
        default: break
        }
        guard let inner, let page = URL(string: inner), ["http", "https"].contains(page.scheme?.lowercased()) else { return nil }
        return page.host?.lowercased()
    }

    /// The address as it is kept, browser and extension
    /// pages included. `Redaction` masks a credential in it before the row is
    /// stored. An address with a login is left out, and so is one that holds
    /// the content itself.
    static func address(_ location: URL?) -> String? {
        guard let location, location.user == nil, location.password == nil,
              let scheme = location.scheme?.lowercased(), !["javascript", "data", "blob"].contains(scheme) else { return nil }
        if ["http", "https"].contains(scheme), host(location) == nil { return nil }
        return location.absoluteString
    }
}
