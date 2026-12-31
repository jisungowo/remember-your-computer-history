import Foundation

/// What was told and can still be agreed to. Each time has a name of its own,
/// so that a word about one is never taken for another, also where two ask
/// for the very same. Gone with the app, and after one use.
final class Previews: @unchecked Sendable {
    /// Which request it is, and the state it was about. Whether the user was
    /// asked only the Agent knows. That it was told what to ask, and that
    /// nothing is different now, is known here.
    struct Notice: Hashable, Sendable { let method: String, about: [String] }
    private struct Preview {
        let id: String, notice: Notice
        /// The same for two that told the same.
        let told: String
        let extent: Erase.Extent
        /// Came instead of an answer that was refused. Nobody has seen it who does not name it.
        let named: Bool
    }
    enum Found {
        case one(Erase.Extent), none
        /// Told of differently, and not said which is meant.
        case several
    }

    private let lock = NSLock()
    private var open = [Preview](), turns = [String: Int]()
    private static let most = 20

    /// Goes up whenever something changes that such a request is about.
    func turn(_ method: String) -> Int { lock.withLock { turns[method, default: 0] } }

    /// Whatever it is about changed. What was told is about the state before.
    func drop(_ methods: Set<String>) {
        lock.withLock {
            for method in methods { turns[method, default: 0] += 1 }
            open.removeAll { methods.contains($0.notice.method) }
        }
    }

    /// Nil where that happened since `turn`, while it was still being worked out.
    func issue(_ notice: Notice, _ told: String, _ extent: Erase.Extent = .init(), since turn: Int? = nil, named: Bool = false) -> String? {
        lock.withLock {
            guard turn.map({ $0 == turns[notice.method, default: 0] }) != false else { return nil }
            if open.count >= Self.most { open.removeFirst() }
            let id = String(UUID().uuidString.prefix(13))
            open.append(Preview(id: id, notice: notice, told: told, extent: extent, named: named))
            return id
        }
    }

    /// Good for one confirmation. Without a name only where one can be meant.
    func take(_ notice: Notice, _ id: String?) -> Found {
        lock.withLock {
            let fit = open.indices.filter { index in open[index].notice == notice && (id.map { $0 == open[index].id } ?? !open[index].named) }
            guard let first = fit.first else { return .none }
            guard Set(fit.map { open[$0].told }).count == 1 else { return .several }
            return .one(open.remove(at: first).extent)
        }
    }
}
