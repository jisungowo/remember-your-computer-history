import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

// Only measure this process. Sample between autorelease pools, before any
// archive readback, so decoding a long run cannot inflate the measurement.
private struct Usage {
    let descriptors: Int
    let rss: Double

    init() throws {
        let limit = getdtablesize()
        var open = 0
        for fd in 0..<limit where fcntl(fd, F_GETFD) != -1 { open += 1 }
        descriptors = open
        var info = mach_task_basic_info()
        let capacity = MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, info.resident_size > 0, open > 0 else {
            throw Failure(description: "cannot sample recorder process")
        }
        rss = Double(info.resident_size) / 1_048_576
    }
}

/// Spec: product.md 承诺和目标
/// No system observers here. Exercise the session and its real file store
/// without looking at the user's input permissions or secure input state.
@MainActor
func checkRestarts(window: NSWindow, root: URL) throws {
    let bundle = "org.example.test.restarts"
    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
    let source = CaptureSource.inProcess(bundleIdentifier: bundle, permissionProvider: {
        CapturePermissions(accessibilityTrusted: true, secureInput: false)
    })
    let before = try Usage()
    for i in 0..<12 {
        weak var live: CaptureSession?
        weak var store: SegmentStore?
        try autoreleasepool {
            let at = Date(timeIntervalSince1970: 1_767_225_600 + Double(600 * i))
            let sink = try SegmentStore(root: root)
            let session = CaptureSession(configuration: config, sink: sink, source: source)
            live = session
            store = sink
            try session.start(at: at, pollingInterval: nil)
            try session.capture(window: window, action: .click(), at: at.addingTimeInterval(1))
            session.pause()
            session.resume()
            try session.capture(window: window, action: .click(), at: at.addingTimeInterval(2))
            try session.stop(at: at.addingTimeInterval(3))
            try sink.close(at: at.addingTimeInterval(3))
            // Start, the initial snapshot, one click on each side of the pause, and stop.
            guard session.status.eventCount == 5, session.status.suppressedEventCount == 0 else {
                throw Failure(description: "unexpected restart events at \(i)")
            }
        }
        guard live == nil && store == nil else { throw Failure(description: "retained session or store at \(i)") }
    }
    let after = try Usage()
    try check(after.descriptors <= before.descriptors + 2 && (try SegmentVerifier.verify(root: root)).ok,
              "repeated starts release every session and store, with bounded descriptors and valid records")
}

/// Spec: product.md 承诺和目标
@MainActor
func checkSoak(window: NSWindow, root: URL, long: Bool) throws {
    guard CapturePermissions.current().secureInput == false else {
        throw Failure(description: "rerun after secure input ends without changing protection settings")
    }
    let start = ContinuousClock.now
    let segments = long ? 1_008 : 36
    let clicks = 10
    let store = root.appendingPathComponent("segments")
    let initial = try Usage()
    weak var live: CaptureSession?
    try autoreleasepool {
        try exercise(window, store, segments: segments, clicks: clicks) { live = $0 }
    }
    let after = try Usage()
    print("SOAK fd-before=\(initial.descriptors) fd-after=\(after.descriptors)")
    try check(live == nil && after.descriptors <= initial.descriptors + 2, "session released after stop")
    try inspectSoak(store, segments: segments, clicks: clicks)
    print("SOAK simulatedHours=\(segments / 6) events=\(segments * (clicks + 1) + 2) elapsed=\(start.duration(to: .now))")
}

