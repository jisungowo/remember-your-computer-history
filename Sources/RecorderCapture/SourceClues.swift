import ApplicationServices
import Foundation
import RecorderStore

/// What leads back to the page, file or channel a window showed, and where
/// each clue came from. A link inside a page is never one of them.
struct SourceClues: Equatable {
    static let page = "AXWebArea.AXURL", window = "AXWindow.AXURL", file = "AXWindow.AXDocument"
    var url: String?
    /// How the address was obtained.
    var from: String?
    /// The document of the window, where it is not the address itself.
    var document: String?
    /// The application's own identifier of the window, such as a channel ID.
    var identifier: String?

    init(page: URL?) {
        url = WebPage.address(page)
        from = url == nil ? nil : Self.page
    }

    /// The two addresses a native window can report, in their order. The
    /// second never takes the place of a first that could not be read.
    init(addresses: [(name: String, url: URL?)], identifier: String?) {
        let first = addresses.first
        url = WebPage.address(first?.url)
        from = url == nil ? nil : first?.name == kAXDocumentAttribute ? Self.file : Self.window
        let path = WebPage.address(addresses.first { $0.name == kAXDocumentAttribute }.flatMap(\.url))
        document = path == url ? nil : path
        self.identifier = nonemptyTitle(identifier)
    }

    var json: JSONValue {
        var fields: [String: JSONValue] = [:]
        fields["urlFrom"] = from.map(JSONValue.string)
        fields["document"] = document.map(JSONValue.string)
        fields["windowIdentifier"] = identifier.map(JSONValue.string)
        // With neither of the first two, a search has the application, the
        // title and the time to go by.
        if url == nil, document == nil {
            fields["unknown"] = .array((["url", "document"] + (identifier == nil ? ["windowIdentifier"] : [])).map(JSONValue.string))
        }
        return .object(fields)
    }

    /// Some applications report a bare path.
    static func address(_ value: AnyObject?) -> URL? {
        if let url = value as? URL { return url }
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text.hasPrefix("/") ? URL(fileURLWithPath: text) : URL(string: text)
    }
}
