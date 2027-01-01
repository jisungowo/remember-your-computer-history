import Foundation
import struct os.OSAllocatedUnfairLock

/// The window reads the same source as the recorder and the AI tools. Tests
/// can bind it to their private home without starting another application.
enum DesktopQuery {
    private static let binding = OSAllocatedUnfairLock<Query?>(initialState: nil)

    static func use(_ query: Query) {
        binding.withLock { $0 = query }
    }

    static func get() -> Query {
        binding.withLock { $0 } ?? .installed
    }

    static func date(_ text: String) -> Date? { Query.date(text) }
    static func stamp(_ date: Date) -> String { Limits.text(Limits.micros(date), .current) }

    enum Failure: LocalizedError {
        case invalid, error(String)
        var errorDescription: String? {
            switch self {
            case .invalid: return L("无法读取查询结果，请刷新后重试。", "Couldn’t read results. Refresh to try again.")
            case .error("reference_missing_or_changed"): return L("这条记录已更改或删除。", "This record changed or was deleted.")
            case .error("field_absent"): return L("记录里没有这一项。", "This field is unavailable.")
            case .error: return L("无法读取记录，请刷新后重试。", "Couldn’t load records. Refresh to try again.")
            }
        }
    }

    static func read<T: Sendable>(_ work: @escaping @Sendable (Query) throws -> T) async throws -> T {
        try await run { query in try work(query) }
    }

    private static func run<T: Sendable>(_ work: @escaping @Sendable (Query) async throws -> T) async throws -> T {
        // GCD file readers do not inherit Swift task cancellation.
        let stop = OSAllocatedUnfairLock(initialState: false)
        var query = get()
        query.cancelled = { stop.withLock { $0 } }
        let task = Task.detached(priority: .userInitiated) { [query] in
            try Task.checkCancellation()
            let answer = try await work(query)
            try Task.checkCancellation()
            return answer
        }
        do {
            return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: {
                stop.withLock { $0 = true }
                task.cancel()
            })
        } catch let failure as Query.Problem { throw Failure.error(failure.code) }
    }

    // A cancelled range may still be finishing a file. Queue only the
    // statistics reads here, so searches and record pages remain independent.
    private static let reports = Reports()
    static func stats(_ range: Range<Date>) async throws -> StatPeriod {
        try await run { query in try await reports.period(query, range) }
    }

    private actor Reports {
        func period(_ query: Query, _ range: Range<Date>) throws -> StatPeriod {
            try Task.checkCancellation()
            let now = query.now()
            guard let span = Statistics.whole(range.lowerBound, range.upperBound, now: now) else { throw Failure.invalid }
            let result = try Statistics.report(query.root, query.statistics, span, now: now) {
                if query.cancelled() { throw CancellationError() }
            }
            try Task.checkCancellation()
            return StatPeriod(result.figures, shown: result.shown)
        }
    }
}