/// Spec: product.md 承诺和目标
@MainActor
private func exercise(_ window: NSWindow, _ root: URL, segments: Int, clicks: Int,
                      observe: (CaptureSession) -> Void) throws {
    let epoch = Date(timeIntervalSince1970: 1_767_225_600)
    let bundle = "org.example.test.soak"
    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordActions: true)
    let source = CaptureSource.inProcess(bundleIdentifier: bundle, permissionProvider: {
        CapturePermissions(accessibilityTrusted: true, secureInput: false)
    })
    let sink = try SegmentStore(root: root)
    let session = CaptureSession(configuration: config, sink: sink, source: source)
    observe(session)
    let tap = session.mouseRegistration
    var observers = 0, registrations = 0, probes = 0, timerCalls = 0
    weak var callback: NSObject?
    func watch() throws {
        let marker = NSObject()
        callback = marker
        try session.watchOwnAXChanges(window: window, registration: { name, result in
            if name == "AXObserverCreate" && result == .success { observers += 1 }
            if name == kAXSelectedTextChangedNotification && result == .success { registrations += 1 }
        }, sampled: { [marker] _ in withExtendedLifetime(marker) {} })
    }
    // A missing synthetic match schedules the production window retry timer.
    // Resolving the first click or pausing must cancel any remaining retries.
    session.ownWindowGeometry = ({ window.frame }, { probes += 1; return [] })
    try session.start(at: epoch, pollingInterval: nil)
    var samples: [Usage] = []
    for index in 0..<segments {
        try autoreleasepool {
            let time = epoch.addingTimeInterval(Double(index * 600))
            let count = session.status.eventCount
            try session.captureOwnAX(window: window, at: time)
            try watch()
            try session.watchOwnAXChanges(window: window)
            // The own-window installer returns a no-op, never a system tap.
            _ = try session.watchOwnMouse(window: window)
            _ = try session.watchOwnMouse(window: window)
            guard callback != nil, observers == index + 1, registrations == observers,
                  tap.pid == getpid(), tap.counts[.installed] == index + 1,
                  session.status.eventCount == count else { throw Failure(description: "soak registration or pending window") }
            // Separate the timer's calls from the synchronous initial and final
            // probes. The injected clock never advances the real run loop.
            let initial = probes
            let deadline = ContinuousClock.now + .seconds(2)
            while probes == initial && ContinuousClock.now < deadline {
                CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            guard (1...5).contains(probes - initial) else { throw Failure(description: "unexpected window retry count") }
            timerCalls += probes - initial
            for step in 1...clicks {
                try session.captureOwnAX(window: window, action: .click(), at: time.addingTimeInterval(Double(step * 50)))
            }
            session.pause()
            try session.captureOwnAX(window: window, action: .click(), at: time.addingTimeInterval(550))
            guard session.status.state == .paused, session.status.eventCount == count + clicks + 1,
                  tap.pid == nil, tap.counts[.removed] == index + 1 else {
                throw Failure(description: "soak paused writes or live tap at segment \(index)")
            }
        }
        guard callback == nil else { throw Failure(description: "AX callback retained through pause") }
        if index == 5 || (index + 1).isMultiple(of: segments / 6) {
            let paused = probes
            CFRunLoopRunInMode(.defaultMode, 0.06, false)
            guard probes == paused else {
                throw Failure(description: "retry after pause")
            }
            let sample = try Usage()
            samples.append(sample)
            print("SOAK segments=\(index + 1) fd=\(sample.descriptors) rssMiB=\(String(format: "%.2f", sample.rss))" +
                  " AX-created=\(observers) AX-registered=\(registrations) timer-calls=\(timerCalls)" +
                  " tap=\(tap.counts[.installed, default: 0])/\(tap.counts[.removed, default: 0])")
            fflush(stdout)
        }
        session.resume()
        try session.capture(window: window, isFrontmost: false, at: epoch.addingTimeInterval(Double(index * 600 + 599)))
    }
    let end = epoch.addingTimeInterval(Double(segments * 600 - 1))
    try session.stop(at: end)
    try sink.close(at: end)
    try check(session.status.state == .stopped && session.status.eventCount == segments * (clicks + 1) + 2 &&
              session.status.suppressedEventCount == 0, "one session across \(segments) pauses and resumes")
    try check(tap.pid == nil && tap.counts[.installed] == segments && tap.counts[.removed] == segments &&
              callback == nil && registrations == segments, "own AX callback and inert tap released each cycle")
    let baseline = samples[0]
    try check(samples.allSatisfy { $0.descriptors <= baseline.descriptors + 2 && $0.rss <= baseline.rss + 32 },
              "after six warm-up segments, FD growth <= 2 and RSS growth <= 32 MiB")
}

/// Mechanism: the files of a long session.
private func inspectSoak(_ dir: URL, segments: Int, clicks: Int) throws {
    _ = try SegmentStore(root: dir)
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }.sorted()
    try check(names.count == segments && (try SegmentVerifier.verify(root: dir)).ok,
              "reopen and verify \(segments) ten-minute segments")
    var next: Int64 = 1
    for (i, name) in names.enumerated() {
        try autoreleasepool {
            let bucket = try Readback(dir, name)
            let kinds = (i == 0 ? ["session.started", "local.interface_snapshot"] : ["window.changed"]) +
                Array(repeating: "mouse.click", count: clicks) + (i == segments - 1 ? ["session.ended"] : [])
            guard bucket.events.map(\.kind) == kinds, bucket.metadata.endedAt != nil,
                  bucket.events.first(where: { $0.ax != nil })?.ax?.mode == "fullTree",
                  bucket.events.map(\.id) == Array(next..<(next + Int64(kinds.count))) else {
                throw Failure(description: "soak readback segment \(i)")
            }
            next += Int64(kinds.count)
        }
    }
    try check(next - 1 == Int64(segments * (clicks + 1) + 2), "continuous IDs, complete trees and exact event kinds")
}
