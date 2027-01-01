import Foundation

/// NSCache supports concurrent lookups, inserts and eviction. Configure it
/// once, keep the cache private and exchange only Sendable snapshots. Losing
/// an entry must always be equivalent to a cold read from disk.
final class SnapshotCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private final class Entry {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private let cache = NSCache<AnyObject, Entry>()

    init(count: Int, cost: Int = 0) {
        cache.countLimit = count
        cache.totalCostLimit = cost
    }

    func value(for key: Key) -> Value? { cache.object(forKey: key as AnyObject)?.value }
    func store(_ value: Value, for key: Key, cost: Int = 0) {
        cache.setObject(Entry(value), forKey: key as AnyObject, cost: cost)
    }
    func clear() { cache.removeAllObjects() }
}
