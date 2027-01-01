import Foundation

/// Each delayed observation belongs to one owner on the main run loop.
/// The run loop retains only a weak callback. Releasing the last owner
/// retires repeating timers even if the session leaves without a stop.
@MainActor
final class CaptureTimer {
    @MainActor
    private final class Source {
        var timer: Timer?
        func invalidate() {
            timer?.invalidate()
            timer = nil
        }
    }

    private let source = Source()
    private let sample: @MainActor (CaptureTimer) -> Void

    init(fire: Date? = nil, interval: TimeInterval, repeats: Bool,
         _ sample: @escaping @MainActor (CaptureTimer) -> Void) {
        self.sample = sample
        let receive: @Sendable (Timer) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.source.timer != nil else { return }
                self.sample(self)
            }
        }
        if let fire {
            source.timer = Timer(fire: fire, interval: interval, repeats: repeats, block: receive)
        } else {
            source.timer = Timer(timeInterval: interval, repeats: repeats, block: receive)
        }
    }

    var fireDate: Date {
        get { source.timer?.fireDate ?? .distantFuture }
        set { source.timer?.fireDate = newValue }
    }
    func schedule() {
        if let timer = source.timer { RunLoop.main.add(timer, forMode: .common) }
    }
    func fire() { source.timer?.fire() }
    func invalidate() { source.invalidate() }

    deinit {
        // A final reference may have been held by a worker. Invalidate
        // on the same thread that installed the timer, without retaining us.
        let source = source
        if Thread.isMainThread {
            MainActor.assumeIsolated { source.invalidate() }
        } else {
            DispatchQueue.main.async { source.invalidate() }
        }
    }
}
